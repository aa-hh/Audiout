// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Whether macOS says media is playing: the same state Control Center's
/// play/pause and the media key act on. The Touch Bar's play/pause glyph
/// follows it.
///
/// macOS answers this only for Apple-signed programs, so the answer comes from
/// `libAudioutNowPlaying.dylib` running inside `/usr/bin/perl` (the reason is
/// in `AudioutCore/Helpers/AudioutNowPlaying.m`). That library writes `1` or
/// `0` on a line each time the state changes.
///
/// ``isPlaying`` is `nil` until the helper first answers, and again after it
/// exits. `nil` means "macOS's answer is not available", and the caller falls
/// back to its own guess. That covers a `swift run` build, which has no bundled
/// library, and a future macOS that closes this route.
@MainActor
public final class NowPlayingMonitor {

    public private(set) var isPlaying: Bool?
    /// Called on the main thread whenever ``isPlaying`` changes.
    public var onChange: ((Bool?) -> Void)?

    private let helperURL: URL?
    private var process: Process?
    private var pending = ""

    /// Where make-app.sh puts the library, or `nil` when it is not there.
    nonisolated public static var bundledHelperURL: URL? {
        guard let url = Bundle.main.privateFrameworksURL?
            .appendingPathComponent("libAudioutNowPlaying.dylib"),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    public init(helperURL: URL? = NowPlayingMonitor.bundledHelperURL) {
        self.helperURL = helperURL
    }

    /// Start the helper. Does nothing when it is already running or there is
    /// no library.
    ///
    /// razor: a helper that exits is not restarted until the next `start()`,
    /// so a macOS that refuses it cannot cause a restart loop. Add a delayed
    /// retry if the helper turns out to exit during normal use.
    public func start() {
        guard process == nil, let helperURL else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = ["-e", Self.perlLoader, helperURL.path]
        let output = Pipe()
        process.standardOutput = output
        // The helper exits when this pipe closes, so it never outlives the app.
        process.standardInput = Pipe()
        process.standardError = FileHandle.nullDevice
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let text = String(decoding: handle.availableData, as: UTF8.self)
            Task { @MainActor in self?.receive(text) }
        }
        process.terminationHandler = { [weak self, weak process] ended in
            output.fileHandleForReading.readabilityHandler = nil
            let status = ended.terminationStatus
            Task { @MainActor in
                guard let self, let process, self.process === process else { return }
                // Logged so a live check can tell "macOS refused the helper"
                // from "the helper never ran".
                Telemetry.log(.surface, "now_playing_helper_exited", ["status": "\(status)"])
                self.helperExited()
            }
        }
        do {
            try process.run()
            self.process = process
        } catch {
            Telemetry.log(.surface, "now_playing_launch_failed", ["error": "\(error)"])
        }
    }

    /// Stop the helper and forget its answer.
    public func stop() {
        guard let process else { return }
        self.process = nil
        process.terminate()
        helperExited()
    }

    /// Feed raw helper output. Lines are `1` (playing) or `0` (not playing);
    /// anything else is ignored. Internal so tests can drive it.
    func receive(_ text: String) {
        pending += text
        while let newline = pending.firstIndex(of: "\n") {
            let line = pending[..<newline]
            pending.removeSubrange(...newline)
            switch line {
            case "1": set(true)
            case "0": set(false)
            default: continue
            }
        }
    }

    /// The helper is gone: its last answer no longer means anything.
    func helperExited() {
        process = nil
        pending = ""
        set(nil)
    }

    private func set(_ value: Bool?) {
        guard value != isPlaying else { return }
        isPlaying = value
        onChange?(value)
    }

    /// Loads the library given as the first argument and calls its entry
    /// point, which never returns.
    private static let perlLoader = """
        use DynaLoader;
        my $lib = DynaLoader::dl_load_file($ARGV[0], 0) or die DynaLoader::dl_error();
        my $entry = DynaLoader::dl_find_symbol($lib, "audiout_now_playing_run") or die "missing entry point";
        DynaLoader::dl_install_xsub("main::run", $entry);
        run();
        """
}
