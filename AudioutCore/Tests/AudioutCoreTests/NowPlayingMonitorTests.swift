// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AudioutCore

/// `NowPlayingMonitor` turns the now-playing helper's output into the playing
/// state the Touch Bar's play/pause glyph shows. These feed it output directly;
/// no helper process runs.
@MainActor
@Suite struct NowPlayingMonitorTests {

    /// macOS's answer reaches the glyph both ways, even when a line arrives
    /// split across two reads. Turns red if a pause reported by macOS stops
    /// reaching `isPlaying`, which is the button stuck on pause.
    @Test func followsEachChangeTheHelperReports() {
        let monitor = NowPlayingMonitor(helperURL: nil)
        var seen: [Bool?] = []
        monitor.onChange = { seen.append($0) }

        monitor.receive("1\n")
        #expect(monitor.isPlaying == true)
        monitor.receive("0")
        #expect(monitor.isPlaying == true)
        monitor.receive("\nnoise\n1\n")

        #expect(monitor.isPlaying == true)
        #expect(seen == [true, false, true])
    }

    /// A helper that exited says nothing about what plays now, so its last
    /// answer must not stay on the glyph. Turns red if `helperExited()` keeps
    /// the old value, which would freeze the button instead of handing it to
    /// the audio-level fallback.
    @Test func aHelperThatExitsHandsBackToTheFallback() {
        let monitor = NowPlayingMonitor(helperURL: nil)
        var seen: [Bool?] = []
        monitor.onChange = { seen.append($0) }

        monitor.receive("1\n")
        monitor.helperExited()

        #expect(monitor.isPlaying == nil)
        #expect(seen == [true, nil])
    }
}
