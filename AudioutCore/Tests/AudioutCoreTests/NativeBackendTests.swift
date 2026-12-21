import Testing
import Foundation
import AirPlayEngine
@testable import AudioutCore

#if canImport(CoreAudio)
import CoreAudio
#endif

#if canImport(AudioToolbox)
import AudioToolbox
#endif

// MARK: - Shared doubles, fixtures, and helpers
//
// These live at FILE scope (`private` here means file-private) rather than inside
// the suite, because this file now declares TWO suites — the parallel
// `NativeBackendTests` and the serialized `NativeBackendGlobalStateTests` — and
// both drive the same doubles. Nothing here is stateful across tests: every helper
// builds a fresh `NativeBackend`/`SpyEngine`/`FakeDiscovery` per call.

/// Records every engine op and lets a test drive the device-state stream.
private final class SpyEngine: EngineControlling, @unchecked Sendable {

    /// Where `NativeBackend` allocates each speaker's own whole-system stream
    /// from — the top half of the id space, disjoint from `AppRouteMixer`'s
    /// per-app ids (1 upward). Mirrored here because the backend's own constant
    /// is private.
    static let wholeSystemStreamIDBase: UInt32 = 0x8000_0000
    /// Whether `streamId` is a speaker's own whole-system home stream. Stream 0
    /// is NOT one: a speaker lands there only when the engine had no stream left,
    /// so an assertion that accepts it cannot tell "whole-system won the device"
    /// from "the move never happened".
    static func isWholeSystem(_ streamId: UInt32) -> Bool {
        streamId >= wholeSystemStreamIDBase
    }
    /// Which bucket an add is RECORDED in. Stream 0 belongs with the home
    /// streams here and only here — it carries the whole-system mix, so every
    /// assertion about "this speaker's session was established" reads one list
    /// whichever entry point the backend used.
    static func logsAsWholeSystemAdd(_ streamId: UInt32) -> Bool {
        streamId == 0 || streamId >= wholeSystemStreamIDBase
    }

    let lock = NSLock()
    private(set) var started = false
    private(set) var stopped = false
    private(set) var discoveryFed: [OutputID] = []
    /// The full descriptors handed to `updateDiscovery`, in order — lets an
    /// integration test assert the ENGINE-facing `kind`/`name`/`parsedID` that
    /// route a device to `output_raop` vs `output_airplay`, not just its id.
    private(set) var fedDescriptors: [DeviceDescriptor] = []
    private(set) var discoveryRemoved: [String] = []   // descriptor names
    private(set) var added: [OutputID] = []
    private(set) var removed: [OutputID] = []
    private(set) var volumes: [(OutputID, Double)] = []
    private(set) var bufferSets: [Int] = []
    /// Interleaved op order (`remove:N` / `setBuffer:N` / `add:N` /
    /// `volume:N`) — the applyStartBuffer invariant is about ORDER across
    /// op kinds (all removes, then the buffer set, then re-adds), which the
    /// per-kind arrays above can't express.
    private(set) var opLog: [String] = []

    /// Ids that should THROW on `addOutput` (best-effort partial-failure test).
    var addFailures: Set<UInt64> = []
    /// The error `addFailures` throws — defaults to the generic session
    /// failure; the password tests set `.passwordRequired` to prove the
    /// connect path parks the speaker in `.awaitingPassword` when no password
    /// was fed and surfaces `.authRequired` when one was, instead of
    /// flattening to `.unknown`.
    var addFailureError: AirPlayEngineError = .sessionFailed
    /// When set, `updateDiscovery` throws it before recording the feed.
    var updateDiscoveryError: Error?
    /// When set, an `addFailures` add also reports its failure on the state
    /// stream, as the real engine does (shims/outputs.c fires the completion
    /// hook, then the state hook). The hook is awaited after that report and
    /// before the add throws, so a test can let the backend apply it first.
    var onMirroredAddFailure: (@Sendable (OutputID) async -> Void)?
    /// Ids whose `setVolume` should THROW (still recording the call) — a
    /// receiver that refuses the write, which the fader must not keep lying about.
    var volumeFailures: Set<UInt64> = []
    /// Ids that should THROW on `removeOutput`.
    var removeFailures: Set<UInt64> = []
    /// Ids that should THROW on `flushOutput` — forces a whole-system rebind
    /// recovery to fall through to the removeOutput→addOutput teardown, same
    /// as a real receiver that NACKs the FLUSH.
    var flushFailures: Set<UInt64> = []
    /// Ids whose `flushOutput` should return `false` WITHOUT throwing — models
    /// the vendored flush's silent NO-OP (device in the set but not STREAMING /
    /// session gone). The recovery must treat this like a failure and fall
    /// through to teardown; before the discriminator fix a no-op was mistaken
    /// for success and the teardown was skipped (silent-forever regression).
    var flushNoOps: Set<UInt64> = []

    /// Optional hook run INSIDE `addOutput`'s op body, after the add is recorded
    /// but before it returns successfully. Lets a test deterministically inject
    /// an out-of-band state transition in the window between addOutput resolving
    /// and NativeBackend's post-success write (medium finding). T6 (008): ALSO
    /// invoked from the per-app `addOutput(_:streamId:)` — without that, no
    /// per-app-side interleaving is forceable.
    var onAddOutputBody: (@Sendable (OutputID) -> Void)?

    /// Async HOLD-OPEN hook (008 race tests): awaited inside BOTH `addOutput`
    /// variants, after the op is recorded and any `onAddOutputBody` ran but
    /// BEFORE the spy's `liveStreams` write — so while a test holds an add
    /// open here, a concurrent `boundStreamId` read still sees the pre-add
    /// world. The stream argument is the id the add is for, so one hook can hold
    /// the whole-system and per-app adds apart with `isWholeSystem(_:)`.
    var onAddOutputHold: (@Sendable (OutputID, UInt32) async -> Void)?

    /// Async hold-open hook awaited inside `removeOutput`, after the remove is
    /// recorded but BEFORE the spy's `liveStreams` removal — the window a 008
    /// test uses to fire the other FIFO from strictly inside a teardown.
    var onRemoveOutputBody: (@Sendable (OutputID) async -> Void)?

    /// Async hold-open hook awaited inside `rebindOutput`, between the
    /// rebind's stop-half and add-half (the stop already cleared
    /// `liveStreams`, so a concurrent read sees no stale stream).
    var onRebindBody: (@Sendable (OutputID, UInt32) async -> Void)?

    /// When set, every add, remove and rebind waits here before it runs. A race
    /// test closes it, fires the toggles or rebuilds that must land while an op
    /// is in flight, then opens it — so a broken (unserialized) converge would
    /// issue overlapping ops for the same device.
    var opGate: HoldPoint?

    /// Count of `updateDiscovery` calls per parsed OutputID (root cause 2: assert
    /// no re-feed of an unchanged descriptor per toggle).
    private var feedCounts: [UInt64: Int] = [:]
    /// The max number of ops (add or remove) observed IN FLIGHT concurrently for
    /// any single device — must stay 1 with per-device serialization.
    private var inFlightByID: [UInt64: Int] = [:]
    private(set) var maxConcurrentPerDevice = 0
    /// Adds or removes for `id` still running, so a test can wait for a
    /// scripted failure to have actually thrown.
    func opsInFlight(for id: OutputID) -> Int { lock.withLock { inFlightByID[id.rawValue] ?? 0 } }

    private var continuation: AsyncStream<(OutputID, OutputState)>.Continuation?
    private var remoteContinuation: AsyncStream<RemoteEvent>.Continuation?

    var dacpID: UInt64 { 0x1122334455667788 }

    func start() async throws { lock.withLock { started = true } }
    func stop() async { lock.withLock { stopped = true } }

    @discardableResult
    func updateDiscovery(_ descriptor: DeviceDescriptor) async throws -> OutputID {
        if let updateDiscoveryError { throw updateDiscoveryError }
        let id = descriptor.parsedID ?? OutputID(rawValue: 0)
        lock.withLock {
            discoveryFed.append(id)
            fedDescriptors.append(descriptor)
            feedCounts[id.rawValue, default: 0] += 1
        }
        return id
    }
    func removeDiscovery(_ descriptor: DeviceDescriptor) async {
        lock.withLock { discoveryRemoved.append(descriptor.name) }
    }
    /// Which stream each device's LIVE session is actually on — the spy's model
    /// of the vendored C `device->stream_id` (T7). This is what makes the
    /// architecture review's defect B reproducible offline: `addOutput` on a
    /// device that ALREADY has a live session is a silent idempotent no-op in
    /// the real engine and does NOT move its binding, so the spy must refuse to
    /// move it too. Only `rebindOutput` (stop + re-add) actually moves a live
    /// session. Written only on op SUCCESS.
    private var liveStreams: [UInt64: UInt32] = [:]
    /// The stream `id`'s live session is on, or `nil` if it has none.
    func liveStream(of id: OutputID) -> UInt32? { lock.withLock { liveStreams[id.rawValue] } }
    /// The level rows the `stream_health` poll reads. The real tracker keeps a
    /// row for every stream it was ever written and never drops one, so the spy
    /// reports each live session's stream plus every stream a whole-system add
    /// asked for; a retired home stream keeps reporting, as in the live log of
    /// 2026-10-07. Levels themselves are fixtures.
    nonisolated func streamLevelSnapshot() -> [StreamLevelSnapshot] {
        let ids = lock.withLock { Set(liveStreams.values).union(wholeSystemAdds.map(\.1)) }
        return ids.sorted().map {
            StreamLevelSnapshot(streamId: $0, peakDBFS: -6, silentSeconds: 0, writes: 1)
        }
    }
    /// Every `rebindOutput` the backend issued, in order (T7).
    private(set) var rebinds: [(OutputID, UInt32)] = []
    var rebindCalls: [(OutputID, UInt32)] { lock.withLock { rebinds } }

    func addOutput(_ id: OutputID) async throws {
        try await runOp(id) {
            self.lock.withLock {
                self.added.append(id)
                self.wholeSystemAdds.append((id, 0))
                self.opLog.append("add:\(id.rawValue)")
            }
            let hook = self.lock.withLock { self.onAddOutputBody }
            hook?(id)
            let hold = self.lock.withLock { self.onAddOutputHold }
            if let hold { await hold(id, 0) }
            try await self.failScriptedAdd(id)
            // Engine idempotency: an already-live session is NOT re-bound.
            self.lock.withLock { if self.liveStreams[id.rawValue] == nil { self.liveStreams[id.rawValue] = 0 } }
        }
    }
    func removeOutput(_ id: OutputID) async throws {
        try await runOp(id) {
            self.lock.withLock { self.removed.append(id); self.opLog.append("remove:\(id.rawValue)") }
            let hold = self.lock.withLock { self.onRemoveOutputBody }
            if let hold { await hold(id) }
            if self.removeFailures.contains(id.rawValue) { throw AirPlayEngineError.sessionFailed }
            self.lock.withLock { self.liveStreams.removeValue(forKey: id.rawValue) }
        }
    }

    /// Records every FLUSH (F-REANCHOR) attempt (T-A, whole-system rebind
    /// recovery's new default path). Deliberately NOT routed through `runOp`'s
    /// `opGate` — the race-window tests hold that gate to model the
    /// removeOutput→addOutput fallback specifically, and a flush that fails
    /// does so immediately, same as a real receiver's fast NACK.
    func flushOutput(_ id: OutputID) async throws -> Bool {
        lock.withLock { flushed.append(id); opLog.append("flush:\(id.rawValue)") }
        if lock.withLock({ flushFailures.contains(id.rawValue) }) {
            throw AirPlayEngineError.sessionFailed
        }
        // Silent no-op (returns false, no throw) — the vendored flush's
        // not-STREAMING / NULL-session path. The caller must fall back to teardown.
        if lock.withLock({ flushNoOps.contains(id.rawValue) }) { return false }
        return true
    }
    private var flushed: [OutputID] = []
    var flushedIDs: [OutputID] { lock.withLock { flushed } }

    func boundStreamId(for id: OutputID) async -> UInt32? { lock.withLock { liveStreams[id.rawValue] } }

    /// Stop + re-add as ONE op — the only way a LIVE session's stream moves.
    /// Records BOTH halves into the same arrays/`opLog` the separate
    /// `removeOutput`/`addOutput` pair used to, so every pre-T7 assertion about
    /// a rebind's observable ops keeps holding.
    /// Output ids whose receiver refuses a `rebindOutput` outright, leaving the
    /// live session where it was (unlike `addFailures`, which fails it torn down).
    var rebindRefusals: Set<UInt64> = []

    func rebindOutput(_ id: OutputID, toStreamId streamId: UInt32) async throws {
        try await runOp(id) {
            if self.lock.withLock({ self.rebindRefusals.contains(id.rawValue) }) {
                throw self.addFailureError
            }
            self.lock.withLock {
                self.rebinds.append((id, streamId))
                self.removed.append(id)
                self.opLog.append("remove:\(id.rawValue)")
                self.liveStreams.removeValue(forKey: id.rawValue)
            }
            let hold = self.lock.withLock { self.onRebindBody }
            if let hold { await hold(id, streamId) }
            if self.addFailures.contains(id.rawValue) { throw self.addFailureError }
            self.lock.withLock {
                if Self.logsAsWholeSystemAdd(streamId) {
                    self.added.append(id)
                    self.opLog.append("add:\(id.rawValue)")
                } else {
                    self.streamAdds.append((id, streamId))
                    self.opLog.append("streamAdd:\(id.rawValue):\(streamId)")
                }
                self.liveStreams[id.rawValue] = streamId
            }
        }
    }

    /// Every whole-system add the backend asked for, with the stream it asked
    /// for — recorded even when the add then throws, which is the only way a test
    /// can see the stream a REFUSED connect took.
    private(set) var wholeSystemAdds: [(OutputID, UInt32)] = []
    var wholeSystemAddCalls: [(OutputID, UInt32)] { lock.withLock { wholeSystemAdds } }

    /// Per-app stream bind (T6). Recorded SEPARATELY from the legacy `added`
    /// (stream_id 0) so per-app assertions never perturb the whole-system tests.
    private var streamAdds: [(OutputID, UInt32)] = []
    func addOutput(_ id: OutputID, streamId: UInt32) async throws {
        try await runOp(id) {
            self.lock.withLock {
                if Self.logsAsWholeSystemAdd(streamId) {
                    self.added.append(id)
                    self.wholeSystemAdds.append((id, streamId))
                    self.opLog.append("add:\(id.rawValue)")
                } else {
                    self.streamAdds.append((id, streamId))
                    self.opLog.append("streamAdd:\(id.rawValue):\(streamId)")
                }
            }
            // T6 (008): the per-app add runs the same mid-op hooks as the
            // whole-system add, so per-app-side interleavings are forceable.
            let hook = self.lock.withLock { self.onAddOutputBody }
            hook?(id)
            let hold = self.lock.withLock { self.onAddOutputHold }
            if let hold { await hold(id, streamId) }
            try await self.failScriptedAdd(id)
            // Engine idempotency: an already-live session is NOT re-bound to
            // `streamId` — that silent no-op is exactly defect B.
            self.lock.withLock {
                if self.liveStreams[id.rawValue] == nil { self.liveStreams[id.rawValue] = streamId }
            }
        }
    }

    /// Per-app mixed-buffer writes (T6), tagged with stream id + byte count.
    private(set) var writes: [(streamId: UInt32, byteCount: Int)] = []
    /// Same writes, but with the FULL pcm payload retained (not just its
    /// count) — lets a cross-stream-leakage test assert on actual byte
    /// CONTENT, not just size/streamId bookkeeping (T10).
    private(set) var rawWrites: [(streamId: UInt32, pcm: Data)] = []
    func write(pcm: Data, streamId: UInt32, pts: timespec) {
        lock.withLock {
            writes.append((streamId, pcm.count))
            rawWrites.append((streamId, pcm))
        }
    }

    /// What `writeCadenceSnapshot()` reports next (T-ENG-CADENCE-1 test
    /// seam) — this spy has no real per-write cadence tracker underneath
    /// it, so a test dials in whatever the "engine" currently reports.
    /// Defaults to an all-zero (healthy) snapshot, matching
    /// `EngineControlling`'s own protocol-extension default.
    private var cadenceSnapshotToReturn = WriteCadenceSnapshot()
    func scriptCadenceSnapshot(_ snapshot: WriteCadenceSnapshot) {
        lock.withLock { cadenceSnapshotToReturn = snapshot }
    }
    func writeCadenceSnapshot() -> WriteCadenceSnapshot { lock.withLock { cadenceSnapshotToReturn } }

    /// Throw the scripted add failure for `id`, mirrored onto the state stream
    /// when `onMirroredAddFailure` is set.
    private func failScriptedAdd(_ id: OutputID) async throws {
        guard addFailures.contains(id.rawValue) else { return }
        if let mirror = lock.withLock({ onMirroredAddFailure }) {
            pushState(id, addFailureError == .passwordRequired ? .passwordRequired : .failed)
            await mirror(id)
        }
        throw addFailureError
    }

    /// Run a device op, tracking concurrent-in-flight-per-device (to catch
    /// overlapping ops) and waiting at `opGate` when one is set. The body is
    /// async (008) so the hold-open hooks can be awaited at their exact
    /// placement points instead of blocking a cooperative-pool thread.
    private func runOp(_ id: OutputID, _ body: () async throws -> Void) async throws {
        lock.withLock {
            let n = (inFlightByID[id.rawValue] ?? 0) + 1
            inFlightByID[id.rawValue] = n
            maxConcurrentPerDevice = max(maxConcurrentPerDevice, n)
        }
        defer { lock.withLock { inFlightByID[id.rawValue, default: 1] -= 1 } }
        if let gate = lock.withLock({ opGate }) { await gate.hold() }
        try await body()
    }

    func feedCount(for id: OutputID) -> Int { lock.withLock { feedCounts[id.rawValue] ?? 0 } }

    /// Scripted `authorize` answers per output id; an unscripted id fails as `.sessionFailed`.
    var authorizeResults: [UInt64: Result<String, AirPlayEngineError>] = [:]
    /// Every `authorize` call, in order: the output and the code typed.
    private(set) var authorizeCalls: [(OutputID, String)] = []
    /// When set, `authorize` waits here before answering.
    var authorizeGate: HoldPoint?
    func authorize(_ id: OutputID, pin: String) async throws -> String {
        let (result, gate) = lock.withLock { () -> (Result<String, AirPlayEngineError>, HoldPoint?) in
            authorizeCalls.append((id, pin))
            return (authorizeResults[id.rawValue] ?? .failure(.sessionFailed), authorizeGate)
        }
        if let gate { await gate.hold() }
        return try result.get()
    }
    func setVolume(_ id: OutputID, _ volume: Double) async throws {
        lock.withLock { volumes.append((id, volume)); opLog.append("volume:\(id.rawValue)") }
        if volumeFailures.contains(id.rawValue) { throw AirPlayEngineError.sessionFailed }
    }
    func setStartBufferMs(_ ms: Int) async {
        lock.withLock { bufferSets.append(ms); opLog.append("setBuffer:\(ms)") }
    }
    func makeStateStream() -> AsyncStream<(OutputID, OutputState)> {
        AsyncStream { continuation in
            lock.withLock { self.continuation = continuation }
        }
    }
    func makeRemoteEventStream() -> AsyncStream<RemoteEvent> {
        AsyncStream { continuation in
            lock.withLock { self.remoteContinuation = continuation }
        }
    }
    /// Push a synthetic out-of-band transition through the state stream.
    func pushState(_ id: OutputID, _ state: OutputState) {
        // Mirror the real `boundStreamId`, which only reports a binding for a
        // `.streaming`/`.connected` session: a device the engine just reported
        // dead has no live binding to move, so a later add must bind fresh.
        switch state {
        case .streaming, .connected: break
        default: lock.withLock { _ = liveStreams.removeValue(forKey: id.rawValue) }
        }
        let c = lock.withLock { continuation }
        c?.yield((id, state))
    }
    /// Push a synthetic remote-control event (a speaker transport key or a
    /// change to the speaker's own volume) through the remote-event stream.
    func pushRemoteEvent(_ event: RemoteEvent) {
        let c = lock.withLock { remoteContinuation }
        c?.yield(event)
    }

    // Thread-safe snapshots for assertions.
    var addedIDs: [OutputID] { lock.withLock { added } }
    var removedIDs: [OutputID] { lock.withLock { removed } }
    var fedIDs: [OutputID] { lock.withLock { discoveryFed } }
    var fedDescriptorList: [DeviceDescriptor] { lock.withLock { fedDescriptors } }
    var discoveryRemovedNames: [String] { lock.withLock { discoveryRemoved } }
    var volumeCalls: [(OutputID, Double)] { lock.withLock { volumes } }
    var bufferSetCalls: [Int] { lock.withLock { bufferSets } }
    var ops: [String] { lock.withLock { opLog } }
    var didStart: Bool { lock.withLock { started } }
    var maxConcurrent: Int { lock.withLock { maxConcurrentPerDevice } }
    var streamAddCalls: [(OutputID, UInt32)] { lock.withLock { streamAdds } }
    var writeCalls: [(streamId: UInt32, byteCount: Int)] { lock.withLock { writes } }
    var rawWriteCalls: [(streamId: UInt32, pcm: Data)] { lock.withLock { rawWrites } }
}

/// Feeds `DiscoveryEvent`s to the backend synchronously.
private final class FakeDiscovery: DiscoverySource, @unchecked Sendable {
    var onEvent: (@Sendable (DiscoveryEvent) -> Void)?
    private(set) var startCount = 0
    private(set) var stopCount = 0
    func start() { startCount += 1 }
    func stop() { stopCount += 1 }
    func fire(_ event: DiscoveryEvent) { onEvent?(event) }
}

/// A no-socket ``DACPEndpoint`` double: the REAL `DACPServer.start(dacpID:)`
/// binds an `NWListener` and advertises `_dacp._tcp` over Bonjour, which fires
/// the macOS Local Network permission prompt once per `--parallel` worker
/// process. Every backend this file constructs gets this fake instead (via
/// `makeBackend` or explicitly), so the hermetic suite opens zero sockets.
/// The volume-report handling stays covered: tests drive
/// `applyDacpVolume`/`applyDacpVolumeStep` — the exact closures
/// `NativeBackend.start()` wires to `onVolume`/`onVolumeStep` — directly.
private final class FakeDACPEndpoint: DACPEndpoint, @unchecked Sendable {
    var onVolume: (@Sendable (_ remoteHost: String?, _ activeRemote: UInt32, _ level: Double) -> Void)?
    var onVolumeStep: (@Sendable (_ remoteHost: String?, _ activeRemote: UInt32, _ direction: Int) -> Void)?
    private(set) var startCount = 0
    private(set) var stopCount = 0
    func start(dacpID: UInt64) { startCount += 1 }
    func stop() { stopCount += 1 }
}

/// A ``PTPHelperActivating`` that reports ready immediately, never touching
/// a real Mach service or `SMAppService` (T4). Every backend this file
/// constructs gets this by default (via `makeBackend`): the production
/// default (`PTPHelperActivator`) reads the REAL `SMAppService` status,
/// which is `.notFound` outside a proper app bundle — every connect in
/// this file would otherwise hard-fail before `engine.addOutput`, and each
/// of the hundreds of `setOutputSet` calls across this suite would pay a
/// real system XPC round-trip. Tests that specifically want to exercise
/// the PTP gate (`.needsApproval`/`.timingPortsUnavailable`) construct
/// their own fake and pass it explicitly.
/// `willWaitForClock` is `false`: this double never really waits for
/// anything (T6) — it's a canned instant return, not a real bind race —
/// so it must never make `convergeDevice` emit a `.takeoverStatus` event.
private struct AlwaysReadyPTPHelperActivator: PTPHelperActivating {
    var willWaitForClock: Bool { false }
    func activate(timeout: TimeInterval) async -> PTPHelperActivationOutcome { .ready }
}

/// A scriptable ``PTPHelperActivating`` for the takeover status strip's (T6)
/// integration tests: reports a fixed `willWaitForClock` and resolves
/// `activate` to a fixed outcome, counting calls so a test can assert
/// exactly one Mach touch per connect attempt.
private final class ScriptedPTPHelperActivator: PTPHelperActivating, @unchecked Sendable {
    let willWaitForClock: Bool
    private let lock = NSLock()
    private var _outcome: PTPHelperActivationOutcome
    private var _callCount = 0

    init(willWaitForClock: Bool, outcome: PTPHelperActivationOutcome) {
        self.willWaitForClock = willWaitForClock
        self._outcome = outcome
    }

    func activate(timeout: TimeInterval) async -> PTPHelperActivationOutcome {
        lock.withLock {
            _callCount += 1
            return _outcome
        }
    }

    var callCount: Int { lock.withLock { _callCount } }

    /// Re-script the outcome mid-test — how the clock-recovery tests flip
    /// the world from "no clock" to "ready" between two connect attempts.
    func setOutcome(_ outcome: PTPHelperActivationOutcome) {
        lock.withLock { _outcome = outcome }
    }
}

/// A minimal ``ServiceBrowsing`` that lets a test push a resolved service
/// through the REAL ``NativeDiscovery`` production pipeline (identity →
/// `descriptor(from:)` → `buildDevice`), so the end-to-end AP1 test exercises
/// the actual descriptor construction rather than a hand-built fixture.
private final class ScriptedBrowser: ServiceBrowsing, @unchecked Sendable {
    var onResolve: (@Sendable (ResolvedService) -> Void)?
    var onRemove: (@Sendable (RemovedService) -> Void)?
    var onStateChange: (@Sendable (BrowserState) -> Void)?
    func start() {}
    func stop() {}
    func resolve(_ service: ResolvedService) { onResolve?(service) }
}

/// A tiny thread-safe holder for the `DiscoveredDevice` that
/// `NativeDiscovery.onEvent` (called on its own serial queue) produces.
private final class DiscoveredBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: DiscoveredDevice?
    func set(_ d: DiscoveredDevice) { lock.withLock { value = d } }
    func get() -> DiscoveredDevice? { lock.withLock { value } }
}

/// Fakes the Mac's own default-output volume/mute (``SystemVolumeControlling``)
/// with NO Core Audio HAL reads and NO property listeners on real hardware.
///
/// This closes a hermeticity gap: `NativeBackend`'s designated init defaults
/// `systemVolume` to a real `SystemOutputVolume()`, so every one of this
/// file's ~34 `backend.start()` calls used to construct a real one — reading
/// the developer's actual default output device and installing real
/// `AudioObjectAddPropertyListenerBlock` registrations on it. No test writes
/// volume, so there was no hardware-slamming risk, but if the machine's
/// volume/output changed mid-run, `onExternalChange` would fire and emit a
/// genuine `local-mac` `deviceUpdated`, perturbing an event-sequence
/// assertion elsewhere in the suite — the prime suspect for a real, one-off,
/// never-reproduced flake (358 tests / 2 skips / 1 unnamed failure). Injecting
/// this fake as `makeBackend()`'s default takes real hardware out of every
/// test's path unconditionally.
///
/// Records every `setVolume`/`setMuted` call, serves scripted
/// `currentVolume()`/`currentMuted()` reads (independent of what was written —
/// a test dials in whatever the "hardware" currently reports), and lets a
/// test fire `onExternalChange` on demand to simulate a change made outside
/// the app (media keys, the Sound menu, a default-output-device switch).
/// Mutable state is guarded by `lock`, matching `SpyEngine`/`FakeCapture`'s
/// discipline.
/// A minimal thread-safe `Int` box, so a test can script the injected
/// `connectVolume` provider across reconnect episodes (the seed reads it on
/// `stateQueue`, off the test's thread).
private final class LockedInt: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int
    init(_ v: Int) { value = v }
    func get() -> Int { lock.withLock { value } }
    func set(_ v: Int) { lock.withLock { value = v } }
}

private final class FakeSystemVolume: SystemVolumeControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var _volume: Int?
    private var _muted: Bool?
    private var _volumeCalls: [Int] = []
    private var _mutedCalls: [Bool] = []
    private var _setVolumeToDeviceCalls: [(level: Int, deviceID: AudioObjectID?)] = []
    private var _setMutedToDeviceCalls: [(muted: Bool, deviceID: AudioObjectID?)] = []
    private var _onExternalChange: (@Sendable (Int?, Bool?, Bool) -> Void)?
    private var _startCount = 0
    private var _stopCount = 0

    /// Seeds the scripted hardware reads `NativeBackend.surfaceLocalDevice()`
    /// consults via `currentVolume()`/`currentMuted()`. Both default `nil` —
    /// the "unreadable control" case a real aggregate/HDMI output can hit,
    /// which exercises the `?? 65` / `?? false` fallback.
    /// `writable: false` is the readable-but-UNWRITABLE output (some USB DACs):
    /// the write is accepted and silently changes nothing, which is exactly the
    /// case an optimistic memo of the requested level gets wrong.
    init(volume: Int? = nil, muted: Bool? = nil, writable: Bool = true) {
        _volume = volume
        _muted = muted
        _writable = writable
    }

    private var _writable: Bool

    func currentVolume() -> Int? { lock.withLock { _volume } }
    func currentMuted() -> Bool? { lock.withLock { _muted } }

    /// Re-script what the "hardware" reports for `currentVolume()`, simulating
    /// the user turning the Mac's system volume knob between connect episodes.
    /// (`setVolume` records the app's WRITES; this changes what a subsequent
    /// `currentVolume()` READ returns — the two are independent, matching real
    /// hardware where a read reflects the device's live level.)
    func scriptVolume(_ v: Int?) { lock.withLock { _volume = v } }

    func setVolume(_ volume: Int, didWrite: (@Sendable (Bool) -> Void)?) {
        let wrote = lock.withLock { _volumeCalls.append(volume); return _writable }
        didWrite?(wrote)
    }
    func setMuted(_ muted: Bool) {
        lock.withLock { _mutedCalls.append(muted) }
    }
    /// Target-resolving pair. The resolver is CALLED and its answer recorded
    /// alongside the level, so a test can see WHICH device a write was aimed at;
    /// `writable` is honoured exactly as above.
    func setVolume(_ volume: Int, resolvingTarget: @escaping @Sendable () -> AudioObjectID?,
                   didWrite: (@Sendable (Bool) -> Void)?) {
        let resolved = resolvingTarget()
        let wrote = lock.withLock { _setVolumeToDeviceCalls.append((volume, resolved)); return _writable }
        didWrite?(wrote)
    }
    func setMuted(_ muted: Bool, resolvingTarget: @escaping @Sendable () -> AudioObjectID?) {
        let resolved = resolvingTarget()
        lock.withLock { _setMutedToDeviceCalls.append((muted, resolved)) }
    }

    var onExternalChange: (@Sendable (Int?, Bool?, Bool) -> Void)? {
        get { lock.withLock { _onExternalChange } }
        set { lock.withLock { _onExternalChange = newValue } }
    }

    func start() { lock.withLock { _startCount += 1 } }
    func stop() { lock.withLock { _stopCount += 1 } }

    // Thread-safe snapshots for assertions.
    var volumeCalls: [Int] { lock.withLock { _volumeCalls } }
    var mutedCalls: [Bool] { lock.withLock { _mutedCalls } }
    var setVolumeToDeviceCalls: [(level: Int, deviceID: AudioObjectID?)] { lock.withLock { _setVolumeToDeviceCalls } }
    var setMutedToDeviceCalls: [(muted: Bool, deviceID: AudioObjectID?)] { lock.withLock { _setMutedToDeviceCalls } }
    var startCount: Int { lock.withLock { _startCount } }
    var stopCount: Int { lock.withLock { _stopCount } }

    /// Simulate a change made OUTSIDE this app by firing the callback
    /// `NativeBackend.start()` registered. A harmless no-op if nothing is
    /// registered yet (e.g. fired before `backend.start()`, or after
    /// `backend.stop()` cleared it).
    ///
    /// `defaultDeviceChanged` defaults to `false` — a volume/mute gesture on the
    /// device that was already the default, which is what every pre-existing
    /// caller here means. Pass `true` to simulate the default output device
    /// itself switching (speakers → AirPods), which reports the NEW device's
    /// state and must not be mistaken for a gesture.
    func fireExternalChange(volume: Int?, muted: Bool?, defaultDeviceChanged: Bool = false) {
        let handler = lock.withLock { _onExternalChange }
        handler?(volume, muted, defaultDeviceChanged)
    }
}

/// No-op ``AggregateDeviceControlling`` double: every read returns nil/empty
/// and create/destroy never run, so `AggregateOutputDevice.sweepOrphans()`/
/// `adoptOrCreate()` — which `NativeBackend.start()` AND `.stop()` both call
/// unconditionally — are pure no-ops instead of hitting the real HAL.
/// Without this, `NativeBackend`'s default `aggregateControl` param
/// (`CoreAudioAggregateDeviceControl()`) creates/destroys a REAL public
/// "Audiout" aggregate device in macOS Sound settings on every
/// `makeBackend()`/direct-construction call in this file. Never touches the
/// real HAL — same reason `FakeSystemVolume` above exists.
private struct NoOpAggregateControl: AggregateDeviceControlling {
    func resolveDeviceID(forUID uid: String) -> AudioObjectID? { nil }
    func createAggregate(uid: String, name: String, subDeviceUID: String) -> AudioObjectID? { nil }
    func destroyAggregate(_ deviceID: AudioObjectID) -> Bool { false }
    func aggregateDeviceUIDs() -> [String] { [] }
    func deviceUID(_ deviceID: AudioObjectID) -> String? { nil }
    func builtInOutputDeviceUID() -> String? { nil }
    func setDefaultOutputDevice(_ deviceID: AudioObjectID) -> Bool { false }
}

private func ap2Device(id: String = "AA:BB:CC:DD:EE:01", name: String = "Sonos Move", model: String = "S13",
                       access: AirPlayAccess = .open) -> DiscoveredDevice {
    let txt = ["deviceid": id, "model": model, "features": "0x445F8A00,0x1C340"]
    let (parsedID, outputID) = NativeDiscovery.parseDeviceID(txt)!
    let desc = DeviceDescriptor(name: name, address: "192.168.1.10", family: .ipv4, port: 7000, txtRecord: txt)
    return DiscoveredDevice(id: parsedID, descriptor: desc, outputID: outputID, isAirPlay2Supported: true,
                            access: access)
}

private func ap1Device(id: String = "AA:BB:CC:DD:EE:99", name: String = "Old Express",
                       access: AirPlayAccess = .open) -> DiscoveredDevice {
    let txt = ["deviceid": id, "model": "AirPort4,107"]
    let (parsedID, outputID) = NativeDiscovery.parseDeviceID(txt)!
    let desc = DeviceDescriptor(name: name, address: "192.168.1.20", family: .ipv4, port: 5000, kind: .raop, txtRecord: txt)
    return DiscoveredDevice(id: parsedID, descriptor: desc, outputID: outputID, isAirPlay2Supported: false,
                            access: access)
}

/// Waits until the backend has recorded the descriptor it fed the engine for
/// `device` (`fedDescriptors`), the address a DACP report is checked against.
private func awaitFed(_ backend: NativeBackend, _ device: DiscoveredDevice) async {
    await pollUntil { backend.stateQueue.sync { backend.fedDescriptors[device.id] != nil } }
}

/// An AP1-only receiver as the real ones advertise: its product sits under the
/// `_raop._tcp` TXT key `am`, with no `model` key anywhere in the record. An
/// AirPort Express and shairport-sync both look like this.
private func raopAMOnlyDevice(id: String = "AA:BB:CC:DD:EE:98", name: String = "Study Express",
                              am: String = "AirPort10,115") -> DiscoveredDevice {
    let txt = ["deviceid": id, "am": am]
    let (parsedID, outputID) = NativeDiscovery.parseDeviceID(txt)!
    let desc = DeviceDescriptor(name: name, address: "192.168.1.21", family: .ipv4, port: 5000, kind: .raop, txtRecord: txt)
    return DiscoveredDevice(id: parsedID, descriptor: desc, outputID: outputID, isAirPlay2Supported: false,
                            access: .open)
}

/// `systemVolume` defaults to a fresh ``FakeSystemVolume`` so EVERY call
/// site — all ~34 of them, unchanged — gets a hermetic double with no
/// explicit opt-in; NO test in this file ever constructs a real
/// `SystemOutputVolume` (see `FakeSystemVolume`'s doc comment for why that
/// matters). Tests that need to script a readback or fire
/// `onExternalChange` construct their own `FakeSystemVolume` and pass it
/// explicitly to get a handle on it.
private func makeBackend(
    /// `nil` (every pre-existing call site) = tone settings live for the session
    /// only, exactly like `btTrimStore`. The EQ tests pass a store over an
    /// isolated scratch directory so nothing touches real Application Support.
    eqStore: DeviceEQStore? = nil,
    passwordStore: AirPlayPasswordStoring? = nil,
    systemVolume: SystemVolumeControlling = FakeSystemVolume(),
    ptpHelperActivator: PTPHelperActivating = AlwaysReadyPTPHelperActivator(),
    connectVolume: @escaping @Sendable () -> Int = { AppSettings.defaultConnectVolume },
    processResolver: AudioProcessResolver = AudioProcessResolver(enumerator: EmptyAudioProcessEnumerator()),
    injectedPerAppCapture: PerAppCaptureCoordinator? = nil,
    injectedMeteringCapture: PerAppCaptureCoordinator? = nil,
    captureRetryDelay: TimeInterval = 2.0,
    captureRetryMaxBackoff: TimeInterval = 10.0,
    takeoverStripDelay: TimeInterval = 0,
    watchdogScheduler: SilenceWatchdogScheduling? = nil,
    silenceFallbackDelay: TimeInterval = NativeBackend.defaultSilenceFallbackDelay,
    systemDefaultOutputIsAirPlayClass: @escaping @Sendable () -> Bool = { false },
    /// The Mac's default-output UID. `nil` by default — no device, so the
    /// volume-ownership gate reads "not our aggregate" unless a test says otherwise.
    currentDefaultOutputUID: @escaping @Sendable () -> String? = { nil },
    /// The synced-local settle timing. Only `makeSyncedLocalBackend`'s tests
    /// reach the settle, and they run it on a `ManualDelayClock`, so the window
    /// here only has to be positive; the production defaults are pinned by tests
    /// that construct the backend directly.
    syncedLocalSettleWindow: TimeInterval = 1,
    syncedLocalTransitionHorizon: TimeInterval = 2.0,
    delayClock: @escaping NativeBackend.DelayClock = NativeBackend.dispatchDelayClock,
    uptimeClock: @escaping NativeBackend.UptimeClock = NativeBackend.dispatchUptimeClock,
    levelDelayClock: @escaping NativeBackend.DelayClock = NativeBackend.dispatchDelayClock,
    levelUptimeNanos: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
) -> (NativeBackend, SpyEngine, FakeDiscovery) {
    let engine = SpyEngine()
    let discovery = FakeDiscovery()
    let backend = NativeBackend(
        engineControl: engine, discoverySource: discovery, eqStore: eqStore,
        passwordStore: passwordStore,
        dacpEndpoint: FakeDACPEndpoint(),
        systemVolume: systemVolume, ptpHelperActivator: ptpHelperActivator,
        connectVolume: connectVolume, processResolver: processResolver,
        injectedPerAppCapture: injectedPerAppCapture,
        injectedMeteringCapture: injectedMeteringCapture,
        syncedLocalSettleWindow: syncedLocalSettleWindow,
        syncedLocalTransitionHorizon: syncedLocalTransitionHorizon,
        captureRetryDelay: captureRetryDelay,
        captureRetryMaxBackoff: captureRetryMaxBackoff,
        delayClock: delayClock,
        uptimeClock: uptimeClock,
        levelDelayClock: levelDelayClock,
        levelUptimeNanos: levelUptimeNanos,
        // 0 = the old synchronous `.takingOver` emit. The suite's scripted
        // activators resolve instantly, so the production debounce (which
        // exists to SUPPRESS the strip on fast resolutions) would hide the
        // very ordering the strip tests pin; only the debounce tests pass a
        // real delay.
        takeoverStripDelay: takeoverStripDelay,
        watchdogScheduler: watchdogScheduler,
        silenceFallbackDelay: silenceFallbackDelay,
        systemDefaultOutputIsAirPlayClass: systemDefaultOutputIsAirPlayClass,
        aggregateControl: NoOpAggregateControl(),
        currentDefaultOutputUID: currentDefaultOutputUID,
        // D7 (adversarial review, Seamless handoff T3): the real default
        // factory posix_spawns `/usr/bin/log stream`. Every other collaborator
        // this helper touches (`systemVolume`, `ptpHelperActivator`,
        // `aggregateControl`, …) is already swapped for a hermetic fake for
        // exactly this reason — this is that same convention, not a
        // `HeadlessRuntime`-gated production default (there is no precedent in
        // `NativeBackend`'s own init for auto-detecting tests at a production
        // default; every other collaborator is always real in production and
        // always swapped explicitly here).
        handoffWatcherFactory: { onBlockedAttempt in
            AirPlayHandoffWatcher(spawn: NoOpLogStream(), onBlockedAttempt: onBlockedAttempt)
        })
    return (backend, engine, discovery)
}

/// Inert `LogStreamSpawning` stand-in (D7): never spawns a real subprocess,
/// `isRunning` always false. Keeps this suite hermetic without exercising the
/// watcher's own logic — that's owed as a dedicated `AirPlayHandoffWatcherTests`
/// suite, out of scope here.
private final class NoOpLogStream: LogStreamSpawning, @unchecked Sendable {
    func start(onLine: @escaping @Sendable (String) -> Void,
                onTermination: @escaping @Sendable () -> Void) throws {}
    func stop() {}
    var isRunning: Bool { false }
}

/// A scripted `AudioProcessEnumerating` fake: hands back a fixed process list
/// so an `AudioProcessResolver` built on it resolves deterministically, with
/// no live Core Audio. Mirrors `NativeCaptureCoordinatorTests.FakeProcessEnumerator`.
private struct FakeProcessEnumerator: AudioProcessEnumerating {
    let processes: [RawAudioProcess]
    var parents: [pid_t: pid_t] = [:]
    func enumerateProcesses() -> [RawAudioProcess] { processes }
    func parentPID(of pid: pid_t) -> pid_t? { parents[pid] }
}

/// Builds an `AudioProcessResolver` where each bundle id resolves to exactly
/// ONE process object, at `pid = objectID` — mirrors
/// `NativeCaptureCoordinatorTests.singleProcessResolver`.
private func singleProcessResolver(_ bundleIDsToObjectIDs: [String: AudioObjectID]) -> AudioProcessResolver {
    let processes = bundleIDsToObjectIDs.map { bundleID, objectID in
        RawAudioProcess(objectID: objectID, pid: pid_t(objectID), bundleID: bundleID)
    }
    return AudioProcessResolver(enumerator: FakeProcessEnumerator(processes: processes))
}

/// A `ProcessAudioTap` that always succeeds (T8): `createAndStart` never
/// throws, so a coordinator built over it takes every bundle ID all the way
/// to `.capturing` — unlike the default empty-`processResolver` setup
/// (`EmptyAudioProcessEnumerator`), which fails fast at `.processNotYetAudible` by design
/// and is what most of this file uses to exercise routing TOPOLOGY independent
/// of real capture. Tests that need `.routedApps`/the mixer to reflect an app
/// that's actually (fakely) streaming — e.g. it must NOT be excluded as
/// "dead" — construct a coordinator with this tap instead.
private final class AlwaysSucceedsTap: ProcessAudioTap, @unchecked Sendable {
    var onBuffer: (@Sendable (CapturedBuffer) -> Void)?
    var onDefaultDeviceChanged: (@Sendable () -> Void)?
    func createAndStart(processes: Set<AudioProcess>, bundleID: String, muteBehavior: TapMuteBehavior) throws -> TapFormat {
        TapFormat(sampleRate: 48000, channels: 2, bitsPerSample: 32, isFloat: true, isInterleaved: false)
    }
    func teardown() {}
}

/// A `PerAppCaptureCoordinator` whose every `start(bundleID:)` reaches
/// `.capturing` (T8) for each of `bundleIDs` — pass as `injectedPerAppCapture:`
/// to `makeBackend`. Each bundle id needs its own resolvable process (T2's
/// per-bundle-id process-set resolution, unlike the old single wildcard-pid
/// resolver) — callers list every bundle id their test routes so all of them
/// resolve non-empty.
private func workingPerAppCapture(bundleIDs: [String]) -> PerAppCaptureCoordinator {
    var mapping: [String: AudioObjectID] = [:]
    for (offset, bundleID) in bundleIDs.enumerated() {
        mapping[bundleID] = AudioObjectID(9000 + offset)
    }
    return PerAppCaptureCoordinator(
        makeTap: { AlwaysSucceedsTap() }, processResolver: singleProcessResolver(mapping), muteBehavior: .mutedWhenTapped)
}

/// A scriptable `AudioProcessEnumerating` fake that records every
/// `enumerateProcesses()` call — proof `AudioProcessResolver.resolve(bundleID:)`
/// was invoked by a per-app capture start — while always resolving to the EMPTY
/// process set, so no real Core Audio tap is ever created: the routing
/// TOPOLOGY (`addOutput(_:streamId:)` + `.routedApps`) still runs. Replaces the
/// pre-multi-process `PIDRecorder`: the resolver's `enumerateProcesses()` seam
/// isn't parameterized by the target bundle id (it returns the same snapshot
/// regardless), so per-bundle-id "which one was asked" tracking is no longer
/// observable at this seam — a nonzero call count is the equivalent proxy for
/// "a capture attempt happened", which is exact wherever (as below) only ONE
/// bundle id is ever routed in the test.
private final class ResolveAttemptRecorder: AudioProcessEnumerating, @unchecked Sendable {
    private let lock = NSLock()
    private var _callCount = 0
    func enumerateProcesses() -> [RawAudioProcess] {
        lock.withLock { _callCount += 1 }
        return []
    }
    func parentPID(of pid: pid_t) -> pid_t? { nil }
    var callCount: Int { lock.withLock { _callCount } }
}

/// A `.device(id:)` route fixture.
private func route(_ bundleID: String, name: String, toDevice deviceID: String, volume: Int = 100) -> AppRoute {
    AppRoute(bundleID: bundleID, displayName: name, destination: .device(id: deviceID), volume: volume)
}

private func groupRoute(_ bundleID: String, name: String, toGroup groupID: String,
                        volume: Int = 100) -> AppRoute {
    AppRoute(bundleID: bundleID, displayName: name, destination: .group(id: groupID), volume: volume)
}

// MARK: T10 cross-component doubles
//
// The fakes below back the T10 full-chain tests: they let a test push
// ACTUAL captured buffers through the real per-app pipeline (PerAppCaptureCoordinator
// -> AppRouteMixer -> engine.write) and exercise the real NativeCaptureCoordinator's
// T4 exclusion logic through NativeBackend.updateAppRoutes, rather than only
// asserting on topology (streamAddCalls) as the existing T6/T7 tests do.

/// A `ProcessAudioTap` that always succeeds, self-registers with an external
/// registry keyed by the bundle ID it was started for (so a test can grab a
/// handle to THIS app's specific tap instance and `push(_:)` content into
/// it directly), and uses the engine's exact output format (44100/16-bit
/// interleaved S16) so buffers round-trip through the real `AVFormatConverter`
/// essentially unchanged — letting a test assert on exact byte content.
private final class BundleTaggingTap: ProcessAudioTap, @unchecked Sendable {
    var onBuffer: (@Sendable (CapturedBuffer) -> Void)?
    var onDefaultDeviceChanged: (@Sendable () -> Void)?
    var onRegister: (@Sendable (String) -> Void)?
    func createAndStart(processes: Set<AudioProcess>, bundleID: String, muteBehavior: TapMuteBehavior) throws -> TapFormat {
        onRegister?(bundleID)
        return TapFormat(sampleRate: 44100, channels: 2, bitsPerSample: 16, isFloat: false, isInterleaved: true)
    }
    func teardown() {}
    func push(_ buffer: CapturedBuffer) { onBuffer?(buffer) }
}

/// Thread-safe bundleID -> tap registry, populated by ``BundleTaggingTap/onRegister``.
private final class TapRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var byBundleID: [String: BundleTaggingTap] = [:]
    func register(_ bundleID: String, _ tap: BundleTaggingTap) { lock.withLock { byBundleID[bundleID] = tap } }
    func tap(for bundleID: String) -> BundleTaggingTap? { lock.withLock { byBundleID[bundleID] } }
}

/// A single-second, fixed-fill-byte, interleaved-S16-stereo `CapturedBuffer` —
/// every byte is `fill`, so a downstream write can be checked for cross-app
/// contamination with a trivial byte scan (0xAA never appears in app B's
/// stream, 0xBB never appears in app A's).
private func fingerprintedBuffer(fill: UInt8, frames: Int, atSecond sec: Int) -> CapturedBuffer {
    let data = Data(repeating: fill, count: frames * 2 /* ch */ * 2 /* bytes/sample */)
    return CapturedBuffer(channelData: [data], frameCount: frames, pts: timespec(tv_sec: sec, tv_nsec: 0))
}

/// A `SystemAudioTap` (the WHOLE-SYSTEM tap seam, not the per-app one) that
/// records the `excludedProcessObjectIDs` it was last created with — lets a
/// test drive the REAL ``NativeCaptureCoordinator`` (not a direct call to its
/// `updateRouting`) through `NativeBackend.updateAppRoutes` and observe T4's
/// exclusion list end to end.
private final class RecordingSystemTap: SystemAudioTap, @unchecked Sendable {
    var onBuffer: (@Sendable (CapturedBuffer) -> Void)?
    var onDefaultDeviceChanged: (@Sendable () -> Void)?
    private let lock = NSLock()
    private var _excludedProcessObjectIDs: Set<AudioObjectID> = []
    private var _createCount = 0
    func createAndStart(muteBehavior: TapMuteBehavior, excludedProcessObjectIDs: Set<AudioObjectID>) throws -> TapFormat {
        lock.withLock { _excludedProcessObjectIDs = excludedProcessObjectIDs; _createCount += 1 }
        return TapFormat(sampleRate: 44100, channels: 2, bitsPerSample: 16, isFloat: false, isInterleaved: true)
    }
    func teardown() {}
    var excludedProcessObjectIDs: Set<AudioObjectID> { lock.withLock { _excludedProcessObjectIDs } }
    var createCount: Int { lock.withLock { _createCount } }
}

private final class NoOpSink: PCMSink {
    func write(pcm: Data, pts: timespec) {}
}

private struct PassthroughConverter: PCMConverting {
    func convertToAirPlayPCM(_ buffer: CapturedBuffer) -> Data? { buffer.channelData.first }
}

/// A `ProcessAudioTap` whose `createAndStart` throws `.processNotYetAudible`
/// for the first `failuresBeforeSuccess` attempts, then succeeds — scripts
/// T8's bounded-retry recovery path (`NativeBackend.scheduleProcessNotYetAudibleRetry`)
/// deterministically.
private final class FlakyThenSucceedsTap: ProcessAudioTap, @unchecked Sendable {
    var onBuffer: (@Sendable (CapturedBuffer) -> Void)?
    var onDefaultDeviceChanged: (@Sendable () -> Void)?
    private let lock = NSLock()
    private var attempts = 0
    let failuresBeforeSuccess: Int
    init(failuresBeforeSuccess: Int) { self.failuresBeforeSuccess = failuresBeforeSuccess }
    func createAndStart(processes: Set<AudioProcess>, bundleID: String, muteBehavior: TapMuteBehavior) throws -> TapFormat {
        let n = lock.withLock { attempts += 1; return attempts }
        if n <= failuresBeforeSuccess {
            throw PerAppCaptureError.processNotYetAudible(bundleID: bundleID)
        }
        return TapFormat(sampleRate: 44100, channels: 2, bitsPerSample: 16, isFloat: false, isInterleaved: true)
    }
    func teardown() {}
    var attemptsMade: Int { lock.withLock { attempts } }
}

/// Collect non-level events until `predicate` holds. A predicate that never
/// holds fails at `SuiteWait`'s ceiling instead of hanging the suite.
private func collect(
    from backend: NativeBackend,
    until predicate: @escaping @Sendable ([BackendEvent]) -> Bool
) async -> [BackendEvent] {
    let stream = backend.makeEventStream()
    let box = EventBox()
    let satisfied = LockedBool(false)
    await confirmation("predicate satisfied") { done in
        let task = Task {
            for await event in stream {
                if case .level = event { continue }
                let all = await box.append(event)
                if predicate(all) { done(); satisfied.set(true); break }
            }
        }
        defer { task.cancel() }
        await SuiteWait.until("the collected events to satisfy the predicate") { satisfied.get() }
    }
    return await box.snapshot()
}

private actor EventBox {
    private var events: [BackendEvent] = []
    func append(_ e: BackendEvent) -> [BackendEvent] { events.append(e); return events }
    func snapshot() -> [BackendEvent] { events }
}

private func waitUntilStarted(
    _ engine: SpyEngine,
    sourceLocation: SourceLocation = #_sourceLocation
) async {
    await SuiteWait.until("the engine to start", sourceLocation: sourceLocation) { engine.didStart }
}

private func systemVolumeEvents(in events: [BackendEvent]) -> [Int] {
    events.compactMap { if case .systemVolumeChanged(let v) = $0 { return v } else { return nil } }
}

/// True iff the engine is NET holding `id` (more adds than removes observed).
/// The converge loop issues one add per on-transition and one remove per
/// off-transition, so an equal count means the last op was a remove.
private func netAdded(_ engine: SpyEngine, _ id: OutputID) -> Bool {
    let adds = engine.addedIDs.filter { $0 == id }.count
    let removes = engine.removedIDs.filter { $0 == id }.count
    return adds > removes
}

/// Drive `device` to a parked `.failed` (its adds NACK) and return the
/// number of engine add attempts consumed getting there.
private func parkDevice(
    _ backend: NativeBackend, _ engine: SpyEngine, _ discovery: FakeDiscovery,
    _ device: DiscoveredDevice
) async -> Int {
    engine.addFailures = [device.outputID.rawValue]
    _ = await collect(from: backend) { events in
        events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
    } after: { discovery.fire(.appeared(device)) }
    backend.setOutputSet([device.id])
    await pollUntil {
        if case .failed = backend.devices.first(where: { $0.id == device.id })?.connectionState { return true }
        return false
    }
    return engine.addedIDs.filter { $0 == device.outputID }.count
}

private func isFailedNow(_ backend: NativeBackend, _ id: String) -> Bool {
    if case .failed = backend.devices.first(where: { $0.id == id })?.connectionState { return true }
    return false
}

/// Discover an AP2 device, select it, and wait until it's streaming (`added`).
/// Returns once `engine.addedIDs` contains the device and its row is selected.
private func connectAP2(
    _ backend: NativeBackend, _ engine: SpyEngine, _ discovery: FakeDiscovery,
    _ device: DiscoveredDevice
) async {
    await startAndDiscover(backend, engine, discovery, device)
    backend.setOutputSet([device.id])
    await pollUntil { engine.addedIDs.contains(device.outputID) }
    await pollUntil { backend.devices.first { $0.id == device.id }?.isSelected == true }
}

/// Records the gate's capture ops in order, with no Core Audio tap / TCC prompt.
private final class FakeCapture: CaptureControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var _onLevel: (@Sendable (Float) -> Void)?
    private var _onStateChange: (@Sendable (NativeCaptureCoordinator.State) -> Void)?
    private var _onDeviceRateRebuild: (@Sendable () -> Void)?
    private var _ops: [String] = []
    private var _meteringActive = false
    /// How many times `start()` has actually been called — including a
    /// retry-driven restart, not just the first one (T16, E10). `ops` also
    /// records this (as another `"start"` entry), but a dedicated counter
    /// reads clearer at the call site of a retry-recovery test.
    private var _startCount = 0

    var onLevel: (@Sendable (_ rms: Float) -> Void)? {
        get { lock.withLock { _onLevel } }
        set { lock.withLock { _onLevel = newValue } }
    }
    /// T16, E10: fired by `fireState(_:)` to script the whole-system tap's
    /// state machine — `NativeBackend.start()` wires this exactly like the
    /// real `NativeCaptureCoordinator.onStateChange`.
    var onStateChange: (@Sendable (NativeCaptureCoordinator.State) -> Void)? {
        get { lock.withLock { _onStateChange } }
        set { lock.withLock { _onStateChange = newValue } }
    }
    /// Whole-system tap device/rate-rebuild seam (T2): the real coordinator
    /// fires this ONLY when a device/nominal-rate change rebuilt the tap — the
    /// rebuild that desyncs the AirPlay RTP timeline. Stored so a test can drive
    /// a simulated device/rate rebuild without a real Core Audio tap, then assert
    /// the backend's session-reset response. A benign exclusion-set rebuild (the
    /// synced-local sink attach) is faithfully modelled by simply NOT firing this.
    var onDeviceRateRebuild: (@Sendable () -> Void)? {
        get { lock.withLock { _onDeviceRateRebuild } }
        set { lock.withLock { _onDeviceRateRebuild = newValue } }
    }
    func start() { lock.withLock { _ops.append("start"); _startCount += 1 } }
    func stop() { lock.withLock { _ops.append("stop") } }

    /// Every ``WholeSystemEQPlan`` the backend published, in order. Recorded by
    /// REFERENCE on purpose: an `EQProcessor` carries the stage's filter memory,
    /// so "did this push reuse the same instance?" is a question only identity
    /// can answer, and a rebuilt instance is an audible tick on that stream.
    private var _eqPlans: [WholeSystemEQPlan] = []
    func setEQPlan(_ plan: WholeSystemEQPlan) { lock.withLock { _eqPlans.append(plan) } }
    var eqPlans: [WholeSystemEQPlan] { lock.withLock { _eqPlans } }
    func setMeteringActive(_ active: Bool) { lock.withLock { _meteringActive = active } }

    /// R14: records every `refreshExcludedProcessSet(forRelaunchedBundleID:)`
    /// call so a test can assert `NativeBackend.handleAppLaunched` /
    /// `handlePerAppCaptureHealthChange` re-resolve the whole-system tap's
    /// exclusion for a relaunched/now-audible bundle ID.
    private var _refreshedBundleIDs: [String] = []
    func refreshExcludedProcessSet(forRelaunchedBundleID bundleID: String) {
        lock.withLock { _refreshedBundleIDs.append(bundleID) }
    }
    var refreshedBundleIDs: [String] { lock.withLock { _refreshedBundleIDs } }

    /// R5: records the route table + denylist handed to `updateRouting`, in
    /// order, so a test can assert exactly WHICH bundle IDs the whole-system tap
    /// was told to exclude. The real coordinator turns `.device`-routed bundle
    /// IDs plus the denylist into excluded process object ids (covered by
    /// `NativeCaptureCoordinatorTests`); at THIS seam the question is only what
    /// `NativeBackend` decided to send, which is what the effective route table
    /// changes.
    private var _routingUpdates: [(appRoutes: [AppRoute], excludedBundleIDs: Set<String>)] = []
    func updateRouting(appRoutes: [AppRoute], excludedBundleIDs: Set<String>) {
        lock.withLock { _routingUpdates.append((appRoutes, excludedBundleIDs)) }
    }
    var routingUpdates: [(appRoutes: [AppRoute], excludedBundleIDs: Set<String>)] {
        lock.withLock { _routingUpdates }
    }
    /// The bundle IDs the LAST `updateRouting` call would have the whole-system
    /// tap exclude: every `.device`-routed bundle ID unioned with the denylist —
    /// i.e. `NativeCaptureCoordinator`'s own union rule, mirrored here.
    var lastExcludedBundleIDs: Set<String>? {
        guard let last = routingUpdates.last else { return nil }
        let routedAway = last.appRoutes
            .filter(\.destination.isDeviceRoute)
            .map(\.bundleID)
        return last.excludedBundleIDs.union(routedAway)
    }

    /// Fire a device/nominal-rate rebuild exactly as the real coordinator does
    /// from `recreateTap(cause: .deviceOrRateChange)` (T2), so a test can
    /// simulate the rate-renegotiation rebuild and observe `NativeBackend`'s
    /// session-reset response.
    func fireDeviceRateRebuild() {
        let handler = lock.withLock { _onDeviceRateRebuild }
        handler?()
    }

    /// Every start/stop, in the order they executed.
    var ops: [String] { lock.withLock { _ops } }
    /// Whether the tap is running right now — i.e. exactly when the real
    /// `.mutedWhenTapped` tap has the Mac's speakers muted.
    var isCapturing: Bool { lock.withLock { _ops.last == "start" } }
    /// Total `start()` calls so far (T16, E10) — see `_startCount`.
    var startCount: Int { lock.withLock { _startCount } }
    /// The last value passed to `setMeteringActive`, `false` until called.
    var meteringActive: Bool { lock.withLock { _meteringActive } }
    /// Fire `onLevel` as the real coordinator would — but only if metering is
    /// active, mirroring `NativeCaptureCoordinator.handleBuffer`'s gate so this
    /// fake is a faithful stand-in for the T-GATE test below.
    func fireLevelIfActive(_ rms: Float) {
        let (handler, active) = lock.withLock { (_onLevel, _meteringActive) }
        if active { handler?(rms) }
    }
    /// CAST-SYNC: every `setAirPlayPreDelay(ms:)` the backend issues, in order,
    /// so a test can assert the AirPlay feed is never held back on a selection
    /// with no Cast device in it.
    private var _preDelayMs: [Int] = []
    func setAirPlayPreDelay(ms: Int) { lock.withLock { _preDelayMs.append(ms) } }
    var preDelayMs: [Int] { lock.withLock { _preDelayMs } }

    /// Fire `onStateChange` as the real coordinator would on a transition
    /// (T16, E10) — drives `NativeBackend.handleCaptureCoordinatorStateChange`
    /// with no real Core Audio tap in the loop.
    func fireState(_ state: NativeCaptureCoordinator.State) {
        let handler = lock.withLock { _onStateChange }
        handler?(state)
    }
}

/// Bring a selected AP2 device to actually-streaming (`added`) so a whole-system
/// session reset has a live whole-system session to rebind.
private func startSelectAndStream(
    _ backend: NativeBackend, _ engine: SpyEngine, _ discovery: FakeDiscovery,
    _ capture: FakeCapture, _ device: DiscoveredDevice
) async {
    backend.captureCoordinator = capture
    backend.start()
    await waitUntilStarted(engine)
    _ = await collect(from: backend) { events in
        events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
    } after: { discovery.fire(.appeared(device)) }
    backend.setOutputSet([device.id])
    await pollUntil { engine.addedIDs.contains(device.outputID) }
}

/// Discover TWO AP2 devices in one start — a group route needs several
/// speakers known before it can be resolved against them.
private func startAndDiscoverPair(
    _ backend: NativeBackend, _ engine: SpyEngine, _ discovery: FakeDiscovery,
    _ first: DiscoveredDevice, _ second: DiscoveredDevice
) async {
    await startAndDiscover(backend, engine, discovery, first)
    _ = await collect(from: backend) { events in
        events.contains { if case .deviceAdded(let d) = $0 { return d.id == second.id } else { return false } }
    } after: { discovery.fire(.appeared(second)) }
    await pollUntil { engine.fedIDs.contains(second.outputID) }
}

/// Discover an AP2 device and wait until the backend knows it (so `outputIDs`
/// is populated and a route can bind to it).
private func startAndDiscover(
    _ backend: NativeBackend, _ engine: SpyEngine, _ discovery: FakeDiscovery,
    _ device: DiscoveredDevice
) async {
    backend.start()
    await waitUntilStarted(engine)
    _ = await collect(from: backend) { events in
        events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
    } after: { discovery.fire(.appeared(device)) }
    await pollUntil { engine.fedIDs.contains(device.outputID) }
}

/// Parse the sink's captured lines into `.airplay` JSON objects for `evt`,
/// optionally filtered to one device id (mirrors
/// `rebindRecoveryEmitsTelemetry...`'s local helpers).
private func telemetryLines(
    _ box: TelemetryLineBox, evt: String, device: String? = nil
) -> [[String: Any]] {
    box.snapshot().compactMap { line -> [String: Any]? in
        guard let data = line.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return nil }
        return obj
    }.filter {
        $0["cat"] as? String == "airplay" && $0["evt"] as? String == evt
            && (device == nil || $0["device"] as? String == device)
    }
}

/// A test-controlled hold point for the SpyEngine's async hooks: `hold()`
/// (called from inside an engine op) marks `entered` and suspends until the
/// test calls `open()` — the explicit open IS the synchronization. Once open
/// it stays open, so every later `hold()` returns at once.
private final class HoldPoint: @unchecked Sendable {
    private let lock = NSLock()
    private var _entered = false
    private var _open = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    var entered: Bool { lock.withLock { _entered } }
    func open() {
        let released = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            _open = true
            defer { waiting = [] }
            return waiting
        }
        for continuation in released { continuation.resume() }
    }
    func hold() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let passes = lock.withLock { () -> Bool in
                _entered = true
                if _open { return true }
                waiting.append(continuation)
                return false
            }
            if passes { continuation.resume() }
        }
    }
}

/// Every connection state a device's `deviceUpdated` events carried, in order.
private final class StateLog: @unchecked Sendable {
    private let lock = NSLock()
    private var states: [ConnectionState] = []
    func append(_ state: ConnectionState) { lock.withLock { states.append(state) } }
    var all: [ConnectionState] { lock.withLock { states } }
}

/// A password store whose writes run `onWillSet` before storing and `onSet`
/// after, unless `dropsWrites` makes them no-ops (a refused or denied
/// Keychain write).
private final class ScriptedPasswordStore: AirPlayPasswordStoring, @unchecked Sendable {
    private let inner = InMemoryAirPlayPasswordStore()
    private let lock = NSLock()
    private var removes = 0
    let dropsWrites: Bool
    /// Makes `removePairingKey` leave the key in place (a Keychain delete that failed).
    let keepsPairingKeys: Bool
    var onWillSet: (@Sendable () -> Void)?
    var onSet: (@Sendable () -> Void)?
    /// Runs after every `removePassword`.
    var onRemove: (@Sendable () -> Void)?
    init(dropsWrites: Bool = false, keepsPairingKeys: Bool = false) {
        self.dropsWrites = dropsWrites
        self.keepsPairingKeys = keepsPairingKeys
    }
    var removeCount: Int { lock.withLock { removes } }
    func password(for deviceID: String) -> String? { inner.password(for: deviceID) }
    func setPassword(_ password: String, for deviceID: String) {
        guard !dropsWrites else { return }
        onWillSet?()
        inner.setPassword(password, for: deviceID)
        onSet?()
    }
    func removePassword(for deviceID: String) {
        lock.withLock { removes += 1 }
        inner.removePassword(for: deviceID)
        onRemove?()
    }
    func pairingKey(for deviceID: String) -> String? { inner.pairingKey(for: deviceID) }
    func setPairingKey(_ key: String, for deviceID: String) { inner.setPairingKey(key, for: deviceID) }
    func removePairingKey(for deviceID: String) {
        guard !keepsPairingKeys else { return }
        inner.removePairingKey(for: deviceID)
    }
}

/// A once-latch for hooks that must act on their first invocation only.
private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    /// Returns whether the flag was ALREADY set (and sets it).
    func testAndSet() -> Bool { lock.withLock { let was = fired; fired = true; return was } }
}

/// A `PTPHelperActivating` that resolves `.ready` instantly until `arm()`ed,
/// after which every activation HOLDS until `release()` — how a race test
/// parks `convergeDevice` inside its widest suspension window
/// (`ensurePTPTakeover`) at a test-chosen moment.
private final class ArmableHoldingPTPActivator: PTPHelperActivating, @unchecked Sendable {
    var willWaitForClock: Bool { false }
    private let lock = NSLock()
    private var armed = false
    private let gate = HoldPoint()
    func arm() { lock.withLock { armed = true } }
    func release() { gate.open() }
    var holding: Bool { gate.entered }
    func activate(timeout: TimeInterval) async -> PTPHelperActivationOutcome {
        if lock.withLock({ armed }) { await gate.hold() }
        return .ready
    }
}

/// Collects every `.routedApps` name list emitted for one device, in order.
private final class RoutedAppsLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [[String]] = []
    func append(_ names: [String]) { lock.withLock { entries.append(names) } }
    var last: [String]? { lock.withLock { entries.last } }
}

/// Subscribe a `RoutedAppsLog` for `deviceID` BEFORE firing any stimulus.
private func subscribeRoutedApps(
    _ backend: NativeBackend, deviceID: String
) -> (RoutedAppsLog, Task<Void, Never>) {
    let log = RoutedAppsLog()
    // Create the stream HERE, not inside the `Task`. `makeEventStream` registers
    // its continuation with `stateQueue.async`, so creating it on the caller's
    // thread enqueues that registration BEFORE any stimulus the caller then
    // fires through `stateQueue.sync` — the serial queue does the ordering for
    // us, and `AsyncStream` buffers what is yielded before iteration begins.
    // Created inside the `Task`, registration races the stimulus: on an idle
    // machine the subscriber usually wins, and under load it loses and the
    // event is gone for good. That race is why a wait on `routedApps.last`
    // could hang forever — it read as flakiness only because the old wait
    // expired in silence.
    let stream = backend.makeEventStream()
    let task = Task {
        for await event in stream {
            if case .routedApps(let id, let names) = event, id == deviceID {
                log.append(names)
            }
        }
    }
    return (log, task)
}

/// A per-app capture that actually reaches `.capturing` for `com.foo.player`
/// — these tests are about the BIND gate, and a capture left failing (the
/// default `EmptyAudioProcessEnumerator` resolver) would mark the app dead and
/// republish an EMPTY topology mid-test, racing every assertion about the
/// bind itself.
private func succeedingPerAppCapture() -> PerAppCaptureCoordinator {
    PerAppCaptureCoordinator(
        makeTap: { FlakyThenSucceedsTap(failuresBeforeSuccess: 0) },
        processResolver: singleProcessResolver(["com.foo.player": 4242]),
        muteBehavior: .mutedWhenTapped)
}

/// A `ProcessAudioTap` that always succeeds and stores the
/// `onDefaultDeviceChanged` closure it was handed, so a test can force a
/// tap rebuild (`fireDeviceChange()`) at will — the per-app analogue of
/// `PerAppCaptureCoordinatorTests.FakeProcessTap`, needed here to drive
/// `NativeBackend`'s T4 rebind-recovery path (a rebuild with no death in
/// between is a "recapture", which triggers `resetAirPlaySessionForRoutedApp`).
private final class RebindTriggerTap: ProcessAudioTap, @unchecked Sendable {
    var onBuffer: (@Sendable (CapturedBuffer) -> Void)?
    var onDefaultDeviceChanged: (@Sendable () -> Void)?
    func createAndStart(processes: Set<AudioProcess>, bundleID: String, muteBehavior: TapMuteBehavior) throws -> TapFormat {
        TapFormat(sampleRate: 48000, channels: 2, bitsPerSample: 32, isFloat: true, isInterleaved: false)
    }
    func teardown() {}
    func fireDeviceChange() { onDefaultDeviceChanged?() }

    /// True once `PerAppCaptureCoordinator` has installed its device-change
    /// hook on this tap (`PerAppCaptureCoordinator.swift:355`/`:433`).
    ///
    /// **Every test must wait for this before calling
    /// `fireDeviceChange()`.** `fireDeviceChange()` is
    /// `onDefaultDeviceChanged?()` — a SILENT no-op while the hook is still
    /// nil, so a too-early call produces no recapture, no session reset, no
    /// rebind and no telemetry, and every downstream assertion then fails
    /// with an empty collection rather than pointing at the real cause.
    ///
    /// The coordinator installs the hook on its own async start path, which
    /// is NOT the same path as `engine.streamAddCalls` gaining the device —
    /// the precondition these tests used to poll on. Under XCTest, where
    /// each test method owned a whole process, the hook was always in place
    /// by then; under swift-testing's in-process concurrency it sometimes
    /// is not. Measured on this branch before the wait was added: the three
    /// tests below failed in 4 of 10 full-suite runs and 7 of 10 runs of
    /// `--filter NativeBackendTests`.
    var isArmed: Bool { onDefaultDeviceChanged != nil }
}

/// Thread-safe capture box for a `Telemetry._installTestSink` — the sink runs
/// on Telemetry's own writer queue, a different thread than the test body, so
/// appending straight into a plain `[String]` there would race the read here.
/// Mirrors `TelemetryTests`'s own private `Locked` helper (`TelemetryTests.swift`).
private final class TelemetryLineBox: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) { lock.lock(); lines.append(line); lock.unlock() }
    func snapshot() -> [String] { lock.lock(); defer { lock.unlock() }; return lines }
}

/// Thread-safe capture box for the errors a `StoreRecovery.onWriteFailure`
/// handler receives: that handler runs on whatever thread the failing store
/// call was on, so a plain `[Error]` would race the read in the test body.
/// Mirrors ``TelemetryLineBox`` above.
private final class StoreFailureBox: @unchecked Sendable {
    private let lock = NSLock()
    private var errors: [Error] = []
    func append(_ error: Error) { lock.lock(); errors.append(error); lock.unlock() }
    func snapshot() -> [Error] { lock.lock(); defer { lock.unlock() }; return errors }
}

/// A ``LocalPlaybackControlling`` double: records every call so a test can
/// assert the NativeBackend wiring without an `AVAudioEngine` or audio
/// hardware (mirrors `FakeCapture` for the whole-system tap seam).
private final class SpyLocalPlayback: LocalPlaybackControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var _added: [(bundleID: String, volume: Float)] = []
    private var _removed: [String] = []
    private var _volumes: [(bundleID: String, volume: Float)] = []
    private var _receiveCount = 0
    private var _started = false

    func addApp(bundleID: String, tapFormat: TapFormat, volume: Float) throws {
        lock.withLock { _added.append((bundleID, volume)) }
    }
    func removeApp(bundleID: String) { lock.withLock { _removed.append(bundleID) } }
    func setVolume(_ volume: Float, for bundleID: String) {
        lock.withLock { _volumes.append((bundleID, volume)) }
    }
    func receive(buffer: CapturedBuffer, for bundleID: String) {
        lock.withLock { _receiveCount += 1 }
    }
    func start() throws { lock.withLock { _started = true } }
    func stop() { lock.withLock { _started = false } }
    var onAppLevel: (@Sendable (_ bundleID: String, _ rms: Float) -> Void)?
    private var _meteringActive = false
    func setMeteringActive(_ active: Bool) { lock.withLock { _meteringActive = active } }
    var meteringActive: Bool { lock.withLock { _meteringActive } }

    private var _outputGains: [Float] = []
    func setOutputGain(_ gain: Float) { lock.withLock { _outputGains.append(gain) } }
    var outputGains: [Float] { lock.withLock { _outputGains } }

    var addedApps: [(bundleID: String, volume: Float)] { lock.withLock { _added } }
    var removedApps: [String] { lock.withLock { _removed } }
    var volumeSets: [(bundleID: String, volume: Float)] { lock.withLock { _volumes } }
    var receiveCount: Int { lock.withLock { _receiveCount } }
    var didStart: Bool { lock.withLock { _started } }
    /// The volume the player for `bundleID` was most recently ADDED at.
    func addedVolume(for bundleID: String) -> Float? {
        lock.withLock { _added.last { $0.bundleID == bundleID }?.volume }
    }
}

/// Records `.level`/`.appLevel` events (the two the other `collect` helpers
/// deliberately skip) with sync accessors so `pollUntil` can inspect them.
final class LevelSink: @unchecked Sendable {
    private let lock = NSLock()
    private var _device: [(id: String, rms: Float)] = []
    private var _app: [(bundleID: String, rms: Float)] = []
    func record(_ e: BackendEvent) {
        switch e {
        case .level(let id, let rms): lock.withLock { _device.append((id, rms)) }
        case .appLevel(let b, let rms): lock.withLock { _app.append((b, rms)) }
        default: break
        }
    }
    /// The most recent `.level` for `id`, or nil if none seen.
    func lastDeviceLevel(_ id: String) -> Float? { lock.withLock { _device.last { $0.id == id }?.rms } }
    /// Whether any `.appLevel` has been seen for `bundleID`.
    func hasAppLevel(_ bundleID: String) -> Bool { lock.withLock { _app.contains { $0.bundleID == bundleID } } }
    /// The most recent `.appLevel` for `bundleID`, or nil.
    func lastAppLevel(_ bundleID: String) -> Float? { lock.withLock { _app.last { $0.bundleID == bundleID }?.rms } }
}

/// Subscribe and record every `.level`/`.appLevel`. Caller cancels the task.
/// Shared with the BT and Cast suites, which meter through the same channel.
func subscribeLevels(_ backend: NativeBackend) -> (LevelSink, Task<Void, Never>) {
    let sink = LevelSink()
    let stream = backend.makeEventStream()
    let task = Task { for await event in stream { sink.record(event) } }
    return (sink, task)
}

/// A `NativeBackend.DelayClock` that runs nothing until the test says so: a
/// backed-off retry or a deadline waits in `pending` until `fireAll()`, so a
/// slow machine can no longer fire one between two of the test's own steps.
/// Shared with the BT-alignment suite, whose audition deadlines run on it too.
/// It also keeps a manual "now" (`uptime`) that only `advance(by:)` moves, firing
/// each job whose delay that move covers.
final class ManualDelayClock: @unchecked Sendable {
    private let lock = NSLock()
    private var now: TimeInterval = 0
    private var jobs: [(due: TimeInterval, work: DispatchWorkItem)] = []
    var clock: NativeBackend.DelayClock {
        { [self] delaySeconds, _, work in lock.withLock { jobs.append((now + delaySeconds, work)) } }
    }
    /// Like `clock`, but each fired job runs on the queue the backend named, which
    /// backend state owned by `stateQueue`, `captureControlQueue` or main requires.
    var queueHoppingClock: NativeBackend.DelayClock {
        { [self] delaySeconds, queue, work in
            clock(delaySeconds, queue, DispatchWorkItem { queue.async(execute: work) })
        }
    }
    var uptime: NativeBackend.UptimeClock {
        { [self] in lock.withLock { now } }
    }
    /// The same manual "now" in whole nanoseconds, for the backend's
    /// `levelUptimeNanos`.
    var uptimeNanos: @Sendable () -> UInt64 {
        { [self] in lock.withLock { UInt64((now * 1_000_000_000).rounded()) } }
    }
    /// Jobs scheduled and not yet fired or cancelled.
    var pendingCount: Int { lock.withLock { jobs.filter { !$0.work.isCancelled }.count } }
    /// Run every job scheduled so far, on the caller's thread, as if its delay
    /// had passed. A cancelled job is skipped, as `asyncAfter` would skip it.
    func fireAll() {
        let due = lock.withLock { () -> [DispatchWorkItem] in defer { jobs = [] }; return jobs.map(\.work) }
        for work in due where !work.isCancelled { work.perform() }
    }
    /// Move "now" forward, then run, on the caller's thread in scheduling order,
    /// every job now due. A cancelled job is skipped.
    func advance(by seconds: TimeInterval) {
        let due = lock.withLock { () -> [DispatchWorkItem] in
            now += seconds
            let ready = jobs.filter { $0.due <= now }.map(\.work)
            jobs.removeAll { $0.due <= now }
            return ready
        }
        for work in due where !work.isCancelled { work.perform() }
    }
}

/// A per-app capture over `BundleTaggingTap`s that self-register so a test can
/// push content into a specific bundle's tap — same shape the cross-stream
/// leakage test uses, factored out for the metering tests. Every bundle id the
/// test will start needs its own resolvable process (T2), so callers list them.
private func registeringPerAppCapture(
    muteBehavior: TapMuteBehavior, bundleIDs: [String], into registry: TapRegistry
) -> PerAppCaptureCoordinator {
    var mapping: [String: AudioObjectID] = [:]
    for (offset, bundleID) in bundleIDs.enumerated() {
        mapping[bundleID] = AudioObjectID(9500 + offset)
    }
    return PerAppCaptureCoordinator(
        makeTap: {
            let tap = BundleTaggingTap()
            tap.onRegister = { bundleID in registry.register(bundleID, tap) }
            return tap
        },
        processResolver: singleProcessResolver(mapping),
        muteBehavior: muteBehavior)
}

/// A CapturedBuffer whose RAW bytes are Float32 samples all equal to
/// `amplitude` — so `NativeCaptureCoordinator.rmsOfFloat32` (the metering-only
/// source's RMS) yields exactly `amplitude`. Used to drive `meteringCapture`
/// deterministically (its RMS reads Float32, unlike the S16 stream path).
private func float32Buffer(amplitude: Float, frames: Int, atSecond sec: Int) -> CapturedBuffer {
    let samples = [Float32](repeating: amplitude, count: frames * 2 /* stereo */)
    let data = samples.withUnsafeBytes { Data($0) }
    return CapturedBuffer(channelData: [data], frameCount: frames, pts: timespec(tv_sec: sec, tv_nsec: 0))
}

/// A `SyncedLocalSinkControlling` spy: records start/stop calls so a test
/// can `pollUntil` the sink is actually enabled/disabled before asserting
/// on the local device's meter. Mirrors
/// `NativeBackendSyncedLocalSelectionTests.SpySyncedLocalSink`, duplicated
/// here because that one is private to its own file.
private final class SpySyncedLocalSink: SyncedLocalSinkControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [String] = []
    private var _startError: Error?
    /// Scripts a sink that refuses to start (a real one throws when the
    /// AVAudioEngine will not run), so a test can drive the failure path.
    var startError: Error? {
        get { lock.withLock { _startError } }
        set { lock.withLock { _startError = newValue } }
    }
    func start() throws {
        let failure = lock.withLock { () -> Error? in _calls.append("start"); return _startError }
        if let failure { throw failure }
    }
    func stop() { lock.withLock { _calls.append("stop") } }
    func startObservingLifecycleEvents() { lock.withLock { _calls.append("startObserving") } }
    func stopObservingLifecycleEvents() { lock.withLock { _calls.append("stopObserving") } }
    func enqueue(interleavedFrames: UnsafePointer<Float>, frameCount: Int, pts: timespec) {}
    var calls: [String] { lock.withLock { _calls } }
}

/// A thread-safe `Bool` box standing in for the local Mac row's membership
/// in `GroupController.selectedDeviceIDs` — lets a test flip "is the Mac
/// selected" between `setOutputSet` calls. Mirrors
/// `NativeBackendSyncedLocalSelectionTests.LockedBool`, duplicated here for
/// the same reason as `SpySyncedLocalSink` above.
private final class LockedBool: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool
    init(_ v: Bool) { value = v }
    func get() -> Bool { lock.withLock { value } }
    func set(_ v: Bool) { lock.withLock { value = v } }
}

/// Wires a backend + `FakeCapture` + a synced-local-sink spy + a
/// `selectedDevicesQuery` reporting the Mac's membership from `macSelected`
/// — everything `setOutputSet`'s "Mac + ≥1 AirPlay" decision needs, with no
/// `AVAudioEngine`/real Core Audio in the loop.
/// `delayClock` has no default: the settle runs on it, so every caller says
/// how the settle fires — a `ManualDelayClock`'s `queueHoppingClock`, since the
/// settle runs on `stateQueue`.
private func makeSyncedLocalBackend(
    macSelectedByDefault: Bool,
    syncedLocalTransitionHorizon: TimeInterval = 2.0,
    delayClock: @escaping NativeBackend.DelayClock,
    uptimeClock: @escaping NativeBackend.UptimeClock = NativeBackend.dispatchUptimeClock,
    levelDelayClock: @escaping NativeBackend.DelayClock = NativeBackend.dispatchDelayClock
) -> (NativeBackend, SpyEngine, FakeDiscovery, FakeCapture, SpySyncedLocalSink, LockedBool) {
    let (backend, engine, discovery) = makeBackend(
        syncedLocalTransitionHorizon: syncedLocalTransitionHorizon,
        delayClock: delayClock,
        uptimeClock: uptimeClock,
        levelDelayClock: levelDelayClock)
    let capture = FakeCapture()
    backend.captureCoordinator = capture
    let sink = SpySyncedLocalSink()
    backend.syncedLocalSinkFactory = { sink }
    let macSelected = LockedBool(macSelectedByDefault)
    backend.selectedDevicesQuery = { id in
        id == NativeBackend.localDeviceID ? macSelected.get() : false
    }
    return (backend, engine, discovery, capture, sink, macSelected)
}

/// Whether the engine's live session for `outputID` is on the speaker's own
/// whole-system home stream. Stream 0 does not count: a scope test that accepted
/// it would pass on a device the whole-system domain never actually moved.
private func onAWholeSystemStream(_ engine: SpyEngine, _ outputID: OutputID) -> Bool {
    guard let live = engine.liveStream(of: outputID) else { return false }
    return SpyEngine.isWholeSystem(live)
}

/// Whether the engine's live session for `outputID` is a PER-APP one —
/// `AppRouteMixer` allocates those upward from 1, below the whole-system homes.
private func onAPerAppStream(_ engine: SpyEngine, _ outputID: OutputID) -> Bool {
    guard let live = engine.liveStream(of: outputID) else { return false }
    return live >= 1 && live < SpyEngine.wholeSystemStreamIDBase
}

private func pollUntil(timeout: TimeInterval? = nil,
    sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: @escaping () -> Bool
) async {
    await SuiteWait.until(timeout: timeout, sourceLocation: sourceLocation, condition)
}

/// Runs every job already queued on `stateQueue`, then every job those queued
/// on `captureControlQueue` (the capture gate, tap starts and stops).
private func drainQueues(_ backend: NativeBackend) {
    backend.stateQueue.sync {}
    backend.captureControlQueue.sync {}
}

/// Waits for every per-app bind, unbind and rebind queued on `bindTail` so far,
/// twice over, so a bind that a finished op queued in turn has run too.
private func awaitBindsSettled(_ backend: NativeBackend) async {
    for _ in 0..<2 {
        drainQueues(backend)
        let tail = backend.stateQueue.sync { backend.bindTail }
        await tail.value
    }
    drainQueues(backend)
}

/// Waits until no converge holds a `converging` slot and no volume push is in
/// flight, after draining both queues. A converge claims its slot inside the
/// same `stateQueue` block that decides it, and releases it only after its
/// engine op and post-op write, so a negative check read after this sees every
/// op such a converge would have issued.
private func awaitConvergesSettled(
    _ backend: NativeBackend, sourceLocation: SourceLocation = #_sourceLocation
) async {
    drainQueues(backend)
    await SuiteWait.until("every converge and volume push to finish", sourceLocation: sourceLocation) {
        backend.stateQueue.sync { backend.converging.isEmpty && backend.volumeInFlight.isEmpty }
    }
    drainQueues(backend)
}

/// Records every event a backend emits from the moment `recordEvents` returns.
/// Reads are synchronous so `pollUntil` can inspect them. `flush(_:)` makes a
/// negative check exact: it emits a marker on `stateQueue` and waits for it, and
/// the stream delivers in emit order, so every event emitted before the call
/// has been recorded when it returns.
private final class EventRecorder: @unchecked Sendable {
    /// No real system volume is negative, so the marker cannot be mistaken
    /// for a real event.
    static let marker = -1
    private let lock = NSLock()
    private var recorded: [BackendEvent] = []
    private var markersSeen = 0
    private var markersSent = 0
    /// Every event so far, markers left out.
    var events: [BackendEvent] { lock.withLock { recorded } }
    func record(_ event: BackendEvent) {
        lock.withLock {
            if case .systemVolumeChanged(let volume) = event, volume == Self.marker {
                markersSeen += 1
            } else {
                recorded.append(event)
            }
        }
    }
    func flush(_ backend: NativeBackend, sourceLocation: SourceLocation = #_sourceLocation) async {
        let target = lock.withLock { () -> Int in markersSent += 1; return markersSent }
        backend.stateQueue.sync { backend.emit(.systemVolumeChanged(volume: Self.marker)) }
        await SuiteWait.until("the flush marker to come through the event stream",
                              sourceLocation: sourceLocation) {
            self.lock.withLock { self.markersSeen >= target }
        }
    }
}

/// Subscribe an `EventRecorder`. The caller cancels the task.
private func recordEvents(_ backend: NativeBackend) -> (EventRecorder, Task<Void, Never>) {
    let recorder = EventRecorder()
    let stream = backend.makeEventStream()
    let task = Task { for await event in stream { recorder.record(event) } }
    return (recorder, task)
}

/// A speaker a test discovers and never selects, so `awaitStateReportsApplied`
/// has a report whose effect it can see.
private func discoverMarker(_ backend: NativeBackend, _ discovery: FakeDiscovery) async -> DiscoveredDevice {
    let marker = ap2Device(id: "AA:BB:CC:DD:EE:FE", name: "Marker")
    discovery.fire(.appeared(marker))
    await pollUntil { backend.devices.first { $0.id == marker.id }?.isAvailable == true }
    return marker
}

/// Pushes a `.failed` report for `marker` and waits until the backend shows it
/// unavailable. The backend applies the engine's state reports one at a time,
/// in order, so every report pushed before this one has been applied by then.
private func awaitStateReportsApplied(
    _ backend: NativeBackend, _ engine: SpyEngine, marker: DiscoveredDevice
) async {
    engine.pushState(marker.outputID, .failed)
    await pollUntil { backend.devices.first { $0.id == marker.id }?.isAvailable == false }
}

/// Poll the spy until a `setVolume(outputID, value)` call lands (the push is
/// fire-and-forget through a Task, so it's not synchronous with the apply).
private func waitForVolumePush(
    _ engine: SpyEngine, _ outputID: OutputID, _ value: Double,
    timeout: TimeInterval? = nil,
    sourceLocation: SourceLocation = #_sourceLocation
) async -> Bool {
    func landed() -> Bool {
        engine.volumeCalls.contains { $0.0 == outputID && abs($0.1 - value) < 0.001 }
    }
    await SuiteWait.until("a setVolume(\(outputID), \(value)) call to reach the engine",
                          timeout: timeout, sourceLocation: sourceLocation, landed)
    return landed()
}

/// Thread-safe call counter for the routing hook (fired on the caller's
/// thread, which for these chokepoints is the caller of `setOutputSet`).
private final class HookCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0
    func bump() { lock.withLock { _count += 1 } }
    var count: Int { lock.withLock { _count } }
}

private final class ManualWatchdogScheduler: SilenceWatchdogScheduling, @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [(id: Int, body: @Sendable () -> Void)] = []
    private var nextID = 0
    private var _armCount = 0
    private var _delays: [TimeInterval] = []

    func schedule(after delay: TimeInterval, _ body: @escaping @Sendable () -> Void) -> SilenceWatchdogToken {
        lock.lock(); defer { lock.unlock() }
        let id = nextID; nextID += 1; _armCount += 1
        _delays.append(delay)
        pending.append((id, body))
        return Token(id: id, scheduler: self)
    }

    fileprivate func cancel(id: Int) {
        lock.withLock { pending.removeAll { $0.id == id } }
    }

    /// Total number of countdowns ever armed (for asserting "never armed").
    var armCount: Int { lock.withLock { _armCount } }
    /// Whether any countdown is currently armed (scheduled, not fired/cancelled).
    var hasPending: Bool { lock.withLock { !pending.isEmpty } }
    /// The delay of the MOST RECENT `schedule` call (Fix C: lets a test assert
    /// which delay — the always-on silence delay vs the wake-restore preference —
    /// an arm used). `nil` before anything was scheduled.
    var lastDelay: TimeInterval? { lock.withLock { _delays.last } }

    /// Fire (and consume) every pending countdown — the deterministic "T elapsed".
    func fireAll() {
        let bodies = lock.withLock { () -> [@Sendable () -> Void] in
            let b = pending.map(\.body); pending.removeAll(); return b
        }
        for body in bodies { body() }
    }

    private final class Token: SilenceWatchdogToken {
        let id: Int
        weak var scheduler: ManualWatchdogScheduler?
        init(id: Int, scheduler: ManualWatchdogScheduler) { self.id = id; self.scheduler = scheduler }
        func cancel() { scheduler?.cancel(id: id) }
    }
}

private func takeoverEvents(in events: [BackendEvent]) -> [TakeoverStatus?] {
    events.compactMap { event -> TakeoverStatus?? in
        if case .takeoverStatus(let status) = event { return .some(status) }
        return nil
    }
}

/// Hermetic tests for ``NativeBackend`` (T-NB-BACKEND-1): a spy ``EngineControlling``
/// (records ops, fires synthetic state transitions) + an injected ``DiscoverySource``
/// double (feeds `DiscoveryEvent`s synchronously). No engine thread, no C cluster,
/// no `NWBrowser`, no network, no TCC.
///
/// Covers: `deviceAdded` on discovery, AP1 surfaced-available-and-engine-driven,
/// `deviceUpdated` on an out-of-band engine state transition, best-effort
/// convergence (D4), and the mute stash/restore shim.
///
/// These run in PARALLEL. Every test here builds its own backend/engine/discovery
/// and asserts only on those instances, so two running at once cannot see each
/// other. The tests that genuinely CANNOT — the ones that install the
/// process-global `Telemetry` sink, plus the two that drive the real Core Audio
/// aggregate — live in ``SerializedSharedState/NativeBackendGlobalStateTests`` at
/// the bottom of this file, which explains where the line is drawn. A new test
/// that touches either belongs in THAT suite, not this one.
@Suite struct NativeBackendTests {

    private let isolation = TestIsolation(owner: "NativeBackendTests")

    // MARK: AirPlay-1 perceptual volume curve (the "cliff at ~50%" fix, 2026-07-22)

    /// The AP1 curve must keep the WHOLE slider audible: it compresses UI 0–100
    /// onto the top of the AirPlay range so the C map (`-30 + 0.3·pct`) never
    /// lands below `airPlay1MinVolumeDB`. Endpoints, monotonicity, and the "never
    /// below the floor" invariant are the contract; the exact floor is tuned by ear.
    @Test func engineVolumeAP1KeepsWholeSliderAudible() {
        // Helper: normalized 0…1 → the AirPlay dB the C layer will send.
        func dB(_ normalized: Double) -> Double { -30.0 + 0.3 * (normalized * 100.0) }

        // 100% → 0 dB (full), 0% → the floor (not −30 dB).
        #expect(abs(NativeBackend.engineVolumeAP1(100) - 1.0) <= 0.001)
        #expect(abs(dB(NativeBackend.engineVolumeAP1(0)) - NativeBackend.airPlay1MinVolumeDB) <= 0.2)

        // Every position, including the bottom, stays at or above the floor —
        // this is exactly what the linear map failed to do (0% → −30 dB → silent).
        for pct in 0...100 {
            #expect(
                dB(NativeBackend.engineVolumeAP1(pct)) >=
                NativeBackend.airPlay1MinVolumeDB - 0.001,
                "AP1 volume at \(pct)% dropped below the perceptual floor")
        }

        // Monotonically non-decreasing across the slider.
        for pct in 1...100 {
            #expect(
                NativeBackend.engineVolumeAP1(pct) >=
                NativeBackend.engineVolumeAP1(pct - 1),
                "AP1 volume curve is not monotonic at \(pct)%")
        }

        // AP2 path is untouched: linear 0…1 (0% → −30 dB is fine on AP2 receivers).
        #expect(abs(NativeBackend.engineVolume(0) - 0.0) <= 0.001)
        #expect(abs(NativeBackend.engineVolume(50) - 0.5) <= 0.001)
        #expect(abs(NativeBackend.engineVolume(100) - 1.0) <= 0.001)
    }

    // MARK: Tests

    /// An AP2 discovery `.appeared` surfaces `deviceAdded` (available, AP2) and
    /// feeds the engine's descriptor so it becomes addOutput-able.
    @Test func discoveryAppearedEmitsDeviceAddedAndFeedsEngine() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device()
        let events = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        let added = events.compactMap { if case .deviceAdded(let d) = $0 { return d } else { return nil } }
        let d = added.first { $0.id == device.id }
        #expect(d != nil)
        #expect(d?.supportsAirPlay2 == true)
        #expect(d?.isAvailable == true)
        #expect(d?.name == "Sonos Move")
        #expect(d?.kind == .sonos)
        // The advertised TXT `model` is KEPT, not just used to guess the kind
        // and thrown away: the phone's sync events report it.
        #expect(d?.model == "S13")

        // The engine got the AP2 descriptor.
        await pollUntil { engine.fedIDs.contains(device.outputID) }
        #expect(engine.fedIDs.contains(device.outputID), "AP2 device should be fed to the engine")
    }

    /// An AP1-only device is surfaced `deviceAdded` AVAILABLE (it drives through the
    /// shared engine now, T7) but with `supportsAirPlay2 == false` — the flag stays
    /// false because it means "no perfect multi-room sync", not "unsupported". Its
    /// descriptor is fed to the engine exactly like an AP2 device's.
    @Test func airPlay1SurfacedAvailableAndFed() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let ap1 = ap1Device()
        let events = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == ap1.id } else { return false } }
        } after: { discovery.fire(.appeared(ap1)) }

        let d = events.compactMap { if case .deviceAdded(let x) = $0 { return x } else { return nil } }.first { $0.id == ap1.id }
        #expect(d?.supportsAirPlay2 == false, "AP1 keeps supportsAirPlay2==false — it means 'no perfect sync', still true")
        #expect(d?.isAvailable == true, "an AP1 receiver is reachable and engine-driveable now (T7)")

        // Fed to the engine so it becomes addOutput-able, same as an AP2 device.
        await pollUntil { engine.fedIDs.contains(ap1.outputID) }
        #expect(engine.fedIDs.contains(ap1.outputID), "AP1 device must be fed to the shared engine (T7)")
    }

    /// A `_raop._tcp` receiver that names its product only under TXT `am` still
    /// reaches the phone with a model. Drop the `am` fallback from
    /// `advertisedModel(for:)` and this goes red: `model` is nil for every
    /// AirPort Express and shairport-sync on the network, because none of them
    /// advertises the `model` key the AP2 path reads.
    @Test func raopReceiverAdvertisingOnlyAMStillReportsItsModel() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let raop = raopAMOnlyDevice()
        let events = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == raop.id } else { return false } }
        } after: { discovery.fire(.appeared(raop)) }

        let d = events.compactMap { if case .deviceAdded(let x) = $0 { return x } else { return nil } }.first { $0.id == raop.id }
        #expect(d?.model == "AirPort10,115", "an AP1-only receiver's `am` product must land in Device.model")
    }

    /// Turns red if a HomePod its owner renamed stops being a HomePod: its
    /// `AudioAccessoryN,M` model code is the only thing that still says so, and
    /// without it a mini called "Kitchen" draws the generic speaker glyph.
    @Test func aRenamedHomePodIsStillAHomePodByItsModelCode() {
        #expect(NativeBackend.kind(for: ap2Device(name: "Kitchen", model: "AudioAccessory5,1")) == .homePod)
        #expect(NativeBackend.kind(for: ap2Device(name: "Kitchen", model: "AudioAccessory6,1")) == .homePod)
        #expect(NativeBackend.kind(for: ap2Device(name: "Kitchen", model: "S13")) == .generic)
    }

    /// Selecting an AP1 device converges it through the SAME engine surface as AP2:
    /// it is `addOutput`-ed, marked selected/available/connected, and accepts
    /// volume + mute control (which reach `engine.setVolume`). `supportsAirPlay2`
    /// stays false throughout — the flag is not a gate any more (T7).
    @Test func airPlay1ConvergesAndDrives() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let ap1 = ap1Device()
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == ap1.id } else { return false } }
        } after: { discovery.fire(.appeared(ap1)) }

        // Select it → converge → addOutput.
        backend.setOutputSet([ap1.id])
        await pollUntil {
            let d = backend.devices.first { $0.id == ap1.id }
            return d?.isSelected == true && engine.addedIDs.contains(ap1.outputID)
        }
        let selected = backend.devices.first { $0.id == ap1.id }
        #expect(selected?.isSelected == true, "a selected AP1 device converges on (T7)")
        #expect(selected?.isAvailable == true)
        #expect(selected?.supportsAirPlay2 == false, "converging must NOT flip the AP1 sync flag")
        #expect(selected?.connectionState == .connected, "a driven AP1 device reaches .connected")
        #expect(engine.addedIDs.contains(ap1.outputID), "AP1 device must be addOutput-ed (T7)")

        // Volume + mute reach the engine through the ordinary surface.
        backend.setVolume(42, for: ap1.id)
        await pollUntil { engine.volumeCalls.contains { $0.0 == ap1.outputID } }
        #expect(engine.volumeCalls.contains { $0.0 == ap1.outputID },
                      "setVolume on an AP1 device must reach engine.setVolume (T7)")

        backend.setMuted(true, for: ap1.id)
        await pollUntil { backend.devices.first { $0.id == ap1.id }?.isMuted == true }
        #expect(backend.devices.first { $0.id == ap1.id }?.isMuted == true,
                       "mute works on an AP1 device (stashed-volume shim, shared path)")
    }

    /// END-TO-END AP1 (classic RAOP) LIVE-PATH INTEGRATION TEST — the test that
    /// would have caught the two live-feed gaps (kind never `.raop`; `parsedID`
    /// nil for name-derived gear). It drives a REALISTIC classic-RAOP service —
    /// `"<12-hex>@<display>"` instance name, `_raop._tcp`, NO `deviceid` TXT, NO
    /// `features` TXT (exactly what shairport-sync / AirPort Express advertise) —
    /// through the ACTUAL `NativeDiscovery` → `descriptor(from:)` production, then
    /// as far through `NativeBackend`'s converge/feed toward the engine as the
    /// harness allows, and asserts the ENGINE-facing descriptor routes to
    /// `output_raop`. Fully deterministic: no live network, no real engine.
    @Test func classicRaopDiscoversAndFeedsEngineAsRaopEndToEnd() async {
        // A realistic classic-RAOP advert: MAC-prefixed instance name, _raop._tcp,
        // and an EMPTY TXT record — no `deviceid`, no `features`.
        let instanceName = "6B2E52B73717@Kitchen Speaker"
        let service = ResolvedService(
            serviceType: .raop,
            name: instanceName,
            hostname: "kitchen.local",
            address: "192.168.1.77",
            family: .ipv4,
            port: 5000,
            txtRecord: [:]
        )

        // (1) Drive the REAL NativeDiscovery → descriptor(from:) production.
        let browser = ScriptedBrowser()
        let discovery = NativeDiscovery(browser: browser)
        let box = DiscoveredBox()
        discovery.onEvent = { if case .appeared(let d) = $0 { box.set(d) } }
        discovery.start()
        browser.resolve(service)                    // re-dispatched onto discovery's serial queue
        await pollUntil { box.get() != nil }
        discovery.stop()
        guard let discovered = box.get() else {
            Issue.record("a classic-RAOP service must surface as .appeared (not be dropped)")
            return
        }

        // The produced engine-facing DeviceDescriptor:
        let descriptor = discovered.descriptor
        //  - routes to output_raop, not the AP2 gate (Gap A).
        #expect(descriptor.kind == .raop,
                       "a _raop._tcp service must produce kind == .raop so feedDescriptor targets output_raop")
        //  - keeps the raw "<12-hex>@…" prefix so raop_device_cb can parse the id.
        #expect(descriptor.name == instanceName,
                       "the raw 12-hex '@' prefix must survive to the engine for raop_device_cb's safe_hextou64")
        //  - has a non-nil parsedID (Gap B: updateDiscovery throws invalidDescriptor otherwise).
        #expect(descriptor.parsedID != nil,
                        "parsedID must be non-nil (deviceid injected from the name) or updateDiscovery rejects it")
        //  - three-way sync: parsedID == the name-derived OutputID == the raw hex.
        #expect(descriptor.parsedID == discovered.outputID,
                       "parsedID (from injected deviceid) must equal the name-derived OutputID")
        #expect(discovered.outputID.rawValue == 0x6B2E52B73717,
                       "OutputID is the 12-hex prefix the C side parses from the name")
        #expect(descriptor.txtRecord["deviceid"] == "6B:2E:52:B7:37:17",
                       "the injected deviceid is the canonical colon-hex form parsedID/raop_device_cb agree on")
        //  - classified AP1-only and available.
        #expect(!(discovered.isAirPlay2Supported), "a raop-only device classifies AP1-only")
        #expect(discovered.isAvailable, "a live AP1 receiver is available")

        // (2) Drive that DiscoveredDevice through NativeBackend toward the engine
        // and assert the descriptor the ENGINE actually receives still routes to
        // output_raop (kind == .raop) with the raw name intact.
        let (backend, engine, fakeDiscovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == discovered.id } else { return false } }
        } after: { fakeDiscovery.fire(.appeared(discovered)) }

        // The mapped, user-facing device is AP1-only and available.
        let mapped = backend.devices.first { $0.id == discovered.id }
        #expect(mapped?.supportsAirPlay2 == false, "AP1 stays AP1-only through the backend")
        #expect(mapped?.isAvailable == true)
        #expect(mapped?.name == "Kitchen Speaker", "the user-facing name is the stripped display name")

        // Select it → converge → updateDiscovery + addOutput on the shared engine.
        backend.setOutputSet([discovered.id])
        await pollUntil {
            engine.fedIDs.contains(discovered.outputID) && engine.addedIDs.contains(discovered.outputID)
        }

        let fed = engine.fedDescriptorList.first { $0.parsedID == discovered.outputID }
        #expect(fed != nil, "the AP1 device must be fed to engine.updateDiscovery")
        #expect(fed?.kind == .raop,
                       "the engine feed routes AP1 to airplayengine_feed_raop_device (output_raop), NOT output_airplay")
        #expect(fed?.name == instanceName,
                       "the raw hex-prefixed name reaches the engine so raop_device_cb parses the id from it")
        #expect(engine.addedIDs.contains(discovered.outputID),
                      "the AP1 device is addOutput-ed on the shared engine")
    }

    // MARK: Current (local) device (BUG B)

    /// `start()` surfaces the Mac's own output as a local device: isLocalDevice,
    /// kind == .localMac, available, supportsAirPlay2 == false — mirroring
    /// MockBackend's local fixture so the popover renders a "Current Device" row.
    @Test func startSurfacesLocalCurrentDevice() async {
        let (backend, engine, _) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        // Poll: the local device is added on stateQueue at start().
        await pollUntil { backend.devices.contains { $0.isLocalDevice } }
        let local = backend.devices.first { $0.isLocalDevice }
        #expect(local != nil, "NativeBackend must surface a current/local device")
        #expect(local?.kind == .localMac)
        #expect(local?.isAvailable == true)
        #expect(local?.supportsAirPlay2 == false, "local device mirrors MockBackend: not AP2")
        #expect(local?.id == NativeBackend.localDeviceID)
        #expect(!(local?.name.isEmpty ?? true), "local device must have a name")
    }

    /// The local device is emitted as a `deviceAdded` event to subscribers.
    @Test func localDeviceEmittedAsDeviceAdded() async {
        let (backend, _, _) = makeBackend()
        let events = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.isLocalDevice } else { return false } }
        } after: { backend.start() }
        defer { backend.stop() }

        let local = events.compactMap { if case .deviceAdded(let d) = $0, d.isLocalDevice { return d } else { return nil } }.first
        #expect(local != nil, "local device should arrive as deviceAdded")
        #expect(local?.kind == .localMac)
    }

    /// The local device is NEVER fed to the engine nor addOutput-ed, even when a
    /// `setOutputSet` names it (it is not AP2, so it is structurally skipped).
    @Test func localDeviceNeverReachesEngine() async {
        let (backend, engine, _) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)
        await pollUntil { backend.devices.contains { $0.isLocalDevice } }

        backend.setOutputSet([NativeBackend.localDeviceID])
        await awaitConvergesSettled(backend)

        #expect(engine.fedIDs.isEmpty, "local device must NOT be fed to the engine")
        #expect(engine.addedIDs.isEmpty, "local device must NEVER be addOutput-ed")
    }

    // MARK: Current (local) device — volume/mute (SystemVolumeControlling)
    //
    // Only the local row's MUTE still drives `SystemVolumeControlling` directly
    // (`NativeBackend.setMuted`'s `id == localDeviceID` branch) — real hardware
    // mute. Its VOLUME no longer does: the row is the Mac's own fader now, a trim
    // under Main Out, and the hardware write belongs solely to
    // `setMasterGain(mirrorToSystemVolume: true)`. Neither ever reaches the
    // engine. `FakeSystemVolume` (file scope, above) keeps every one of these
    // hermetic — no Core Audio HAL read/write, no property listener, ever
    // touches the developer's real Mac.

    /// `setVolume` on the local id optimistically echoes the model — and now
    /// touches NEITHER the engine (no `outputIDs` entry) NOR the system-volume
    /// hardware seam: the local row is the Mac's own fader (a trim under Main),
    /// and the hardware write belongs solely to
    /// `setMasterGain(mirrorToSystemVolume: true)`. What it DOES drive is the
    /// synced-local-sink gain (W1), which this hermetic double doesn't observe.
    @Test func setVolumeOnLocalDeviceEchoesModelWithoutWritingHardware() async {
        let volume = FakeSystemVolume()
        let (backend, engine, _) = makeBackend(systemVolume: volume)
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)
        await pollUntil { backend.devices.contains { $0.isLocalDevice } }

        let events = await collect(from: backend) { events in
            events.contains {
                if case .deviceUpdated(let d) = $0 { return d.isLocalDevice && d.volume == 70 }
                return false
            }
        } after: { backend.setVolume(70, for: NativeBackend.localDeviceID) }

        #expect(events.contains {
            if case .deviceUpdated(let d) = $0 { return d.isLocalDevice && d.volume == 70 }
            return false
        }, "setVolume on the local id must echo the model")
        #expect(volume.volumeCalls.isEmpty, "the local fader must never write the system volume — that write belongs solely to Main Out")
        #expect(engine.volumeCalls.isEmpty, "local volume must never reach the engine")
    }

    /// `setMuted` on the local id goes through REAL hardware mute — deliberately
    /// NOT the engine path's volume-0-with-stash shim. Proven two ways: the
    /// engine never sees a `setVolume` call, and the model's `volume` field is
    /// untouched by the mute (the shim would have forced it to 0).
    @Test func setMutedOnLocalDeviceUsesRealHardwareMuteNotVolumeShim() async {
        let volume = FakeSystemVolume(muted: false)
        let (backend, engine, _) = makeBackend(systemVolume: volume)
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)
        await pollUntil { backend.devices.first { $0.isLocalDevice }?.isMuted == false }

        backend.setMuted(true, for: NativeBackend.localDeviceID)
        await pollUntil { backend.devices.first { $0.isLocalDevice }?.isMuted == true }

        // The target-resolving spelling: same real hardware mute, aimed at a named
        // device rather than at whatever is currently the default output.
        #expect(volume.setMutedToDeviceCalls.map(\.muted) == [true],
                "local mute must go through the real hardware mute path")
        let d = backend.devices.first { $0.isLocalDevice }
        #expect(d?.isMuted == true)
        #expect(d?.volume == 100, "local mute must NOT run the engine's volume-0 shim — the row stays at its unity seed, untouched")
        #expect(engine.volumeCalls.isEmpty, "local mute must never push a volume to the engine (no outputIDs entry for local-mac)")
    }

    /// The local row seeds MUTE from `currentMuted()` (scripted here), not a
    /// fabricated default — but its VOLUME seeds at UNITY (100) regardless of
    /// whatever the hardware currently reads. The row is the Mac's own fader
    /// under Main Out now, not a mirror of the system volume, so `currentVolume()`
    /// is deliberately never consulted for the seed any more (Main itself adopts
    /// the hardware level at launch via `systemOutputVolume`, not this row).
    @Test func localDeviceSeedsMuteFromHardwareButVolumeAtUnity() async {
        let volume = FakeSystemVolume(volume: 42, muted: true)
        let (backend, engine, _) = makeBackend(systemVolume: volume)
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)
        await pollUntil { backend.devices.contains { $0.isLocalDevice } }

        let local = backend.devices.first { $0.isLocalDevice }
        #expect(local?.volume == 100, "the local row must seed at UNITY, not the hardware's current level")
        #expect(local?.isMuted == true, "the local row must still seed its mute from currentMuted()")
    }

    /// Even when the hardware read is unreadable (`nil` — many aggregate/HDMI
    /// outputs), the local row's volume is unaffected: it never consulted
    /// `currentVolume()` in the first place, so there is nothing to fall back
    /// from. Mute still falls back to `false` rather than propagating `nil`.
    @Test func localDeviceMuteFallsBackWhenUnreadableVolumeStaysUnity() async {
        let volume = FakeSystemVolume(volume: nil, muted: nil)
        let (backend, engine, _) = makeBackend(systemVolume: volume)
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)
        await pollUntil { backend.devices.contains { $0.isLocalDevice } }

        let local = backend.devices.first { $0.isLocalDevice }
        #expect(local?.volume == 100, "an unreadable currentVolume() is moot — the row seeds at unity regardless")
        #expect(local?.isMuted == false, "an unreadable currentMuted() must fall back to false")
    }

    /// The local id's volume clamps 0–100 exactly like the AirPlay path
    /// (`Int.clampedToVolume`) — that part of the contract is unchanged. What
    /// changed is the destination: the clamped value only ever lands in the
    /// model, never on the hardware seam (that write belongs solely to Main Out).
    @Test func localDeviceVolumeClampingMatchesAirPlayPath() async {
        let volume = FakeSystemVolume()
        let (backend, engine, _) = makeBackend(systemVolume: volume)
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)
        await pollUntil { backend.devices.contains { $0.isLocalDevice } }

        backend.setVolume(150, for: NativeBackend.localDeviceID)
        await pollUntil { backend.devices.first { $0.isLocalDevice }?.volume == 100 }
        #expect(backend.devices.first { $0.isLocalDevice }?.volume == 100, "150 must clamp to 100")

        backend.setVolume(-5, for: NativeBackend.localDeviceID)
        await pollUntil { backend.devices.first { $0.isLocalDevice }?.volume == 0 }
        #expect(backend.devices.first { $0.isLocalDevice }?.volume == 0, "-5 must clamp to 0")

        #expect(volume.volumeCalls.isEmpty, "the local row's own fader must never write the system volume, clamped or not")
    }

    /// TWO-WAY SYNC: a change made outside the app (media keys, Sound menu, a
    /// default-device switch) flows back in as a `local-mac` `deviceUpdated` —
    /// but only MUTE syncs any more. The row's volume is the Mac's own fader
    /// under Main Out now, so `onExternalChange`'s handler never touches
    /// `Device.volume` at all, and the row stays pinned at its unity seed.
    @Test func localDeviceExternalChangeSyncsMuteButNotVolume() async {
        let volume = FakeSystemVolume(volume: 50, muted: true)
        let (backend, engine, _) = makeBackend(systemVolume: volume)
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)
        await pollUntil { backend.devices.first { $0.isLocalDevice }?.isMuted == true }

        let events = await collect(from: backend) { events in
            events.contains {
                if case .deviceUpdated(let d) = $0 { return d.isLocalDevice && d.isMuted == false }
                return false
            }
        } after: { volume.fireExternalChange(volume: 30, muted: false) }

        #expect(events.contains {
            if case .deviceUpdated(let d) = $0 { return d.isLocalDevice && d.isMuted == false && d.volume == 100 }
            return false
        }, "an external hardware change must sync mute back to the local row, but its volume stays at unity — it no longer tracks the system level")
    }

    /// A `nil` MUTE in `onExternalChange` (a control that's unreadable at that
    /// instant) must be SKIPPED, not applied — it must not reset the last-known
    /// mute. Volume is a stronger claim now: ANY volume report, `nil` or a real
    /// number, must never move the row at all, since the handler stopped
    /// touching `Device.volume` entirely.
    @Test func localDeviceExternalChangeNeverTouchesVolumeAndSkipsNilMute() async {
        let volume = FakeSystemVolume(volume: 55, muted: false)
        let (backend, engine, _) = makeBackend(systemVolume: volume)
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)
        await pollUntil { backend.devices.first { $0.isLocalDevice }?.isMuted == false }

        // A nil volume must not move the row (nothing to zero any more).
        volume.fireExternalChange(volume: nil, muted: true)
        await pollUntil { backend.devices.first { $0.isLocalDevice }?.isMuted == true }
        var d = backend.devices.first { $0.isLocalDevice }
        #expect(d?.isMuted == true)
        #expect(d?.volume == 100, "the local row's volume must never be touched by onExternalChange")

        // A REAL (non-nil) volume must ALSO be ignored — this is the new part of
        // the contract: it isn't just nil-safety any more, volume tracking is gone.
        volume.fireExternalChange(volume: 99, muted: nil)
        backend.stateQueue.sync {}   // the handler applies the change in one `stateQueue` block
        d = backend.devices.first { $0.isLocalDevice }
        #expect(d?.volume == 100, "a non-nil volume in onExternalChange must not move the row either — Main Out owns that level")
        #expect(d?.isMuted == true, "a nil mute in onExternalChange must not reset the last-known mute state")
    }

    /// NO-OP SUPPRESSION: `onExternalChange` firing with values equal to the
    /// row's current state must emit NOTHING — `applyLocal`'s `device != before`
    /// guard swallows it (nothing legitimately changed).
    @Test func localDeviceExternalChangeNoOpSuppressesEmit() async {
        let volume = FakeSystemVolume(volume: 42, muted: false)
        let (backend, engine, _) = makeBackend(systemVolume: volume)
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)
        await pollUntil {
            backend.devices.first { $0.isLocalDevice }?.isMuted == false
        }

        // Subscribe BEFORE firing so the (absence of an) emit is actually observed.
        let (recorder, task) = recordEvents(backend)
        defer { task.cancel() }

        volume.fireExternalChange(volume: 42, muted: false) // == current state exactly
        // The handler applies the change in one `stateQueue` block, so anything
        // it emitted has been recorded once the flush returns.
        await recorder.flush(backend)

        let events = recorder.events
        #expect(!(events.contains {
            if case .deviceUpdated(let d) = $0 { return d.isLocalDevice }
            return false
        }), "onExternalChange with unchanged volume/mute must emit nothing")
    }

    // MARK: Volume-key mirror — `BackendEvent.systemVolumeChanged`
    //
    // The volume keys move the system output = the local "Current Device", which the
    // capture tap MUTES while streaming — so they adjusted a device nobody could hear
    // (ahh, live session 2026-07-17). This backend republishes a genuine external
    // change as `.systemVolumeChanged` and `AppDelegate` hands it to
    // `GroupController.applyExternalSystemVolume(_:)`. The backend must NOT know
    // `GroupController` exists — it only states the fact.
    //
    // What these pin down is WHICH facts qualify: the filters are the whole safety
    // story, since anything emitted here ends up scaling real speakers.

    /// A genuine external volume change (media keys / Sound menu) republishes as
    /// `.systemVolumeChanged` alongside the local row's `deviceUpdated`.
    @Test func externalVolumeChangeEmitsSystemVolumeChanged() async {
        let volume = FakeSystemVolume(volume: 50, muted: false)
        let (backend, engine, _) = makeBackend(systemVolume: volume)
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)
        await pollUntil { backend.devices.contains { $0.isLocalDevice } }

        let events = await collect(from: backend) { events in
            events.contains { if case .systemVolumeChanged = $0 { return true } else { return false } }
        } after: { volume.fireExternalChange(volume: 30, muted: false) }

        #expect(systemVolumeEvents(in: events) == [30],
                       "an external volume change must republish for the Main Out mirror")
    }

    /// A readable-but-UNWRITABLE default output (some USB DACs) accepts the mirror
    /// write and changes nothing. Memoising the level we ASKED for would then make
    /// a later genuine external change *to* that level compare equal to the memo
    /// and be swallowed as our own echo — Main silently desyncs from the system.
    /// Only a confirmed write may update the memo.
    @Test func mirrorWriteThatDidNotLandDoesNotMemoiseTheRequestedLevel() async {
        let volume = FakeSystemVolume(volume: 50, muted: false, writable: false)
        let (backend, engine, _) = makeBackend(systemVolume: volume)
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)
        await pollUntil { backend.devices.contains { $0.isLocalDevice } }

        // Mirror Main to hardware. The write no-ops, so the system is still at 50
        // and nothing may be recorded as 70.
        backend.setMasterGain(mainOut: 70, group: 100, mirrorToSystemVolume: true)
        // The mirror writes through the device-targeting pair, not the bare
        // `setVolume` — polling `volumeCalls` waited on a call this path no
        // longer makes, and silently expired on every run.
        await pollUntil { volume.setVolumeToDeviceCalls.contains { $0.level == 70 } }

        let events = await collect(from: backend) { events in
            events.contains { if case .systemVolumeChanged = $0 { return true } else { return false } }
        } after: { volume.fireExternalChange(volume: 70, muted: false) }

        #expect(systemVolumeEvents(in: events) == [70],
                "an external move to the level the failed write asked for is still news")
    }

    // MARK: Volume ownership — `BackendEvent.systemVolumeOwnershipChanged`
    //
    // The gate for the volume-key interceptor. Wrong in either direction it fails
    // SILENTLY — either the keys stay dead on the aggregate, or the tap installs on
    // a normal output and double-steps every press on top of the existing
    // `.systemVolumeChanged` path. Both pinned below, at `start()`, because an
    // aggregate left as the default by a previous session announces itself ONLY
    // there: no default-output change ever fires for it.

    /// Our aggregate as the default output means macOS refuses the volume write, so
    /// the app must take the keys over — EVEN THOUGH the aggregate reports a
    /// perfectly readable volume here. That lie is the trap: a capability-based gate
    /// reads it as an ordinary settable device and the takeover never fires.
    @Test func aggregateAsDefaultOutputPublishesVolumeOwnershipAtStart() async {
        let volume = FakeSystemVolume(volume: 50, muted: false)
        let (backend, _, _) = makeBackend(
            systemVolume: volume,
            currentDefaultOutputUID: { AggregateOutputDevice.productUID })
        defer { backend.stop() }

        let events = await collect(from: backend) { events in
            events.contains { if case .systemVolumeOwnershipChanged = $0 { return true } else { return false } }
        } after: { backend.start() }

        #expect(events.compactMap {
            if case .systemVolumeOwnershipChanged(let owned) = $0 { return owned } else { return nil }
        } == [true], "the aggregate's readable volume must not be mistaken for a settable one")
    }

    /// A normal settable output leaves the keys with macOS, which already carries
    /// them into Main via `.systemVolumeChanged`.
    @Test func normalDefaultOutputPublishesNoVolumeOwnershipAtStart() async {
        let volume = FakeSystemVolume(volume: 50, muted: false)
        let (backend, _, _) = makeBackend(
            systemVolume: volume,
            currentDefaultOutputUID: { "BuiltInSpeakerDevice" })
        defer { backend.stop() }

        let events = await collect(from: backend) { events in
            events.contains { if case .systemVolumeOwnershipChanged = $0 { return true } else { return false } }
        } after: { backend.start() }

        #expect(events.compactMap {
            if case .systemVolumeOwnershipChanged(let owned) = $0 { return owned } else { return nil }
        } == [false], "a settable output must leave the keys to macOS")
    }

    /// The "Speakers unreachable. Playing on your Mac" fallback leaves the aggregate
    /// as the default output, so we still own the volume throughout it. A drop here
    /// would take both volume-key interception AND the Touch Bar strip away at the
    /// exact moment the user reaches for them, with macOS's own controls still dead.
    @Test func unreachableSpeakerFallbackKeepsVolumeOwnership() async {
        let scheduler = ManualWatchdogScheduler()
        let (backend, engine, discovery) = makeBackend(
            systemVolume: FakeSystemVolume(volume: 50, muted: false),
            watchdogScheduler: scheduler,
            currentDefaultOutputUID: { AggregateOutputDevice.productUID })
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:71", name: "Unreachable Speaker")
        await connectAP2(backend, engine, discovery, device)
        await pollUntil { capture.isCapturing }

        // The speaker drops out; intent is kept, so the countdown arms.
        engine.pushState(device.outputID, .failed)
        await pollUntil { scheduler.hasPending }

        let events = await collect(from: backend) {
            $0.contains { if case .localFallbackActive(true) = $0 { return true } else { return false } }
        } after: { scheduler.fireAll() }

        #expect(!events.contains {
            if case .systemVolumeOwnershipChanged(let owned) = $0 { return !owned } else { return false }
        }, "the aggregate is still the default output, so the fallback must not hand the volume back")
    }

    /// A DEFAULT-DEVICE SWITCH (speakers → AirPods) also reports a fresh volume/mute,
    /// but that's the new device's pre-existing state — not a user gesture. It must
    /// still sync the row's MUTE (and relabel its name), but never its volume — that
    /// stopped tracking the system entirely — and it must emit NOTHING for the
    /// mirror: mirroring a volume would slam every AirPlay speaker to whatever the
    /// headphones happened to be set to.
    @Test func defaultDeviceSwitchSyncsMuteButNotVolumeOrSystemVolumeChanged() async {
        let volume = FakeSystemVolume(volume: 50, muted: false)
        let (backend, engine, _) = makeBackend(systemVolume: volume)
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)
        await pollUntil { backend.devices.first { $0.isLocalDevice }?.isMuted == false }

        // The row still syncs its MUTE (that's the two-way sync's remaining job) —
        // wait on THAT, so the absence of the mirror event below is observed after
        // the work is done.
        let events = await collect(from: backend) { events in
            events.contains {
                if case .deviceUpdated(let d) = $0 { return d.isLocalDevice && d.isMuted == true }
                return false
            }
        } after: { volume.fireExternalChange(volume: 90, muted: true, defaultDeviceChanged: true) }

        #expect(events.contains {
            if case .deviceUpdated(let d) = $0 { return d.isLocalDevice && d.isMuted == true && d.volume == 100 }
            return false
        }, "a default-device switch must still sync the local row's mute, but its volume stays at unity even across a device switch")
        #expect(systemVolumeEvents(in: events) == [],
                       "a device switch is NOT a volume gesture — it must never drive the mirror")
    }

    /// `onExternalChange` also fires for a mute-only change. The volume didn't move,
    /// so there is nothing to mirror — emitting would write the same values back to
    /// every speaker for a keypress that wasn't about volume.
    @Test func muteOnlyExternalChangeDoesNotEmitSystemVolumeChanged() async {
        let volume = FakeSystemVolume(volume: 50, muted: false)
        let (backend, engine, _) = makeBackend(systemVolume: volume)
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)
        await pollUntil { backend.devices.contains { $0.isLocalDevice } }

        let events = await collect(from: backend) { events in
            events.contains {
                if case .deviceUpdated(let d) = $0 { return d.isLocalDevice && d.isMuted }
                return false
            }
        } after: { volume.fireExternalChange(volume: 50, muted: true) }   // volume UNCHANGED

        #expect(systemVolumeEvents(in: events) == [],
                       "a mute-only change must not republish an unmoved volume")
    }

    /// OUR OWN WRITES MUST NOT MIRROR. Dragging the local row's own fader goes
    /// through `setVolume(_:for:)` on the local id; that must never come back as
    /// an external change, or the slider would scale the AirPlay speakers too.
    /// Now doubly true: the local write doesn't even reach the hardware seam any
    /// more (that write belongs solely to Main Out's `mirrorToSystemVolume` arm),
    /// so there is structurally nothing for `onExternalChange` to echo back.
    @Test func ownLocalVolumeWriteNeverWritesSystemVolumeOrEmitsMirror() async {
        let volume = FakeSystemVolume(volume: 50, muted: false)
        let (backend, engine, _) = makeBackend(systemVolume: volume)
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)
        await pollUntil { backend.devices.contains { $0.isLocalDevice } }

        let events = await collect(from: backend) { events in
            events.contains {
                if case .deviceUpdated(let d) = $0 { return d.isLocalDevice && d.volume == 70 }
                return false
            }
        } after: { backend.setVolume(70, for: NativeBackend.localDeviceID) }

        #expect(volume.volumeCalls.isEmpty, "the local row's own fader must never write the system volume — that belongs solely to Main Out")
        #expect(systemVolumeEvents(in: events) == [],
                       "our own local write must not be republished as an external change")
    }

    /// END-TO-END NO-FEEDBACK PROOF, across the real seam rather than by inspection:
    /// backend event → `AppDelegate`'s one-line wiring → `GroupController`'s
    /// `applyExternalSystemVolume` → `OutputBackend.setMasterGain`. A volume key
    /// while streaming must RE-PUSH `Main × Group × the speaker's own stored
    /// level` to the engine and write NOTHING back to the system volume — if it
    /// did, the listener that started this would re-fire and the loop would spin.
    ///
    /// Renamed from `…DrivesAirPlayAndNeverWritesBackToSystemVolume`: under the
    /// old ratio design the speaker's `Device.volume` itself WAS the wire level, so
    /// asserting it moved to 25 proved the mirror worked. Now `Device.volume` is
    /// the user's own per-device setting and Main multiplies in at the write
    /// boundary WITHOUT ever storing the product — so the speaker's OWN stored
    /// level must stay put, and only the wire push (`engine.volumeCalls`) carries
    /// the new gain. The local row no longer tracks the system volume either way.
    @Test func volumeKeyMirrorRePushesEngineGainAndNeverWritesBackToSystemVolume() async throws {
        let systemVolume = FakeSystemVolume(volume: 50, muted: false)
        let (backend, engine, discovery) = makeBackend(systemVolume: systemVolume)
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let speaker = ap2Device()
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == speaker.id } else { return false } }
        } after: { discovery.fire(.appeared(speaker)) }
        await pollUntil { backend.devices.contains { $0.isLocalDevice } }

        let isolatedDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let controller = GroupController(
            backend: backend,
            store: GroupStore(directory: isolatedDir),
            // Isolate BOTH persistence sinks. `ensureDefaultSelection`/`setDeviceSelected`
            // call persistRouting() → routingStore.save(), and the default RoutingStore()
            // targets the real ~/Library/Application Support/Audiout — clobbering a
            // dev's actual routing.json every run. And this controller writes
            // settings.mainOutVolume, so the default AppSettings() (UserDefaults.standard)
            // would pollute the real defaults domain. Both go to a per-test temp/suite.
            routingStore: RoutingStore(directory: isolatedDir),
            settings: AppSettings(defaults: isolation.makeDefaults()),
            loadPersisted: false)
        controller.ensureDefaultSelection()                     // {local} — passthrough
        _ = controller.setDeviceSelected(speaker.id, true)      // auto-swap drops local ⇒ streaming
        #expect(!(controller.isPassthrough), "precondition: streaming to the AirPlay speaker")

        // Let the connect settle (add + connect-volume seed) before capturing the
        // speaker's OWN stored level — the baseline the gain math below multiplies.
        await pollUntil {
            engine.addedIDs.contains(speaker.outputID) &&
            backend.devices.first { $0.id == speaker.id }?.isSelected == true
        }
        let speakerStoredVolumeBefore = backend.devices.first { $0.id == speaker.id }?.volume ?? 0

        // Exactly what AppDelegate.apply(_:) does with this event, and nothing more.
        let stream = backend.makeEventStream()
        let applied = LockedBool(false)
        await confirmation("system volume mirrored") { mirrored in
            let task = Task {
                for await event in stream {
                    if case .systemVolumeChanged(let v) = event {
                        controller.applyExternalSystemVolume(v)
                        mirrored()
                        applied.set(true)
                        break
                    }
                }
            }
            defer { task.cancel() }

            systemVolume.fireExternalChange(volume: 25, muted: false)   // ← the volume key
            await SuiteWait.until("the volume key to reach the controller") { applied.get() }
        }

        // Main is now 25, Group is the identity (100) under a Selected-Devices
        // target — so the wire carries `storedBefore × 25%`, a single Double
        // product, never stored back onto the speaker.
        let expectedWire = Double(speakerStoredVolumeBefore) / 100.0 * 0.25
        await pollUntil {
            engine.volumeCalls.contains { $0.0 == speaker.outputID && abs($0.1 - expectedWire) < 0.001 }
        }

        #expect(engine.volumeCalls.contains { $0.0 == speaker.outputID && abs($0.1 - expectedWire) < 0.001 },
                       "the volume key must re-push Main's new gain × the speaker's own stored level to the engine")
        #expect(systemVolume.volumeCalls.isEmpty,
                      "THE NO-FEEDBACK PROOF: the mirror wrote nothing back to the system volume, so the listener cannot re-fire")
        #expect(backend.devices.first { $0.id == speaker.id }?.volume == speakerStoredVolumeBefore,
                       "the speaker's OWN stored level must be untouched by a Main Out change — only the wire push carries the product")
        #expect(backend.devices.first { $0.isLocalDevice }?.volume == 100,
                       "the local row no longer tracks the system volume at all — it stays at its unity seed regardless of Main's level")
    }

    // MARK: `Main × Group × Device` — formed once at the write boundary, never stored

    /// The product that reaches the engine is built as ONE Double, in
    /// `engineVolume(forID:uiVolume:)` — `uiVolume/100 × main/100 × group/100` —
    /// with no intermediate integer stage to round. Main 40 × the device's own
    /// stored 50 must land on the wire at ~0.20.
    @Test func gainAndDeviceVolumeFormOneDoubleProductAtTheWriteBoundary() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device()   // discovers with a stored default volume of 50
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }
        #expect(backend.devices.first { $0.id == device.id }?.volume == 50, "precondition: the discovered default")

        backend.setMasterGain(mainOut: 40, group: 100, mirrorToSystemVolume: false)

        await pollUntil { engine.volumeCalls.contains { $0.0 == device.outputID && abs($0.1 - 0.20) < 0.0001 } }
        #expect(engine.volumeCalls.contains { $0.0 == device.outputID && abs($0.1 - 0.20) < 0.0001 },
                       "Main 40 × device 50 must reach the engine as ONE Double product (0.40 × 0.50 = 0.20), with no intermediate rounding")
    }

    /// A refused volume write must not leave the fader parked on a level the
    /// speaker never took. There is no poll loop down here by design — the
    /// engine's completion IS the only ground truth — so that completion has to
    /// be the fader's bound: the optimistic echo snaps back to the last level
    /// the engine actually acknowledged.
    @Test func refusedVolumePushRevertsTheFaderToTheLastConfirmedLevel() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device(id: "AA:BB:CC:DD:EE:6A", name: "Refuser")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        backend.setOutputSet([device.id])
        await pollUntil {
            backend.devices.first { $0.id == device.id }?.connectionState == .connected
        }

        // A push the engine accepts: this level is now the confirmed one.
        backend.setVolume(60, for: device.id)
        #expect(await waitForVolumePush(engine, device.outputID, 0.60), "precondition: the accepted push reached the engine")
        await pollUntil { backend.devices.first { $0.id == device.id }?.volume == 60 }
        // The engine records the call before it can throw, so arming the failure
        // the instant the call is seen could still catch THIS push. Let the
        // completion's confirm hop land first — it is the thing under test. The
        // hop records the confirmed level and clears the in-flight mark together.
        await pollUntil { backend.stateQueue.sync { !backend.volumeInFlight.contains(device.outputID) } }

        // Now the receiver starts refusing. The next push echoes optimistically
        // to 25, then must snap back to the confirmed 60.
        engine.volumeFailures = [device.outputID.rawValue]
        let events = await collect(from: backend) { events in
            events.contains { if case .deviceUpdated(let d) = $0 { return d.id == device.id && d.volume == 60 } else { return false } }
        } after: { backend.setVolume(25, for: device.id) }

        #expect(backend.devices.first { $0.id == device.id }?.volume == 60,
                "a refused push must leave the fader on the level the engine last confirmed, not the one it rejected")

        let volumeEdits = events.compactMap { event -> Int? in
            if case .deviceUpdated(let d) = event, d.id == device.id { return d.volume } else { return nil }
        }
        #expect(volumeEdits.firstIndex(of: 25) != nil, "the optimistic echo still shows the user's edit immediately")
        if let echoed = volumeEdits.firstIndex(of: 25), let reverted = volumeEdits.lastIndex(of: 60) {
            #expect(echoed < reverted, "the snap-back follows the echo, it doesn't replace it")
        }
    }

    /// The GROUP stage actually multiplies into the wire — not just Main × Device.
    /// Every other `setMasterGain` in these tests passes `group: 100`, so a
    /// regression dropping the group term from `masterGainFraction` would ship
    /// green. 0.10 is unreachable unless all three stages multiply.
    @Test func groupGainMultipliesIntoTheWireProductAllThreeStages() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device()   // stored volume settles at 50
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        // Main 50 × Group 40 × Device 50 = 0.5 × 0.4 × 0.5 = 0.10.
        backend.setMasterGain(mainOut: 50, group: 40, mirrorToSystemVolume: false)
        await pollUntil { engine.volumeCalls.contains { $0.0 == device.outputID && abs($0.1 - 0.10) < 0.0001 } }
        #expect(engine.volumeCalls.contains { $0.0 == device.outputID && abs($0.1 - 0.10) < 0.0001 },
                       "all three stages multiply: Main 50 × Group 40 × Device 50 → 0.10 (0.25 would mean the group term was dropped)")
    }

    // MARK: Zero means silent — on AirPlay 1 too

    /// Pulling MAIN to 0 must silence an AirPlay-1 receiver, not merely duck it.
    /// The AP1 perceptual curve floors at `airPlay1MinVolumeDB` (−12 dB) so that
    /// the whole slider stays usable on wide-mixer RAOP hardware — but that floor
    /// applied at zero too, leaving an AirPort Express plainly audible with the
    /// master all the way down. Effective zero now takes the same true-mute
    /// sentinel the mute path sends (−1.0 ⇒ −144 dB).
    @Test func mainAtZeroTrulySilencesAnAirPlay1Receiver() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap1Device()
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        backend.setMasterGain(mainOut: 0, group: 100, mirrorToSystemVolume: false)

        await pollUntil { engine.volumeCalls.contains { $0.0 == device.outputID && $0.1 < 0 } }
        #expect(engine.volumeCalls.contains { $0.0 == device.outputID && $0.1 == -1.0 },
                       "Main at 0 must send AP1's true-mute sentinel, not the curve's −12 dB floor")
        #expect(!engine.volumeCalls.contains { $0.0 == device.outputID && abs($0.1 - 0.6) < 0.0001 },
                       "0.6 is what the curve returns at zero — exactly the audible floor this fixes")
    }

    /// The same guarantee reached from the OTHER stage: the device's own fader at 0
    /// with Main wide open. Zero is zero whichever stage produced it, because the
    /// check is on the formed product rather than on any single input.
    @Test func deviceFaderAtZeroTrulySilencesAnAirPlay1Receiver() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap1Device()
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        backend.setVolume(0, for: device.id)

        await pollUntil { engine.volumeCalls.contains { $0.0 == device.outputID && $0.1 < 0 } }
        #expect(engine.volumeCalls.contains { $0.0 == device.outputID && $0.1 == -1.0 },
                       "a device's own fader at 0 silences AP1 too — the check is on the product, not on Main")
    }

    /// An AP2 receiver keeps taking plain 0.0 at effective zero: the sentinel is an
    /// AirPlay-1 protocol affordance, and sending a negative value to AP2 would be
    /// meaningless. Guards against "fixing" zero by making it protocol-blind.
    @Test func effectiveZeroStaysPlainZeroOnAirPlay2() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device()
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        backend.setMasterGain(mainOut: 0, group: 100, mirrorToSystemVolume: false)

        await pollUntil { engine.volumeCalls.contains { $0.0 == device.outputID && $0.1 == 0.0 } }
        #expect(!engine.volumeCalls.contains { $0.0 == device.outputID && $0.1 < 0 },
                       "the true-mute sentinel is AP1-only; AP2 takes plain 0.0")
    }

    /// A Main/Group gain change RE-PUSHES every currently-added output's wire
    /// level — and, the other half of the same invariant, leaves every one of
    /// their OWN stored `Device.volume`s exactly where the user left them. This is
    /// the whole point of the decoupling: a gain change re-pushes, it never
    /// re-stores.
    @Test func setMasterGainRePushesEveryAddedOutputAndLeavesStoredDeviceVolumesUnchanged() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let deviceA = ap2Device()
        let deviceB = ap2Device(id: "AA:BB:CC:DD:EE:02", name: "Sonos Two")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == deviceB.id } else { return false } }
        } after: {
            discovery.fire(.appeared(deviceA))
            discovery.fire(.appeared(deviceB))
        }

        backend.setOutputSet([deviceA.id, deviceB.id])
        await pollUntil { engine.addedIDs.contains(deviceA.outputID) && engine.addedIDs.contains(deviceB.outputID) }

        // Give each device its OWN distinct setting, post-connect (so the
        // connect-volume seed can't clobber it).
        backend.setVolume(80, for: deviceA.id)
        backend.setVolume(30, for: deviceB.id)
        await pollUntil {
            backend.devices.first { $0.id == deviceA.id }?.volume == 80 &&
            backend.devices.first { $0.id == deviceB.id }?.volume == 30
        }

        backend.setMasterGain(mainOut: 50, group: 100, mirrorToSystemVolume: false)

        await pollUntil {
            engine.volumeCalls.contains { $0.0 == deviceA.outputID && abs($0.1 - 0.40) < 0.001 } &&
            engine.volumeCalls.contains { $0.0 == deviceB.outputID && abs($0.1 - 0.15) < 0.001 }
        }

        #expect(engine.volumeCalls.contains { $0.0 == deviceA.outputID && abs($0.1 - 0.40) < 0.001 },
                       "a gain change must re-push EVERY added output — device A at 80 × 50% gain = 0.40")
        #expect(engine.volumeCalls.contains { $0.0 == deviceB.outputID && abs($0.1 - 0.15) < 0.001 },
                       "a gain change must re-push EVERY added output — device B at 30 × 50% gain = 0.15")
        #expect(backend.devices.first { $0.id == deviceA.id }?.volume == 80,
                       "the gain change must RE-PUSH, never RE-STORE — device A's own setting is untouched")
        #expect(backend.devices.first { $0.id == deviceB.id }?.volume == 30,
                       "the gain change must RE-PUSH, never RE-STORE — device B's own setting is untouched")
    }

    /// A muted device is SKIPPED by the gain re-push entirely (`setMasterGain`'s
    /// loop filters `!self.muted.contains(id)`) — a mute must not be blown away by
    /// the next Main/Group move re-pushing an audible level underneath it.
    @Test func setMasterGainSkipsAMutedDevicesRePush() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device()
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        backend.setMuted(true, for: device.id)
        await pollUntil { backend.devices.first { $0.id == device.id }?.isMuted == true }
        // Wait for the MUTE's own push before snapshotting. Snapshotting on the
        // model edge can catch it still in flight, and it then lands inside the
        // window below — inflating the count and reading as a (wrong) re-push.
        await pollUntil { engine.volumeCalls.contains { $0.0 == device.outputID && $0.1 == 0.0 } }
        let callsBeforeGainChange = engine.volumeCalls.filter { $0.0 == device.outputID }.count

        backend.setMasterGain(mainOut: 50, group: 100, mirrorToSystemVolume: false)
        // setMasterGain is a plain stateQueue.async dispatch, and a push it
        // issues marks the output in flight inside that block until the engine
        // call returns — so once nothing is in flight, a (wrong) push has landed.
        await awaitConvergesSettled(backend)

        #expect(engine.volumeCalls.filter { $0.0 == device.outputID }.count == callsBeforeGainChange,
                       "a muted device must be SKIPPED by the gain re-push — no new volume call for it")
    }

    /// THE ANTI-RATCHET. `setSpeakerVolume` compares a receiver's reported WIRE
    /// level against `effectiveVolume(of:)` (stored × gain), never the stored
    /// level directly. Prove both halves:
    /// - a receiver echoing back exactly what WE just wrote (our own attenuated
    ///   value) must be a no-op: no store, no re-push. Comparing against the
    ///   stored value instead (the bug) would misread the echo as a knob turn,
    ///   overwrite the user's real setting with the attenuated wire value, and
    ///   re-push THAT through the gain again — a ratchet toward silence.
    /// - a genuinely different report from the speaker must still store the
    ///   correctly INVERSE-gain-mapped level.
    @Test func speakerEchoOfOwnAttenuatedWriteIsNoOpButGenuineKnobTurnInvertsTheGain() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device()   // stored volume defaults to 50
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        // Main at 50% — the wire now carries HALF of whatever the device's own
        // stored setting is: stored 50 → effective (wire) 25%.
        backend.setMasterGain(mainOut: 50, group: 100, mirrorToSystemVolume: false)
        await pollUntil { engine.volumeCalls.contains { $0.0 == device.outputID && abs($0.1 - 0.25) < 0.001 } }

        // THE ECHO: the receiver reflects back exactly what we just put on the
        // wire (0.25 = 25%).
        let token = UInt32(truncatingIfNeeded: device.outputID.rawValue)
        await awaitFed(backend, device)
        // The gain push must have finished, so a wrong re-push shows up as a
        // fresh `volumeInFlight` mark.
        await pollUntil { backend.stateQueue.sync { !backend.volumeInFlight.contains(device.outputID) } }
        let callsBeforeEcho = engine.volumeCalls.count
        backend.applyDacpVolume(remoteHost: device.descriptor.address, activeRemote: token, level: 0.25)
        // `applyDacpVolume` decides in one `stateQueue` block and a push it
        // starts marks `volumeInFlight` there; the mark clears only after the
        // engine call is recorded, so reading the mark before the call count
        // catches a wrong push at either stage.
        let rePushInFlight = backend.stateQueue.sync { backend.volumeInFlight.contains(device.outputID) }

        #expect(backend.devices.first { $0.id == device.id }?.volume == 50,
                       "an echo of our own attenuated write must NOT overwrite the user's stored setting")
        #expect(!rePushInFlight, "an echo of our own attenuated write must NOT trigger a re-push")
        #expect(engine.volumeCalls.count == callsBeforeEcho,
                       "an echo of our own attenuated write must NOT trigger a re-push")

        // A GENUINE knob turn: the speaker reports a DIFFERENT level (0.40, not
        // our 0.25). It must be inverse-gain-mapped back into the stored domain
        // (0.40 wire / 50% gain = 0.80 → stored 80) and pushed back out at that
        // same wire level — AirPlay volume is sender-owned, so the receiver's
        // audible level only moves once we write it back (SET_PARAMETER).
        backend.applyDacpVolume(remoteHost: device.descriptor.address, activeRemote: token, level: 0.40)
        await pollUntil { backend.devices.first { $0.id == device.id }?.volume == 80 }
        // The store and the re-push land on different queues — wait for the
        // push too, or the assert below races it under load.
        await pollUntil { engine.volumeCalls.contains { $0.0 == device.outputID && abs($0.1 - 0.40) < 0.001 } }

        #expect(backend.devices.first { $0.id == device.id }?.volume == 80,
                       "a genuine speaker knob turn must store the correctly INVERSE-mapped level (0.40 wire / 50% gain = 80 stored)")
        #expect(engine.volumeCalls.contains { $0.0 == device.outputID && abs($0.1 - 0.40) < 0.001 },
                       "the genuine turn must be pushed back out at the same wire level")
    }

    /// THE EMIT-BASIS REGRESSION. Under the old basis (compare a fresh system
    /// read against the local row's `Device.volume`), the local row's volume now
    /// sitting fixed at unity (100) would make the check compare against a
    /// constant — so a genuine system-volume change that happened to land on
    /// exactly 100 would look unchanged and be silently swallowed, and Main would
    /// miss it. The fix compares against `lastSeenSystemVolume` (the last SYSTEM
    /// level actually seen) instead, so this must still fire.
    @Test func systemVolumeChangedFiresEvenWhenNewLevelCoincidesWithMacsOwnFaderLevel() async {
        let volume = FakeSystemVolume(volume: 60, muted: false)
        let (backend, engine, _) = makeBackend(systemVolume: volume)
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)
        await pollUntil { backend.devices.contains { $0.isLocalDevice } }
        #expect(backend.devices.first { $0.isLocalDevice }?.volume == 100,
                       "precondition: the Mac's own fader sits at unity — coincidentally the same value the system is about to report")

        let events = await collect(from: backend) { events in
            events.contains { if case .systemVolumeChanged = $0 { return true } else { return false } }
        } after: { volume.fireExternalChange(volume: 100, muted: false) }   // coincides with the local row's 100

        #expect(systemVolumeEvents(in: events) == [100],
                       "a genuine system volume change must fire even when it happens to coincide with the Mac's own (unrelated) fader level")
    }

    /// INVARIANT: the local id is NEVER fed to the engine and never added as an
    /// output, across volume writes, mute writes, AND an explicit attempt to
    /// select it — no `updateDiscovery`/`addOutput`/engine `setVolume`, ever.
    @Test func localDeviceNeverReachesEngineAcrossVolumeMuteAndSelection() async {
        let volume = FakeSystemVolume()
        let (backend, engine, _) = makeBackend(systemVolume: volume)
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)
        await pollUntil { backend.devices.contains { $0.isLocalDevice } }

        backend.setVolume(80, for: NativeBackend.localDeviceID)
        backend.setMuted(true, for: NativeBackend.localDeviceID)
        backend.setOutputSet([NativeBackend.localDeviceID])
        await pollUntil { backend.devices.first { $0.isLocalDevice }?.volume == 80 }
        await awaitConvergesSettled(backend)

        #expect(engine.fedIDs.isEmpty, "local-mac must never be fed to engine.updateDiscovery")
        #expect(engine.addedIDs.isEmpty, "local-mac must never be addOutput-ed")
        #expect(engine.volumeCalls.isEmpty, "local-mac must never push a volume to the engine")
    }

    /// An out-of-band engine state transition (`.streaming` → `.failed` after the
    /// op resolved) emits a `deviceUpdated` marking the device unavailable.
    @Test func engineStateTransitionEmitsDeviceUpdated() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device()
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        // Out-of-band failure arrives on the state stream (receiver dropped RTSP).
        let events = await collect(from: backend) { events in
            events.contains { if case .deviceUpdated(let d) = $0 { return d.id == device.id && !d.isAvailable } else { return false } }
        } after: { engine.pushState(device.outputID, .failed) }

        #expect(events.contains {
            if case .deviceUpdated(let d) = $0 { return d.id == device.id && !d.isAvailable && !d.isSelected }
            else { return false }
        }, "an out-of-band .failed transition should mark the device unavailable + deselected")
    }

    /// `setOutputSet` best-effort convergence (D4): with two AP2 devices where one
    /// add fails, the succeeding one stays selected, the failing one is marked
    /// unavailable + not selected, and NOTHING is rolled back.
    @Test func bestEffortConvergencePartialFailure() async {
        let (backend, engine, discovery) = makeBackend()
        let ok = ap2Device(id: "AA:BB:CC:DD:EE:01", name: "Good")
        let bad = ap2Device(id: "AA:BB:CC:DD:EE:02", name: "Bad")
        engine.addFailures = [bad.outputID.rawValue]

        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        _ = await collect(from: backend) { events in
            events.filter { if case .deviceAdded = $0 { return true } else { return false } }.count >= 2
        } after: {
            discovery.fire(.appeared(ok))
            discovery.fire(.appeared(bad))
        }

        backend.setOutputSet([ok.id, bad.id])

        // Both adds were ATTEMPTED (no rollback of the good one).
        await pollUntil { engine.addedIDs.contains(ok.outputID) && engine.addedIDs.contains(bad.outputID) }
        #expect(engine.addedIDs.contains(ok.outputID))
        #expect(engine.addedIDs.contains(bad.outputID))
        #expect(!(engine.removedIDs.contains(ok.outputID)), "the succeeding add must NOT be rolled back (D4)")

        // Final model: good = selected/available; bad = unavailable/not selected.
        await pollUntil {
            let devs = backend.devices
            let g = devs.first { $0.id == ok.id }
            let b = devs.first { $0.id == bad.id }
            return g?.isSelected == true && b?.isSelected == false && b?.isAvailable == false
        }
        let devs = backend.devices
        #expect(devs.first { $0.id == ok.id }?.isSelected == true)
        #expect(devs.first { $0.id == bad.id }?.isSelected == false)
        #expect(devs.first { $0.id == bad.id }?.isAvailable == false)
    }

    /// applyStartBuffer's core invariant (PLAN-LATENCY-SETTING.md §2): ALL
    /// streaming outputs are removed BEFORE the engine buffer set, which
    /// precedes every re-add — otherwise a surviving session keeps the shared
    /// master session (and its old buffer) alive and the re-adds silently join
    /// it. Also: volumes re-pushed after re-add, model re-selected, and the
    /// stored `startBufferMs` reflects the new value.
    @Test func applyStartBufferRemovesAllThenSetsThenReadds() async {
        let (backend, engine, discovery) = makeBackend()
        let d1 = ap2Device(id: "AA:BB:CC:DD:EE:01", name: "Kitchen")
        let d2 = ap2Device(id: "AA:BB:CC:DD:EE:02", name: "Lounge")

        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)
        _ = await collect(from: backend) { events in
            events.filter { if case .deviceAdded = $0 { return true } else { return false } }.count >= 2
        } after: {
            discovery.fire(.appeared(d1))
            discovery.fire(.appeared(d2))
        }

        backend.setOutputSet([d1.id, d2.id])
        await pollUntil {
            let devs = backend.devices
            return devs.first { $0.id == d1.id }?.isSelected == true
                && devs.first { $0.id == d2.id }?.isSelected == true
        }

        // Baseline AFTER the initial converge — its add/volume ops are not part
        // of the apply sequence under test.
        let baseline = engine.ops.count
        await backend.applyStartBuffer(ms: 1500)

        #expect(backend.startBufferMs == 1500)
        #expect(engine.bufferSetCalls == [1500])

        let ops = Array(engine.ops.dropFirst(baseline))
        guard let setIndex = ops.firstIndex(of: "setBuffer:1500") else {
            Issue.record("engine never saw the buffer set; ops: \(ops)")
            return
        }
        let before = ops[..<setIndex]
        let after = ops[setIndex...]
        #expect(before.contains("remove:\(d1.outputID.rawValue)")
                   && before.contains("remove:\(d2.outputID.rawValue)"),
                      "ALL removals must precede the buffer set; ops: \(ops)")
        #expect(!(before.contains { $0.hasPrefix("add:") }),
                       "no re-add may precede the buffer set; ops: \(ops)")
        #expect(after.contains("add:\(d1.outputID.rawValue)")
                   && after.contains("add:\(d2.outputID.rawValue)"),
                      "both devices must be re-added after the buffer set; ops: \(ops)")
        #expect(after.contains("volume:\(d1.outputID.rawValue)")
                   && after.contains("volume:\(d2.outputID.rawValue)"),
                      "volumes must be re-pushed after re-add; ops: \(ops)")

        // Model converged back: both selected again.
        let devs = backend.devices
        #expect(devs.first { $0.id == d1.id }?.isSelected == true)
        #expect(devs.first { $0.id == d2.id }?.isSelected == true)
    }

    /// With nothing streaming, applyStartBuffer reduces to the engine set —
    /// no removals, no re-adds (the silent/instant idle path the CTA relies on).
    @Test func applyStartBufferWhileIdleOnlySetsBuffer() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device()
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        await backend.applyStartBuffer(ms: 2250)

        #expect(backend.startBufferMs == 2250)
        #expect(engine.bufferSetCalls == [2250])
        #expect(engine.removedIDs.isEmpty, "idle apply must not tear anything down")
        #expect(engine.addedIDs.isEmpty, "idle apply must not add anything")
    }

    /// A device that fails its re-add follows D4 best-effort: it ends
    /// unavailable + deselected, the other device comes back streaming.
    @Test func applyStartBufferReaddFailureIsBestEffort() async {
        let (backend, engine, discovery) = makeBackend()
        let ok = ap2Device(id: "AA:BB:CC:DD:EE:01", name: "Good")
        let bad = ap2Device(id: "AA:BB:CC:DD:EE:02", name: "Bad")

        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)
        _ = await collect(from: backend) { events in
            events.filter { if case .deviceAdded = $0 { return true } else { return false } }.count >= 2
        } after: {
            discovery.fire(.appeared(ok))
            discovery.fire(.appeared(bad))
        }

        backend.setOutputSet([ok.id, bad.id])
        await pollUntil {
            let devs = backend.devices
            return devs.first { $0.id == ok.id }?.isSelected == true
                && devs.first { $0.id == bad.id }?.isSelected == true
        }

        // Fail only the RE-add (the initial converge above succeeded).
        engine.addFailures = [bad.outputID.rawValue]
        await backend.applyStartBuffer(ms: 1500)

        let devs = backend.devices
        #expect(devs.first { $0.id == ok.id }?.isSelected == true,
                       "the succeeding re-add must not be affected (D4)")
        #expect(devs.first { $0.id == bad.id }?.isSelected == false)
        #expect(devs.first { $0.id == bad.id }?.isAvailable == false)
    }

    /// Connecting a device with NO prior slider touch must push a real starting
    /// volume to the engine, sourced from the CONFIGURED connect-volume default —
    /// NOT the Mac's current system level (G1-N1: Mac speakers often run loud, so
    /// inheriting the system level could BLAST a real AirPlay speaker on connect).
    /// Without the seed at all, the engine's zero-initialized volume field leaves
    /// the session at ≈ −30 dB (silent) until the first slider drag — the −30 dB
    /// trap. The system level here is set deliberately LOUD (90) to prove the seed
    /// ignores it.
    @Test func connectSeedsEngineVolumeFromConfiguredDefault() async {
        let systemVolume = FakeSystemVolume(volume: 90)   // loud — must NOT be inherited
        let (backend, engine, discovery) = makeBackend(systemVolume: systemVolume, connectVolume: { 35 })
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device()
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        backend.setOutputSet([device.id])
        await pollUntil { backend.devices.first { $0.id == device.id }?.isSelected == true }

        await pollUntil { engine.volumeCalls.contains { $0.0 == device.outputID } }
        #expect(engine.volumeCalls.contains { $0.0 == device.outputID && abs($0.1 - 0.35) < 0.001 },
                      "connect must seed the engine volume from the configured connect default (35% → 0.35), not the loud system level")
        #expect(!(engine.volumeCalls.contains { $0.0 == device.outputID && abs($0.1 - 0.90) < 0.001 }),
                       "the loud system level (90%) must NEVER reach the wire on connect")
        #expect(backend.devices.first { $0.id == device.id }?.volume == 35,
                       "the model row must reflect the seeded connect default")
    }

    /// The seed must NEVER be 0/silent — the −30 dB trap — even when the configured
    /// connect volume is 0 (a bad/out-of-range provider value) AND the system
    /// volume is unreadable. The seed clamps to `AppSettings.minConnectVolume`, so
    /// what reaches the wire is always audible (> 0).
    @Test func connectSeedIsNeverSilentEvenWhenConfiguredZero() async {
        let systemVolume = FakeSystemVolume(volume: nil)
        let (backend, engine, discovery) = makeBackend(systemVolume: systemVolume, connectVolume: { 0 })
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device()
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        backend.setOutputSet([device.id])
        await pollUntil { backend.devices.first { $0.id == device.id }?.isSelected == true }

        await pollUntil { engine.volumeCalls.contains { $0.0 == device.outputID } }
        #expect(engine.volumeCalls.contains { $0.0 == device.outputID && $0.1 > 0.0 },
                      "the connect seed must be audible (> 0) — never the 0/silent −30 dB trap")
        #expect(!(engine.volumeCalls.contains { $0.0 == device.outputID && $0.1 == 0.0 }),
                       "a 0 configured value must be clamped up to the audible floor, never pushed as silence")
        #expect(backend.devices.first { $0.id == device.id }?.volume == AppSettings.minConnectVolume,
                       "the model must reflect the clamped audible floor, not 0")
    }

    /// The carve-out: a buffer-size change tears every streaming device down and
    /// re-adds it through the SAME add-success branch a reconnect uses — but it is
    /// NOT a reconnect. The user's in-session level (80%) must survive; the connect
    /// default (30%) must NOT leak onto the re-added session.
    @Test func applyStartBufferPreservesInSessionVolumeNotConnectDefault() async {
        let (backend, engine, discovery) = makeBackend(connectVolume: { 30 })
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device()
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        backend.setOutputSet([device.id])
        await pollUntil { backend.devices.first { $0.id == device.id }?.isSelected == true }

        // User dials in an in-session level distinct from the connect default.
        backend.setVolume(80, for: device.id)
        await pollUntil { backend.devices.first { $0.id == device.id }?.volume == 80 }

        await backend.applyStartBuffer(ms: 1500)

        // If the re-add had reseeded from the connect default, the model would read 30.
        #expect(backend.devices.first { $0.id == device.id }?.volume == 80,
                       "a buffer change must preserve the in-session level, not reset to the connect default")
        #expect(engine.volumeCalls.last.map { $0.0 == device.outputID && abs($0.1 - 0.80) < 0.001 } ?? false,
                      "the re-push after the buffer set must restore the in-session level (0.80)")
    }

    /// Auto-recovery is NOT excluded from the connect-time reseed (product
    /// decision) — only `applyStartBuffer`'s internal re-add carve-out is. This
    /// exercises `applyEngineState`'s `.connected`/`.streaming` add-success
    /// branch directly (via `engine.pushState`), never going through
    /// `convergeDevice`'s add path, to prove the OTHER seed call site also fires.
    ///
    /// F-REBIND (2026-07-26) reversed what value that site seeds on an add the
    /// user did NOT ask for. An out-of-band auto-recovery reconnect is exactly
    /// that — the engine drove it itself, `userConnectSeed` is unarmed — so the
    /// seed now PRESERVES the level the device was already streaming at (75)
    /// rather than slamming it to the connect default (35). Same code path a
    /// Bluetooth-connect session rebind lands on, and preserve is right for both:
    /// re-asserting the user's last level on a glitch they never initiated beats a
    /// surprise jump to a fixed default. The site still FIRES (the point this test
    /// guards) — `connectVolumeSeed` unconditionally pushes to the engine, so the
    /// −30 dB trap stays closed; only WHICH level it pushes changed.
    @Test func autoRecoveryReconnectPreservesInSessionVolume() async {
        let (backend, engine, discovery) = makeBackend(connectVolume: { 35 })
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device()
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        backend.setOutputSet([device.id])
        await pollUntil { backend.devices.first { $0.id == device.id }?.isSelected == true }
        await pollUntil { engine.volumeCalls.contains { $0.0 == device.outputID } }

        // User dials in an in-session level distinct from the connect default.
        backend.setVolume(75, for: device.id)
        await pollUntil { backend.devices.first { $0.id == device.id }?.volume == 75 }

        // Receiver drops out of band (NOT a user toggle) — e.g. the RTSP
        // session died. desiredOn[id] stays true (the user never deselected).
        engine.pushState(device.outputID, .failed)
        await pollUntil { backend.devices.first { $0.id == device.id }?.isAvailable == false }

        // It auto-recovers: the engine reports a good transition on its own —
        // this never travels through convergeDevice's add-success branch.
        engine.pushState(device.outputID, .connected)
        await pollUntil { backend.devices.first { $0.id == device.id }?.isAvailable == true }

        #expect(backend.devices.first { $0.id == device.id }?.volume == 75,
                       "an auto-recovery reconnect (userConnectSeed unarmed) must PRESERVE the pre-drop in-session level (75), not reseed to the connect default")
        #expect(engine.volumeCalls.last.map { $0.0 == device.outputID && abs($0.1 - 0.75) < 0.001 } ?? false,
                      "the auto-recovery reconnect must still push a level to the engine (the seed fires) — the preserved 75, not skipped")
    }

    /// An engine `.passwordRequired` on the STATE STREAM with no password fed
    /// surfaces as `.awaitingPassword`, never flattened to `.failed(.unknown)`
    /// (live 2026-08-06: an auth-blocked Mac receiver — act=2 "Current User"
    /// access control — was debugged blind because the panel said "failed for
    /// an unknown reason" while the engine knew it wanted a password).
    @Test func passwordRequiredOnStateStreamSurfacesAuthRequiredCause() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device()
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        backend.setOutputSet([device.id])
        await pollUntil { backend.devices.first { $0.id == device.id }?.isSelected == true }

        engine.pushState(device.outputID, .passwordRequired)
        await pollUntil { self.connectionState(backend, device.id) == .awaitingPassword }
        #expect(connectionState(backend, device.id) == .awaitingPassword,
                "a password demand with no password fed waits for one, not .failed(.unknown)")
    }

    /// The same mapping on the CONNECT path: an `addOutput` that throws the
    /// engine's `.passwordRequired` with no password fed parks the device in
    /// `.awaitingPassword` — `convergeDevice`'s catch mirrors `applyEngineState`'s arm.
    @Test func passwordRequiredAddThrowSurfacesAuthRequiredCause() async {
        let (backend, engine, discovery) = makeBackend()
        let device = ap2Device()
        engine.addFailures = [device.outputID.rawValue]
        engine.addFailureError = .passwordRequired

        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        backend.setOutputSet([device.id])
        await pollUntil { self.connectionState(backend, device.id) == .awaitingPassword }
        #expect(connectionState(backend, device.id) == .awaitingPassword,
                "the add-throw catch maps the engine's passwordRequired, not .failed(.unknown)")
    }

    // MARK: AirPlay passwords

    /// Submits `password` for `id` and returns once the backend has stored it,
    /// where `GroupController` would retry.
    private func submitAndWait(_ backend: NativeBackend, _ password: String, for id: String) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            backend.submitAirPlayPassword(password, for: id, source: "mac") { done.resume() }
        }
    }

    private func failureCause(_ backend: NativeBackend, _ id: String) -> ConnectionFailure.Cause? {
        if case .failed(let f)? = backend.devices.first(where: { $0.id == id })?.connectionState { return f.cause }
        return nil
    }

    /// The retry not feeding the stored password to the engine (the
    /// converge's descriptor compare ignoring `password`) turns it red.
    @Test func submittedPasswordIsFedToTheEngineOnRetry() async {
        let store = InMemoryAirPlayPasswordStore()
        let (backend, engine, discovery) = makeBackend(passwordStore: store)
        let device = ap2Device(access: .password)
        engine.addFailures = [device.outputID.rawValue]
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        backend.setOutputSet([device.id])
        await pollUntil { self.connectionState(backend, device.id) == .awaitingPassword }

        engine.addFailures = []
        await submitAndWait(backend, "secret", for: device.id)
        backend.retryOutput(device.id)
        await pollUntil { backend.devices.first { $0.id == device.id }?.connectionState == .connected }
        #expect(engine.fedDescriptorList.last?.password == "secret")
        #expect(backend.devices.first { $0.id == device.id }?.hasStoredPassword == true)
    }

    /// Keeping a stored password after the receiver refused it (so every
    /// later retry repeats the wrong password) turns it red.
    @Test func refusedStoredPasswordIsDeleted() async {
        let store = InMemoryAirPlayPasswordStore()
        let device = ap2Device(access: .password)
        store.setPassword("wrong", for: device.id)
        let (backend, engine, discovery) = makeBackend(passwordStore: store)
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }
        #expect(backend.devices.first { $0.id == device.id }?.hasStoredPassword == true)

        backend.setOutputSet([device.id])
        await pollUntil { backend.devices.first { $0.id == device.id }?.connectionState == .connected }
        #expect(engine.fedDescriptorList.last?.password == "wrong")

        engine.pushState(device.outputID, .passwordRequired)
        await pollUntil { backend.devices.first { $0.id == device.id }?.hasStoredPassword == false }
        #expect(store.password(for: device.id) == nil)
        #expect(failureCause(backend, device.id) == .authRequired)
    }

    /// Mapping a password speaker's unexplained connect failure to `.unknown`
    /// (AirPlay 2 reports a refused password as a plain failure), so it reads
    /// `.failed` instead of `.awaitingPassword`, turns it red.
    @Test func passwordSpeakerConnectFailureReadsAsAuthRequired() async {
        let (backend, engine, discovery) = makeBackend()
        let device = ap2Device(access: .password)
        engine.addFailures = [device.outputID.rawValue]
        engine.addFailureError = .sessionFailed
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        backend.setOutputSet([device.id])
        await pollUntil {
            self.failureCause(backend, device.id) != nil
                || self.connectionState(backend, device.id) == .awaitingPassword
        }
        #expect(connectionState(backend, device.id) == .awaitingPassword)
    }

    /// A code speaker with no pairing, joined, whose add the receiver answers with a code demand.
    private func joinCodeSpeaker(_ access: AirPlayAccess, store: InMemoryAirPlayPasswordStore)
        async -> (NativeBackend, SpyEngine, DiscoveredDevice) {
        let (backend, engine, discovery) = makeBackend(passwordStore: store)
        let device = ap2Device(access: access)
        engine.addFailures = [device.outputID.rawValue]
        engine.addFailureError = .passwordRequired
        await startAndDiscover(backend, engine, discovery, device)
        backend.setOutputSet([device.id])
        await pollUntil { self.connectionState(backend, device.id) == .awaitingPassword }
        return (backend, engine, device)
    }

    /// Keeping `awaitsPassword` to `.authRequired` only, so a code demand parks as `.failed(.codeRequired)`, turns it red.
    @Test func aCodeDemandWithNoPairingWaitsForTheCode() async {
        let (backend, _, device) = await joinCodeSpeaker(.onScreenCode, store: InMemoryAirPlayPasswordStore())
        defer { backend.stop() }
        #expect(connectionState(backend, device.id) == .awaitingPassword)
        #expect(backend.devices.first { $0.id == device.id }?.isAvailable == true)
    }

    /// Dropping `.codeRequired` from `awaitsPassword`, so a code demand the
    /// engine reports on its state stream parks as `.failed`, turns it red.
    @Test func aCodeDemandReportedOnTheStateStreamWaitsForTheCode() async {
        let (backend, engine, discovery) = makeBackend(passwordStore: InMemoryAirPlayPasswordStore())
        defer { backend.stop() }
        let device = ap2Device(access: .onScreenCode)
        await startAndDiscover(backend, engine, discovery, device)
        backend.setOutputSet([device.id])
        await pollUntil { backend.devices.first { $0.id == device.id }?.isSelected == true }
        engine.pushState(device.outputID, .passwordRequired)
        await pollUntil {
            self.failureCause(backend, device.id) != nil
                || self.connectionState(backend, device.id) == .awaitingPassword
        }
        #expect(connectionState(backend, device.id) == .awaitingPassword)
        #expect(backend.devices.first { $0.id == device.id }?.isAvailable == true)
    }

    /// Sending a typed code down the password path instead of `engine.authorize`, or not feeding the earned key on the retry, turns it red.
    @Test func aGoodCodeStoresThePairingAndFeedsItOnTheRetry() async {
        let store = InMemoryAirPlayPasswordStore()
        let (backend, engine, device) = await joinCodeSpeaker(.onScreenCode, store: store)
        defer { backend.stop() }
        engine.authorizeResults[device.outputID.rawValue] = .success("KEY1")
        engine.addFailures = []
        await submitAndWait(backend, "1234", for: device.id)
        backend.retryOutput(device.id)
        await pollUntil { self.connectionState(backend, device.id) == .connected }
        #expect(store.pairingKey(for: device.id) == "KEY1")
        #expect(backend.devices.first { $0.id == device.id }?.hasStoredPassword == true)
        #expect(engine.fedDescriptorList.last?.authKey == "KEY1")
        #expect(engine.authorizeCalls.count == 1)
        #expect(engine.authorizeCalls.first?.0 == device.outputID)
        #expect(engine.authorizeCalls.first?.1 == "1234")
    }

    /// Forget queueing its Keychain deletes instead of running them before it
    /// returns turns it red: the next connect's feed reads the forgotten password.
    @Test func forgetDeletesBeforeTheNextFeedCanReadTheStore() async {
        let store = InMemoryAirPlayPasswordStore()
        let device = ap2Device(access: .password)
        store.setPassword("right", for: device.id)
        let (backend, engine, discovery) = makeBackend(passwordStore: store)
        defer { backend.stop() }
        await connectAP2(backend, engine, discovery, device)
        await pollUntil { self.connectionState(backend, device.id) == .connected }
        #expect(engine.fedDescriptorList.last?.password == "right")

        backend.forgetAirPlayPassword(for: device.id)
        let descriptor = backend.descriptorToFeed(id: device.id)
        #expect(descriptor != nil, "the feed still matched the engine's descriptor, so it read the forgotten password")
        #expect(descriptor?.password == nil)
    }

    /// The queued pairing-key write in `submitCodeLocked` ignoring a Forget
    /// tapped while `engine.authorize` was pending turns it red: the key comes back.
    @Test func aForgetDuringAnInFlightCodeCheckWinsOverTheLateKeyWrite() async {
        let store = InMemoryAirPlayPasswordStore()
        let (backend, engine, device) = await joinCodeSpeaker(.onScreenCode, store: store)
        defer { backend.stop() }
        engine.authorizeResults[device.outputID.rawValue] = .success("KEY1")
        let gate = HoldPoint()
        engine.authorizeGate = gate
        // Ends only once the completion runs, which it must even when the write is skipped.
        let submitted = Task { await self.submitAndWait(backend, "1234", for: device.id) }
        await pollUntil { gate.entered }
        backend.forgetAirPlayPassword(for: device.id)
        gate.open()
        await submitted.value
        #expect(store.pairingKey(for: device.id) == nil)
    }

    /// Retrying after a refused code, or reading the refusal as anything but `.codeRequired`, turns it red.
    @Test func aWrongCodeFailsAsCodeDidntWork() async {
        let store = InMemoryAirPlayPasswordStore()
        let (backend, engine, device) = await joinCodeSpeaker(.onScreenCode, store: store)
        defer { backend.stop() }
        engine.authorizeResults[device.outputID.rawValue] = .failure(.passwordRequired)
        let retried = OnceFlag()
        backend.submitAirPlayPassword("0000", for: device.id, source: "mac") { _ = retried.testAndSet() }
        await pollUntil { self.failureCause(backend, device.id) != nil }
        #expect(failureCause(backend, device.id) == .codeRequired)
        #expect(backend.devices.first { $0.id == device.id }?.isAvailable == false)
        #expect(retried.testAndSet() == false, "a refused code must not run the caller's retry")
        #expect(store.pairingKey(for: device.id) == nil)
    }

    /// `submitCodeLocked` arming no stale-report mark before `authorize`, so the
    /// state stream's echo of the refused code reopens the code wait, turns it red.
    @Test func aRefusedCodesEchoDoesNotReopenTheWait() async {
        let (backend, engine, discovery) = makeBackend(passwordStore: InMemoryAirPlayPasswordStore())
        defer { backend.stop() }
        let device = ap2Device(access: .onScreenCode)
        let marker = ap2Device(id: "AA:BB:CC:DD:EE:02", name: "Marker")
        engine.addFailures = [device.outputID.rawValue]
        engine.addFailureError = .passwordRequired
        await startAndDiscoverPair(backend, engine, discovery, device, marker)
        backend.setOutputSet([device.id])
        await pollUntil { self.connectionState(backend, device.id) == .awaitingPassword }

        engine.authorizeResults[device.outputID.rawValue] = .failure(.passwordRequired)
        backend.submitAirPlayPassword("0000", for: device.id, source: "mac") { }
        await pollUntil { self.failureCause(backend, device.id) != nil }
        // The dispatcher echoes the refusal on the state stream after the
        // completion; the marker's report shows once the echo has been applied.
        engine.pushState(device.outputID, .passwordRequired)
        engine.pushState(marker.outputID, .failed)
        await pollUntil { backend.devices.first { $0.id == marker.id }?.isAvailable == false }
        #expect(failureCause(backend, device.id) == .codeRequired)
        #expect(backend.devices.first { $0.id == device.id }?.isAvailable == false)
    }

    /// `submitCodeLocked` arming no stale-report mark before `authorize`, so the
    /// `.stopped` echo of the accepted code turns the retry's connecting row
    /// `.off`, turns it red.
    @Test func aGoodCodesStoppedEchoDoesNotStopTheRetry() async {
        let (backend, engine, discovery) = makeBackend(passwordStore: InMemoryAirPlayPasswordStore())
        defer { backend.stop() }
        let device = ap2Device(access: .onScreenCode)
        let marker = ap2Device(id: "AA:BB:CC:DD:EE:02", name: "Marker")
        engine.addFailures = [device.outputID.rawValue]
        engine.addFailureError = .passwordRequired
        await startAndDiscoverPair(backend, engine, discovery, device, marker)
        backend.setOutputSet([device.id])
        await pollUntil { self.connectionState(backend, device.id) == .awaitingPassword }

        engine.authorizeResults[device.outputID.rawValue] = .success("KEY1")
        engine.addFailures = []
        let retryAdd = HoldPoint()
        engine.onAddOutputHold = { id, _ in
            guard id == device.outputID else { return }
            await retryAdd.hold()
        }
        await submitAndWait(backend, "1234", for: device.id)
        backend.retryOutput(device.id)
        await pollUntil { retryAdd.entered }
        engine.pushState(device.outputID, .stopped)
        engine.pushState(marker.outputID, .failed)
        await pollUntil { backend.devices.first { $0.id == marker.id }?.isAvailable == false }
        #expect(connectionState(backend, device.id) != .off)
        retryAdd.open()
        await pollUntil { self.connectionState(backend, device.id) == .connected }
        #expect(engine.fedDescriptorList.last?.authKey == "KEY1")
        #expect(engine.addedIDs.filter { $0 == device.outputID }.count == 2)
    }

    /// Keeping a pairing key the receiver refused (so every join repeats it), or retrying it forever, turns it red.
    @Test func aRejectedStoredPairingIsDroppedAndTheJoinAsksForACodeAgain() async {
        let store = InMemoryAirPlayPasswordStore()
        let device = ap2Device(access: .onScreenCode)
        store.setPairingKey("OLD", for: device.id)
        let (backend, engine, discovery) = makeBackend(passwordStore: store)
        defer { backend.stop() }
        engine.addFailures = [device.outputID.rawValue]
        engine.addFailureError = .passwordRequired
        await startAndDiscover(backend, engine, discovery, device)

        backend.setOutputSet([device.id])
        await pollUntil { self.connectionState(backend, device.id) == .awaitingPassword }
        #expect(store.pairingKey(for: device.id) == nil)
        #expect(engine.addedIDs.filter { $0 == device.outputID }.count == 2)
        #expect(engine.fedDescriptorList.last?.authKey == nil)
        #expect(connectionState(backend, device.id) == .awaitingPassword)
    }

    /// The state-stream arm failing the row as `.failed(.codeRequired)` (with an
    /// `airplay:session_failed`) when the echo of a refused stored pairing key
    /// lands before the converge catch turns it red: the catch's extra attempt
    /// owns that join's result, and the popover would open "Code didn't work"
    /// for a code nobody typed.
    @Test func aRefusedPairingEchoThatBeatsTheCatchStillEndsInTheWait() async {
        let store = InMemoryAirPlayPasswordStore()
        let device = ap2Device(access: .onScreenCode)
        store.setPairingKey("OLD", for: device.id)
        let (backend, engine, discovery) = makeBackend(passwordStore: store)
        defer { backend.stop() }
        engine.addFailures = [device.outputID.rawValue]
        engine.addFailureError = .passwordRequired
        let sawRefusal = OnceFlag()
        engine.onMirroredAddFailure = { _ in
            // The echo is applied with the key's delete, before the add throws.
            await pollUntil { backend.devices.first { $0.id == device.id }?.hasStoredPassword == false }
            if self.failureCause(backend, device.id) == .codeRequired { _ = sawRefusal.testAndSet() }
        }
        await startAndDiscover(backend, engine, discovery, device)

        backend.setOutputSet([device.id])
        await pollUntil { self.connectionState(backend, device.id) == .awaitingPassword }
        #expect(sawRefusal.testAndSet() == false, "the row read Code didn't work before the catch's extra attempt")
        #expect(engine.addedIDs.filter { $0 == device.outputID }.count == 2)
        #expect(store.pairingKey(for: device.id) == nil)
        #expect(engine.fedDescriptorList.last?.authKey == nil)
        #expect(connectionState(backend, device.id) == .awaitingPassword)
    }

    // Keeping the fed key in `fedDescriptors` after a plain connect failure
    // turns it red: the sender clears its own copy when an encrypted SETUP times
    // out, so the next join must feed the stored key again or the receiver shows a code.
    @Test func aTimedOutSetupRefeedsTheStoredPairingOnTheNextJoin() async {
        let store = InMemoryAirPlayPasswordStore()
        let device = ap2Device(access: .onScreenCode)
        store.setPairingKey("KEY1", for: device.id)
        let (backend, engine, discovery) = makeBackend(passwordStore: store)
        defer { backend.stop() }
        engine.addFailures = [device.outputID.rawValue]
        engine.addFailureError = .sessionFailed
        await startAndDiscover(backend, engine, discovery, device)

        backend.setOutputSet([device.id])
        await pollUntil { engine.addedIDs.contains(device.outputID) && self.connectionState(backend, device.id) != .connecting }
        let fedBefore = engine.fedDescriptorList.count
        engine.addFailures = []
        backend.setOutputSet([])
        backend.setOutputSet([device.id])
        await pollUntil { self.connectionState(backend, device.id) == .connected }
        #expect(engine.fedDescriptorList.dropFirst(fedBefore).last?.authKey == "KEY1")
        #expect(store.pairingKey(for: device.id) == "KEY1")
    }

    /// Leaving the fed pairing key in place when a per-app bind fails in `handleBindFailure` turns it red.
    @Test func aTimedOutPerAppBindRefeedsTheStoredPairingOnTheNextDiscoveryUpdate() async {
        let store = InMemoryAirPlayPasswordStore()
        let perApp = workingPerAppCapture(bundleIDs: ["com.foo"])
        let device = ap2Device(access: .onScreenCode)
        store.setPairingKey("KEY1", for: device.id)
        let (backend, engine, discovery) = makeBackend(passwordStore: store, injectedPerAppCapture: perApp)
        defer { backend.stop() }
        await startAndDiscover(backend, engine, discovery, device)
        engine.addFailures = [device.outputID.rawValue]
        engine.addFailureError = .sessionFailed

        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])
        await pollUntil { self.failureCause(backend, device.id) != nil }
        let fedBefore = engine.fedDescriptorList.count
        discovery.fire(.updated(device))
        await pollUntil { engine.fedDescriptorList.count > fedBefore }
        #expect(engine.fedDescriptorList.dropFirst(fedBefore).first?.authKey == "KEY1")
        #expect(store.pairingKey(for: device.id) == "KEY1")
    }

    /// Feeding the stored pairing key again after the receiver refused it, when
    /// the Keychain delete left it in place (no `rejectedPairingKeyIDs` skip),
    /// turns it red: the join refeeds the stale key and loops.
    @Test func aRejectedPairingIsNotFedAgainEvenIfTheKeychainDeleteFails() async {
        let store = ScriptedPasswordStore(keepsPairingKeys: true)
        let device = ap2Device(access: .onScreenCode)
        store.setPairingKey("OLD", for: device.id)
        let (backend, engine, discovery) = makeBackend(passwordStore: store)
        defer { backend.stop() }
        engine.addFailures = [device.outputID.rawValue]
        engine.addFailureError = .passwordRequired
        await startAndDiscover(backend, engine, discovery, device)

        backend.setOutputSet([device.id])
        await pollUntil { self.connectionState(backend, device.id) == .awaitingPassword }
        #expect(engine.addedIDs.filter { $0 == device.outputID }.count == 2)
        #expect(engine.fedDescriptorList.last?.authKey == nil)
        #expect(connectionState(backend, device.id) == .awaitingPassword)
    }

    /// The discovery re-feed falling back to the refused key still held in
    /// `fedDescriptors` (the fallback skipping the `rejectedPairingKeyIDs` check)
    /// turns it red: a re-announce puts the refused key back on the device.
    @Test func aRefusedPairingIsNotFedBackByADiscoveryUpdate() async {
        let store = InMemoryAirPlayPasswordStore()
        let device = ap2Device(access: .onScreenCode)
        store.setPairingKey("OLD", for: device.id)
        let (backend, engine, discovery) = makeBackend(passwordStore: store)
        defer { backend.stop() }
        await startAndDiscover(backend, engine, discovery, device)
        backend.setOutputSet([device.id])
        await pollUntil { self.connectionState(backend, device.id) == .connected }
        #expect(engine.fedDescriptorList.last?.authKey == "OLD")

        engine.pushState(device.outputID, .passwordRequired)
        await pollUntil { backend.devices.first { $0.id == device.id }?.hasStoredPassword == false }
        let fedBefore = engine.fedDescriptorList.count
        discovery.fire(.updated(ap2Device(name: "Moved Move", access: .onScreenCode)))
        await pollUntil { engine.fedDescriptorList.count > fedBefore }
        #expect(!engine.fedDescriptorList.dropFirst(fedBefore).contains { $0.authKey == "OLD" })
    }

    /// Mapping an every-time receiver's (status-flags bit 3) code demand to the
    /// code wait, or sending its typed code to `engine.authorize`, turns it red:
    /// the sender frees the key and asks for a fresh code on every start, so the
    /// retry would wait for a code forever.
    @Test func anEveryTimeReceiverFailsAsUnsupportedAndTakesNoCode() async {
        let store = InMemoryAirPlayPasswordStore()
        let (backend, engine, discovery) = makeBackend(passwordStore: store)
        defer { backend.stop() }
        let device = ap2Device(access: .onScreenCodeEveryTime)
        engine.addFailures = [device.outputID.rawValue]
        engine.addFailureError = .passwordRequired
        await startAndDiscover(backend, engine, discovery, device)
        backend.setOutputSet([device.id])
        await pollUntil { self.failureCause(backend, device.id) != nil }
        #expect(failureCause(backend, device.id) == .codeEveryTimeUnsupported)
        #expect(backend.devices.first { $0.id == device.id }?.isAvailable == false)

        engine.authorizeResults[device.outputID.rawValue] = .success("KEY1")
        let completed = OnceFlag()
        backend.submitAirPlayPassword("1234", for: device.id, source: "mac") { _ = completed.testAndSet() }
        backend.stateQueue.sync {}
        await MainActor.run {}
        #expect(engine.authorizeCalls.isEmpty)
        #expect(store.pairingKey(for: device.id) == nil)
        #expect(completed.testAndSet() == false, "an every-time receiver takes no code, so nothing retries")
    }

    /// Mapping a password demand from a Home-only receiver (a Mac in Current
    /// User AirPlay mode) to `.authRequired`, offering a password sheet no
    /// password satisfies, turns it red.
    @Test func passwordRequiredOnHomeOnlySpeakerReadsAsHomeMembersOnly() async {
        let (backend, engine, discovery) = makeBackend()
        let device = ap2Device(access: .homeMembersOnly)
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        backend.setOutputSet([device.id])
        await pollUntil { backend.devices.first { $0.id == device.id }?.isSelected == true }
        engine.pushState(device.outputID, .passwordRequired)
        await pollUntil { self.failureCause(backend, device.id) != nil }
        #expect(failureCause(backend, device.id) == .homeMembersOnly)
    }

    /// Deleting the stored password on a plain `sessionFailed` (a guessed
    /// refusal, which a Wi-Fi blip also produces) turns it red.
    @Test func sessionFailedOnPasswordSpeakerKeepsTheStoredPassword() async {
        let store = InMemoryAirPlayPasswordStore()
        let device = ap2Device(access: .password)
        store.setPassword("right", for: device.id)
        let (backend, engine, discovery) = makeBackend(passwordStore: store)
        defer { backend.stop() }
        engine.addFailures = [device.outputID.rawValue]
        engine.addFailureError = .sessionFailed
        await startAndDiscover(backend, engine, discovery, device)

        backend.setOutputSet([device.id])
        await pollUntil { self.failureCause(backend, device.id) != nil }
        #expect(failureCause(backend, device.id) == .authRequired)
        #expect(backend.devices.first { $0.id == device.id }?.hasStoredPassword == true)
        #expect(store.password(for: device.id) == "right")
    }

    /// Reading a `.raop` password speaker's plain `sessionFailed` as `.authRequired` (the AirPlay 2 guess; the RAOP sender reports a bad password itself) turns it red.
    @Test func sessionFailedOnAirPlay1PasswordSpeakerReadsAsUnknownAndKeepsThePassword() async {
        let store = InMemoryAirPlayPasswordStore()
        let device = ap1Device(access: .password)
        store.setPassword("right", for: device.id)
        let (backend, engine, discovery) = makeBackend(passwordStore: store)
        defer { backend.stop() }
        engine.addFailures = [device.outputID.rawValue]
        engine.addFailureError = .sessionFailed
        await startAndDiscover(backend, engine, discovery, device)

        backend.setOutputSet([device.id])
        await pollUntil { self.failureCause(backend, device.id) != nil }
        #expect(failureCause(backend, device.id) == .unknown)
        #expect(engine.fedDescriptorList.last?.password == "right")
        #expect(backend.devices.first { $0.id == device.id }?.hasStoredPassword == true)
        #expect(store.password(for: device.id) == "right")
    }

    /// Reading any connect error on a password speaker as a refused password
    /// (instead of only `sessionFailed`) turns it red.
    @Test func operationRejectedOnPasswordSpeakerReadsAsUnknown() async {
        let (backend, engine, discovery) = makeBackend()
        defer { backend.stop() }
        let device = ap2Device(access: .password)
        engine.addFailures = [device.outputID.rawValue]
        engine.addFailureError = .operationRejected
        await startAndDiscover(backend, engine, discovery, device)

        backend.setOutputSet([device.id])
        await pollUntil { self.failureCause(backend, device.id) != nil }
        #expect(failureCause(backend, device.id) == .unknown)
    }

    /// Parking the speaker when a password arrives while its connect is still
    /// failing (so the typed password never reaches the receiver) turns it red.
    @Test func passwordSubmittedDuringAFailingConnectReachesTheNextAttempt() async {
        let store = InMemoryAirPlayPasswordStore()
        let (backend, engine, discovery) = makeBackend(passwordStore: store)
        defer { backend.stop() }
        let device = ap2Device(access: .password)
        await startAndDiscover(backend, engine, discovery, device)
        let addHold = HoldPoint()
        let secondAdd = OnceFlag()
        engine.addFailures = [device.outputID.rawValue]
        engine.onAddOutputHold = { id, _ in
            guard id == device.outputID else { return }
            if secondAdd.testAndSet() { engine.addFailures = [] } else { await addHold.hold() }
        }

        backend.setOutputSet([device.id])
        await pollUntil { addHold.entered }
        await submitAndWait(backend, "secret", for: device.id)
        backend.retryOutput(device.id)
        addHold.open()

        await pollUntil { backend.devices.first { $0.id == device.id }?.connectionState == .connected }
        #expect(backend.devices.first { $0.id == device.id }?.connectionState == .connected)
        #expect(engine.fedDescriptorList.last?.password == "secret")
    }

    /// Leaving the typed password in place after the attempt that carried it
    /// (so a later Try again feeds a password the store never kept) turns it red.
    @Test func passwordTheStoreNeverKeepsBuysExactlyOneExtraAttempt() async {
        let store = ScriptedPasswordStore(dropsWrites: true)
        let (backend, engine, discovery) = makeBackend(passwordStore: store)
        defer { backend.stop() }
        let device = ap2Device(access: .password)
        await startAndDiscover(backend, engine, discovery, device)
        let firstAdd = HoldPoint()
        let sawFirst = OnceFlag()
        engine.addFailures = [device.outputID.rawValue]
        engine.onAddOutputHold = { id, _ in
            guard id == device.outputID, !sawFirst.testAndSet() else { return }
            await firstAdd.hold()
        }
        let adds = { engine.addedIDs.filter { $0 == device.outputID }.count }

        backend.setOutputSet([device.id])
        await pollUntil { firstAdd.entered }
        await submitAndWait(backend, "secret", for: device.id)
        firstAdd.open()
        await pollUntil { self.failureCause(backend, device.id) != nil }
        #expect(adds() == 2)
        #expect(engine.fedDescriptorList.last?.password == "secret")

        backend.retryOutput(device.id)
        await pollUntil { adds() == 3 && self.connectionState(backend, device.id) == .awaitingPassword }
        #expect(adds() == 3)
        #expect(engine.fedDescriptorList.last?.password == nil)
        #expect(connectionState(backend, device.id) == .awaitingPassword)
    }

    /// Setting the typed-password mark after the store write (so a
    /// `.passwordRequired` catch in between deletes the password just typed)
    /// turns it red.
    @Test func passwordRequiredLandingRightAfterASubmitKeepsTheTypedPassword() async {
        let store = ScriptedPasswordStore()
        let device = ap2Device(access: .password)
        store.setPassword("old", for: device.id)
        let (backend, engine, discovery) = makeBackend(passwordStore: store)
        defer { backend.stop() }
        await startAndDiscover(backend, engine, discovery, device)
        let firstAdd = HoldPoint()
        let sawFirst = OnceFlag()
        // Signalled when the catch has either deleted a password or looped
        // into the next attempt; each wait passes the signal on, so a later
        // `onSet` does not block.
        let catchSettled = DispatchSemaphore(value: 0)
        store.onRemove = { catchSettled.signal() }
        engine.addFailures = [device.outputID.rawValue]
        engine.addFailureError = .passwordRequired
        engine.onAddOutputHold = { id, _ in
            guard id == device.outputID else { return }
            if sawFirst.testAndSet() {
                engine.addFailures = []
                catchSettled.signal()
            } else {
                await firstAdd.hold()
            }
        }
        // The failed add lands at the store write, after the mark: the hook
        // lets it fail and waits until the catch has either deleted a password
        // or looped into the next attempt.
        store.onSet = {
            firstAdd.open()
            catchSettled.wait()
            catchSettled.signal()
        }

        backend.setOutputSet([device.id])
        await pollUntil { firstAdd.entered }
        #expect(engine.fedDescriptorList.last?.password == "old")
        await submitAndWait(backend, "new", for: device.id)

        await pollUntil { backend.devices.first { $0.id == device.id }?.connectionState == .connected }
        #expect(store.removeCount == 0)
        #expect(store.password(for: device.id) == "new")
        #expect(backend.devices.first { $0.id == device.id }?.hasStoredPassword == true)
    }

    /// Feeding the catch's extra attempt from the store (dropping
    /// `passwordForNextFeed`) while the Keychain write has not landed turns it red.
    @Test func extraAttemptCarriesTheTypedPasswordBeforeTheStoreWriteLands() async {
        let store = ScriptedPasswordStore()
        let writeGate = DispatchSemaphore(value: 0)
        store.onWillSet = { writeGate.wait() }
        let (backend, engine, discovery) = makeBackend(passwordStore: store)
        defer { backend.stop() }
        let device = ap2Device(access: .password)
        await startAndDiscover(backend, engine, discovery, device)
        let firstAdd = HoldPoint()
        let sawFirst = OnceFlag()
        engine.addFailures = [device.outputID.rawValue]
        engine.onAddOutputHold = { id, _ in
            guard id == device.outputID else { return }
            if sawFirst.testAndSet() { engine.addFailures = [] } else { await firstAdd.hold() }
        }

        backend.setOutputSet([device.id])
        await pollUntil { firstAdd.entered }
        backend.submitAirPlayPassword("secret", for: device.id, source: "mac") {}
        await pollUntil { backend.devices.first { $0.id == device.id }?.hasStoredPassword == true }
        firstAdd.open()

        await pollUntil { backend.devices.first { $0.id == device.id }?.connectionState == .connected }
        #expect(engine.fedDescriptorList.last?.password == "secret")
        #expect(store.password(for: device.id) == nil)
        writeGate.signal()
        await pollUntil { store.password(for: device.id) == "secret" }
    }

    /// Dispatching the Keychain writes on a concurrent queue (the second submit's write landing while the first is still held) turns it red.
    @Test func twoSubmitsStoreTheLastSubmittedPassword() async {
        let store = ScriptedPasswordStore()
        let writeGate = DispatchSemaphore(value: 0)
        let entered = LockedBool(false)
        let sawFirstWrite = OnceFlag()
        store.onWillSet = {
            guard !sawFirstWrite.testAndSet() else { return }
            entered.set(true)
            writeGate.wait()
        }
        let (backend, engine, discovery) = makeBackend(passwordStore: store)
        defer { backend.stop() }
        let device = ap2Device(access: .password)
        await startAndDiscover(backend, engine, discovery, device)
        let firstDone = LockedBool(false)
        let secondDone = LockedBool(false)

        backend.submitAirPlayPassword("first", for: device.id, source: "mac") { firstDone.set(true) }
        backend.submitAirPlayPassword("second", for: device.id, source: "phone") { secondDone.set(true) }
        await pollUntil { entered.get() }
        // Both submits have queued their writes once `stateQueue` drains. On a
        // concurrent write queue the second write would now run while the first
        // is held, but nothing marks a write waiting behind a held one on a
        // serial queue, so only time can give it the chance.
        backend.stateQueue.sync {}
        try? await Task.sleep(nanoseconds: 300_000_000) // real-time-ok: a concurrent write queue shows only by running the second write while the first is held, and no event marks a write queued behind a held one
        writeGate.signal()
        writeGate.signal()
        await pollUntil { firstDone.get() }
        await pollUntil { secondDone.get() }

        #expect(store.password(for: device.id) == "second")
        #expect(backend.devices.first { $0.id == device.id }?.hasStoredPassword == true)
    }

    /// Building a discovery re-feed's password from the store alone (dropping
    /// the fed one in `feedEngineIfAvailable`) turns it red: the `.updated`
    /// lands before the Keychain write and feeds the engine no password.
    @Test func discoveryUpdateDuringTheExtraAttemptKeepsTheTypedPassword() async {
        let store = ScriptedPasswordStore()
        let writeGate = DispatchSemaphore(value: 0)
        store.onWillSet = { writeGate.wait() }
        let (backend, engine, discovery) = makeBackend(passwordStore: store)
        defer { backend.stop() }
        let device = ap2Device(access: .password)
        await startAndDiscover(backend, engine, discovery, device)
        let firstAdd = HoldPoint()
        let extraAdd = HoldPoint()
        let sawFirst = OnceFlag()
        engine.addFailures = [device.outputID.rawValue]
        engine.onAddOutputHold = { id, _ in
            guard id == device.outputID else { return }
            if sawFirst.testAndSet() {
                engine.addFailures = []
                await extraAdd.hold()
            } else {
                await firstAdd.hold()
            }
        }

        backend.setOutputSet([device.id])
        await pollUntil { firstAdd.entered }
        backend.submitAirPlayPassword("secret", for: device.id, source: "mac") {}
        await pollUntil { backend.devices.first { $0.id == device.id }?.hasStoredPassword == true }
        firstAdd.open()
        await pollUntil { extraAdd.entered }
        #expect(engine.fedDescriptorList.last?.password == "secret")

        // A changed port makes the re-feed happen either way, so the test can
        // wait for it and read the password it carried.
        let moved = DiscoveredDevice(
            id: device.id,
            descriptor: DeviceDescriptor(
                name: device.descriptor.name, address: device.descriptor.address,
                family: .ipv4, port: device.descriptor.port + 1,
                txtRecord: device.descriptor.txtRecord),
            outputID: device.outputID, isAirPlay2Supported: true, access: .password)
        discovery.fire(.updated(moved))
        await pollUntil { engine.fedDescriptorList.last?.port == moved.descriptor.port }
        #expect(engine.fedDescriptorList.last?.port == moved.descriptor.port)
        #expect(engine.fedDescriptorList.last?.password == "secret")
        #expect(store.password(for: device.id) == nil)

        extraAdd.open()
        writeGate.signal()
        await pollUntil { store.password(for: device.id) == "secret" }
    }

    /// Parking the speaker or showing it refused when the state stream reports
    /// the failed connect before the catch runs (so the typed password never
    /// reaches the receiver) turns it red.
    @Test func passwordSubmittedDuringAFailingConnectSurvivesTheStateStreamReport() async {
        let store = InMemoryAirPlayPasswordStore()
        let (backend, engine, discovery) = makeBackend(passwordStore: store)
        defer { backend.stop() }
        let device = ap2Device(access: .password)
        let marker = ap2Device(id: "AA:BB:CC:DD:EE:02", name: "Marker")
        await startAndDiscoverPair(backend, engine, discovery, device, marker)
        let log = StateLog()
        let stream = backend.makeEventStream()
        let task = Task {
            for await event in stream {
                if case .deviceUpdated(let d) = event, d.id == device.id { log.append(d.connectionState) }
            }
        }
        defer { task.cancel() }
        let addHold = HoldPoint()
        let secondAdd = OnceFlag()
        engine.addFailures = [device.outputID.rawValue]
        engine.onAddOutputHold = { id, _ in
            guard id == device.outputID else { return }
            if secondAdd.testAndSet() { engine.addFailures = [] } else { await addHold.hold() }
        }
        engine.onMirroredAddFailure = { _ in
            // The state stream is applied in order, so once the marker's
            // report shows, the echo before it has been applied too.
            engine.pushState(marker.outputID, .failed)
            await pollUntil { backend.devices.first { $0.id == marker.id }?.isAvailable == false }
        }

        backend.setOutputSet([device.id])
        await pollUntil { addHold.entered }
        await submitAndWait(backend, "secret", for: device.id)
        backend.retryOutput(device.id)
        addHold.open()

        await pollUntil { log.all.contains(.connected) }
        #expect(log.all.contains(.connected))
        #expect(engine.fedDescriptorList.last?.password == "secret")
        #expect(!log.all.contains { if case .failed = $0 { return true } else { return false } })
    }

    /// Dropping `expectStaleFailure` (so the state-stream echo of a failed add
    /// that lands after the catch has looped parks the speaker and shows the
    /// typed password refused), or never consuming it (so a later genuine
    /// failure is swallowed), turns it red.
    @Test func passwordSubmittedDuringAFailingConnectSurvivesALateStateStreamReport() async {
        let store = InMemoryAirPlayPasswordStore()
        let (backend, engine, discovery) = makeBackend(passwordStore: store)
        defer { backend.stop() }
        let device = ap2Device(access: .password)
        let marker = ap2Device(id: "AA:BB:CC:DD:EE:02", name: "Marker")
        await startAndDiscoverPair(backend, engine, discovery, device, marker)
        let log = StateLog()
        let stream = backend.makeEventStream()
        let task = Task {
            for await event in stream {
                if case .deviceUpdated(let d) = event, d.id == device.id { log.append(d.connectionState) }
            }
        }
        defer { task.cancel() }
        // The spy's scripted add failure throws with no state report, so the
        // test sends that report itself, after the catch has looped.
        let firstAdd = HoldPoint()
        let secondAdd = HoldPoint()
        let sawFirst = OnceFlag()
        engine.addFailures = [device.outputID.rawValue]
        engine.onAddOutputHold = { id, _ in
            guard id == device.outputID else { return }
            if sawFirst.testAndSet() {
                engine.addFailures = []
                await secondAdd.hold()
            } else {
                await firstAdd.hold()
            }
        }

        backend.setOutputSet([device.id])
        await pollUntil { firstAdd.entered }
        await submitAndWait(backend, "secret", for: device.id)
        backend.retryOutput(device.id)
        firstAdd.open()
        await pollUntil { secondAdd.entered }
        #expect(engine.fedDescriptorList.last?.password == "secret")

        engine.pushState(device.outputID, .failed)
        engine.pushState(marker.outputID, .failed)
        await pollUntil { backend.devices.first { $0.id == marker.id }?.isAvailable == false }
        secondAdd.open()

        // Wait on the log, not `backend.devices`: the log's consumer task can
        // trail the backend's own state on a loaded machine.
        await pollUntil { log.all.contains(.connected) }
        #expect(log.all.contains(.connected))
        #expect(!log.all.contains { if case .failed = $0 { return true } else { return false } })

        engine.pushState(device.outputID, .failed)
        await pollUntil { self.failureCause(backend, device.id) != nil }
        #expect(failureCause(backend, device.id) == .droppedMidStream)
        #expect(backend.devices.first { $0.id == device.id }?.isAvailable == false)
    }

    /// Leaving `expectStaleFailure` set after the engine's good report for the
    /// extra attempt (so a later genuine failure is dropped) turns it red.
    @Test func goodStateReportClearsAnUnspentStaleFailureExpectation() async {
        let store = InMemoryAirPlayPasswordStore()
        let (backend, engine, discovery) = makeBackend(passwordStore: store)
        defer { backend.stop() }
        let device = ap2Device(access: .password)
        await startAndDiscover(backend, engine, discovery, device)
        // The scripted add failure throws with no state report, so the catch
        // expects one that never comes.
        let firstAdd = HoldPoint()
        let sawFirst = OnceFlag()
        engine.addFailures = [device.outputID.rawValue]
        engine.onAddOutputHold = { id, _ in
            guard id == device.outputID else { return }
            if sawFirst.testAndSet() { engine.addFailures = [] } else { await firstAdd.hold() }
        }

        backend.setOutputSet([device.id])
        await pollUntil { firstAdd.entered }
        await submitAndWait(backend, "secret", for: device.id)
        backend.retryOutput(device.id)
        firstAdd.open()
        await pollUntil { backend.devices.first { $0.id == device.id }?.connectionState == .connected }

        engine.pushState(device.outputID, .connected)
        engine.pushState(device.outputID, .failed)
        await pollUntil { self.failureCause(backend, device.id) != nil }
        #expect(failureCause(backend, device.id) == .droppedMidStream)
        #expect(backend.devices.first { $0.id == device.id }?.isAvailable == false)
    }

    /// Leaving the `.stopped` arm blind to `expectStaleFailure` (so the stale
    /// flag outlives that echo and swallows the next genuine failure) turns it red.
    @Test func staleFailureEchoArrivingAsStoppedStillLetsTheNextFailurePark() async {
        let store = InMemoryAirPlayPasswordStore()
        let (backend, engine, discovery) = makeBackend(passwordStore: store)
        defer { backend.stop() }
        let device = ap2Device(access: .password)
        await startAndDiscover(backend, engine, discovery, device)
        // The scripted add failure throws with no state report, so the catch
        // expects one; it arrives below as `.stopped`.
        let firstAdd = HoldPoint()
        let sawFirst = OnceFlag()
        engine.addFailures = [device.outputID.rawValue]
        engine.onAddOutputHold = { id, _ in
            guard id == device.outputID else { return }
            if sawFirst.testAndSet() { engine.addFailures = [] } else { await firstAdd.hold() }
        }

        backend.setOutputSet([device.id])
        await pollUntil { firstAdd.entered }
        await submitAndWait(backend, "secret", for: device.id)
        backend.retryOutput(device.id)
        firstAdd.open()
        await pollUntil { backend.devices.first { $0.id == device.id }?.connectionState == .connected }

        engine.pushState(device.outputID, .stopped)
        engine.pushState(device.outputID, .failed)
        await pollUntil { self.failureCause(backend, device.id) != nil }
        #expect(failureCause(backend, device.id) == .droppedMidStream)
        #expect(backend.devices.first { $0.id == device.id }?.isAvailable == false)
    }

    /// Letting a password typed with no connect in progress hide a live
    /// session's drop (no `.failed`, no park) turns it red.
    @Test func pendingPasswordWithNoConnectInProgressStillReportsADroppedSession() async {
        let store = InMemoryAirPlayPasswordStore()
        let (backend, engine, discovery) = makeBackend(passwordStore: store)
        defer { backend.stop() }
        let device = ap2Device(access: .password)
        await startAndDiscover(backend, engine, discovery, device)
        backend.setOutputSet([device.id])
        await pollUntil { backend.devices.first { $0.id == device.id }?.connectionState == .connected }

        await submitAndWait(backend, "secret", for: device.id)
        engine.pushState(device.outputID, .failed)

        await pollUntil { self.failureCause(backend, device.id) != nil }
        #expect(failureCause(backend, device.id) == .droppedMidStream)
    }

    /// Marking a password speaker unavailable before anyone supplied a
    /// password (hiding its "Enter password" offer) turns it red.
    @Test func passwordDemandLeavesSpeakerAvailableUntilAPasswordIsRefused() async {
        let store = InMemoryAirPlayPasswordStore()
        let (backend, engine, discovery) = makeBackend(passwordStore: store)
        defer { backend.stop() }
        let device = ap2Device(access: .password)
        engine.addFailures = [device.outputID.rawValue]
        engine.addFailureError = .passwordRequired
        await startAndDiscover(backend, engine, discovery, device)

        backend.setOutputSet([device.id])
        await pollUntil { self.connectionState(backend, device.id) == .awaitingPassword }
        #expect(backend.devices.first { $0.id == device.id }?.isAvailable == true)

        await submitAndWait(backend, "wrong", for: device.id)
        backend.retryOutput(device.id)
        await pollUntil { backend.devices.first { $0.id == device.id }?.isAvailable == false }
        #expect(engine.fedDescriptorList.last?.password == "wrong")
        #expect(backend.devices.first { $0.id == device.id }?.isAvailable == false)
        #expect(failureCause(backend, device.id) == .authRequired)
    }

    /// Writing `.failed` instead of `.awaitingPassword` in the converge catch
    /// (the wait times out), or counting a password-waiting speaker in
    /// `reconcileSilenceWatchdog`'s `desiredNonLocal` (the countdown stays armed
    /// after the wait begins), turns it red. It also turns red if
    /// `reconcileCaptureGate` counts a speaker in `.awaitingPassword` (the tap
    /// keeps running and the Mac stays mute until the sheet is answered), or if
    /// the accepted password's `.connecting` no longer re-runs the gate.
    @Test func passwordDemandWithNoPasswordFedReadsAsAwaitingPassword() async {
        let scheduler = ManualWatchdogScheduler()
        let (backend, engine, discovery) = makeBackend(watchdogScheduler: scheduler)
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        defer { backend.stop() }
        let device = ap2Device(access: .password)
        engine.addFailures = [device.outputID.rawValue]
        engine.addFailureError = .passwordRequired
        await startAndDiscover(backend, engine, discovery, device)

        backend.setOutputSet([device.id])
        await pollUntil { self.connectionState(backend, device.id) == .awaitingPassword }
        #expect(backend.devices.first { $0.id == device.id }?.isAvailable == true)
        #expect(!scheduler.hasPending)
        await pollUntil { !capture.isCapturing }
        #expect(!capture.isCapturing)
        #expect(!backend.test_silenceFallbackActive)

        engine.addFailures = []
        await submitAndWait(backend, "secret", for: device.id)
        backend.retryOutput(device.id)
        await pollUntil { self.connectionState(backend, device.id) == .connected }
        await pollUntil { capture.isCapturing }
        #expect(capture.isCapturing)
        #expect(!scheduler.hasPending)
    }

    /// Turns red if the gate stops capture when any selected speaker waits for
    /// a password instead of when every one does.
    @Test func aWaitingSpeakerBesideAConnectedOneLeavesCaptureRunning() async {
        let scheduler = ManualWatchdogScheduler()
        let (backend, engine, discovery) = makeBackend(watchdogScheduler: scheduler)
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        defer { backend.stop() }
        let open = ap2Device(id: "AA:BB:CC:DD:EE:02", name: "Open Speaker")
        let locked = ap2Device(id: "AA:BB:CC:DD:EE:03", name: "Locked Speaker", access: .password)
        await startAndDiscoverPair(backend, engine, discovery, open, locked)
        engine.addFailures = [locked.outputID.rawValue]
        engine.addFailureError = .passwordRequired

        backend.setOutputSet([open.id, locked.id])
        await pollUntil {
            self.connectionState(backend, open.id) == .connected
                && self.connectionState(backend, locked.id) == .awaitingPassword
        }
        #expect(capture.isCapturing)
        #expect(!backend.test_silenceFallbackActive)
        #expect(!scheduler.hasPending)
    }

    /// Dropping the `.failed(.authRequired)` case from `reconcileSilenceWatchdog`'s
    /// `desiredNonLocal` exclusion turns it red: the countdown the retry's
    /// `.connecting` armed stays armed after the refusal.
    @Test func refusedPasswordArmsNoSilenceCountdown() async {
        let scheduler = ManualWatchdogScheduler()
        let (backend, engine, discovery) = makeBackend(watchdogScheduler: scheduler)
        defer { backend.stop() }
        let device = ap2Device(access: .password)
        engine.addFailures = [device.outputID.rawValue]
        engine.addFailureError = .passwordRequired
        await startAndDiscover(backend, engine, discovery, device)

        backend.setOutputSet([device.id])
        await pollUntil { self.connectionState(backend, device.id) == .awaitingPassword }
        await submitAndWait(backend, "wrong", for: device.id)
        backend.retryOutput(device.id)
        await pollUntil { self.failureCause(backend, device.id) == .authRequired }
        #expect(!scheduler.hasPending)
    }

    /// Turns red if the gate counts a speaker that refused its password (capture
    /// restarts and the Mac goes mute), or if the watchdog's early return keeps
    /// the fallback banner up for it.
    @Test func fallbackThatAlreadyFiredEndsWithoutRestartingCaptureWhenTheLoneSpeakerRefusesItsPassword() async {
        let scheduler = ManualWatchdogScheduler()
        let store = InMemoryAirPlayPasswordStore()
        let device = ap2Device(access: .password)
        store.setPassword("secret", for: device.id)
        let (backend, engine, discovery) = makeBackend(passwordStore: store, watchdogScheduler: scheduler)
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        defer { backend.stop() }
        await connectAP2(backend, engine, discovery, device)
        await pollUntil { self.connectionState(backend, device.id) == .connected }

        engine.pushState(device.outputID, .failed)
        await pollUntil { scheduler.hasPending }
        scheduler.fireAll()
        await pollUntil { backend.test_silenceFallbackActive && !capture.isCapturing }

        engine.addFailures = [device.outputID.rawValue]
        engine.addFailureError = .passwordRequired
        backend.retryOutput(device.id)
        await pollUntil { self.failureCause(backend, device.id) == .authRequired }
        #expect(engine.fedDescriptorList.last?.password == "secret")
        await pollUntil { !backend.test_silenceFallbackActive }
        #expect(!backend.test_silenceFallbackActive)
        #expect(!capture.isCapturing)
        #expect(!scheduler.hasPending)
    }

    /// Dropping the `lastDescriptors` gate from `retryOutput`'s per-app password
    /// arm turns it red: the retype makes the offline speaker available and
    /// replays the route into a bind that cannot succeed.
    @Test func perAppOnlyPasswordSpeakerThatWentOfflineBeforeARetypeStaysUnavailable() async {
        let perApp = workingPerAppCapture(bundleIDs: ["com.foo"])
        let (backend, engine, discovery) = makeBackend(injectedPerAppCapture: perApp)
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:C9", name: "Locked Speaker", access: .password)
        await startAndDiscover(backend, engine, discovery, device)
        engine.addFailures = [device.outputID.rawValue]
        engine.addFailureError = .passwordRequired
        engine.onMirroredAddFailure = { _ in
            await pollUntil {
                self.connectionState(backend, device.id) == .awaitingPassword
                    || self.failureCause(backend, device.id) == .authRequired
            }
        }
        let binds = { engine.streamAddCalls.filter { $0.0 == device.outputID }.count }
        let isAvailable = { backend.devices.first { $0.id == device.id }?.isAvailable }
        // The binding drops as soon as the pushed failure is applied, while the
        // scripted add is still in flight; waiting on the binding alone let the
        // test retype and retry inside one poll gap of `onMirroredAddFailure`,
        // which then never saw the failure and held the add for 120 s.
        let unbound = {
            engine.opsInFlight(for: device.outputID) == 0
                && backend.stateQueue.sync { backend.streamBindings[device.id] == nil }
        }

        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])
        await pollUntil { binds() == 1 }
        await pollUntil { perApp.state(for: "com.foo") == .idle && unbound() }

        await submitAndWait(backend, "wrong", for: device.id)
        backend.retryOutput(device.id)
        await pollUntil { binds() == 2 }
        await pollUntil { isAvailable() == false && unbound() }
        #expect(failureCause(backend, device.id) == .authRequired)

        discovery.fire(.updated(DiscoveredDevice(
            id: device.id, descriptor: device.descriptor, outputID: device.outputID,
            isAirPlay2Supported: true, isAvailable: false, access: .password)))
        await pollUntil { backend.stateQueue.sync { backend.lastDescriptors[device.id] == nil } }

        engine.addFailures = []
        await submitAndWait(backend, "right", for: device.id)
        backend.retryOutput(device.id)
        try? await Task.sleep(nanoseconds: 300_000_000) // real-time-ok: `retryOutput` decides in one `stateQueue` block and kicks nothing for an offline speaker; a wrong kick would be an unstructured Task with no handle to wait on
        #expect(isAvailable() == false)
        #expect(binds() == 2)
        #expect(connectionState(backend, device.id) != .connecting)
    }

    /// A MUTED AirPlay-1 receiver that drops and reconnects must come back TRULY
    /// silent (the −144 dB sentinel), not at the AP1 curve's −30 dB floor.
    /// `connectVolumeSeed`'s muted branch used to push the AP2-only
    /// `Self.engineVolume(0)` = 0.0, which on AP1 maps to an audible ~−30 dB; it now
    /// routes through `engineVolume(forID:)`, so AP1 gets its −1.0 true-mute
    /// sentinel. On an AP2 device both map to 0.0, so this can ONLY be caught on AP1.
    @Test func mutedAirPlay1ReconnectSeedsTrueSilenceSentinelNotTheCurveFloor() async {
        let (backend, engine, discovery) = makeBackend(connectVolume: { 35 })
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap1Device()
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        backend.setOutputSet([device.id])
        await pollUntil { backend.devices.first { $0.id == device.id }?.isSelected == true }
        await pollUntil { engine.volumeCalls.contains { $0.0 == device.outputID } }

        // Mute it, then drop it out of band (the RTSP session died, not a user toggle).
        backend.setMuted(true, for: device.id)
        await pollUntil { backend.devices.first { $0.id == device.id }?.isMuted == true }
        engine.pushState(device.outputID, .failed)
        await pollUntil { backend.devices.first { $0.id == device.id }?.isAvailable == false }

        // Reconnect: the muted-reconnect seed fires.
        let callsBefore = engine.volumeCalls.count
        engine.pushState(device.outputID, .connected)
        await pollUntil { engine.volumeCalls.count > callsBefore }

        let afterReconnect = engine.volumeCalls.dropFirst(callsBefore)
        #expect(afterReconnect.contains { $0.0 == device.outputID && $0.1 == -1.0 },
                       "a muted AP1 reconnect must push the −144 dB true-mute sentinel (−1.0)")
        #expect(!afterReconnect.contains { $0.0 == device.outputID && $0.1 == 0.0 },
                       "...and must NOT push 0.0 — the AP2-only map, audible ~−30 dB on an AP1 receiver")
    }

    /// Regression (live Sonos Move test, 2026-07-17): the vendored C dispatcher
    /// always mirrors an armed `addOutput` completion onto the engine's
    /// device-state stream too (shims/outputs.c's `outputs_cb_deferred_drain`
    /// fires the completion hook, THEN the state hook, for the SAME report), so
    /// an ordinary user-initiated connect reaches BOTH connect-seed sites —
    /// `convergeDevice`'s post-`addOutput` write AND `applyEngineState`'s
    /// `.connected`/`.streaming` branch — not just the out-of-band auto-recovery
    /// case the latter exists for. Before the fix this fired TWO concurrent
    /// `engine.setVolume` calls for the SAME output; the vendored dispatcher's
    /// "one pending callback per device" `outputs_callback_add` contract turns a
    /// second concurrent call into a clobbered/leaked waiter for the first
    /// (`SWIFT TASK CONTINUATION MISUSE`), and in the live test enough of those
    /// piled up that the device eventually disconnected.
    ///
    /// This deterministically reproduces the exact race — the state-stream
    /// mirror of the connect arriving BEFORE `convergeDevice`'s own post-success
    /// write, via the same `onAddOutputBody` interleave technique
    /// `testOutOfBandFailedNotClobberedByAddSuccessWrite` uses above — and
    /// asserts the engine sees at most ONE `setVolume` call for the device, not
    /// two, no matter which of the two add-success sites gets there first.
    @Test func normalConnectDoesNotDoubleSeedEngineVolumeAcrossBothSites() async {
        let (backend, engine, discovery) = makeBackend(connectVolume: { 55 })
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device(id: "AA:BB:CC:DD:EE:24", name: "Double Seed Race")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        // Force the race: the state-stream mirror of THIS SAME connect (what the
        // real dispatcher always sends) lands from inside addOutput's body — i.e.
        // before addOutput returns and before convergeDevice's own post-success
        // `stateQueue.sync` write runs — so `applyEngineState` observes
        // `wasAdded == false` and is a live candidate to seed, exactly like the
        // production race between the op-continuation resume and the state-hook
        // yield.
        engine.onAddOutputBody = { [weak engine] id in
            engine?.pushState(id, .connected)
        }
        // Hold the add open until `applyEngineState` has taken the mirror (it
        // puts the device in `added`), so it runs first.
        engine.onAddOutputHold = { id, _ in
            guard id == device.outputID else { return }
            await pollUntil { backend.stateQueue.sync { backend.added.contains(device.id) } }
        }

        backend.setOutputSet([device.id])
        await pollUntil { backend.devices.first { $0.id == device.id }?.isSelected == true }

        // Every seed push marks the output in flight inside the `stateQueue`
        // block that issues it, so once the converge has released its slot and
        // nothing is in flight, a (wrongly) second push has landed.
        await awaitConvergesSettled(backend)

        let callsForDevice = engine.volumeCalls.filter { $0.0 == device.outputID }
        #expect(callsForDevice.count == 1,
                       "a single connect event must push volume to the engine exactly once, even though both add-success sites raced for it")
        #expect(callsForDevice.first.map { abs($0.1 - 0.55) < 0.001 } ?? false,
                      "the single push must still carry the correct seeded level")
        #expect(backend.devices.first { $0.id == device.id }?.volume == 55,
                       "the model must reflect the seeded level regardless of which site won the race")
    }

    /// Regression (live Move 2 test, 2026-07-17): a device connected, disconnected,
    /// and reconnected MULTIPLE times in one running session must reseed from the
    /// CURRENT connect volume on EVERY reconnect — not just the first. The original
    /// bug: the connect-time seed was de-duped via a hand-maintained `volumeSeeded`
    /// set that had to be cleared at every teardown path; the FIRST reconnect
    /// reseeded, but a SECOND disconnect→reconnect cycle kept the first reconnect's
    /// stale level (the set was still marked "seeded this session"), so the device
    /// came back at the wrong volume. The fix keys the seed on the `added` false→
    /// true edge — the connection ground truth already cleared at every teardown —
    /// so a missed/reordered clear can't silently skip a reseed.
    ///
    /// This drives TWO full disconnect / setting-change / reconnect cycles with the
    /// dispatcher's state-stream mirror ACTIVE (every `addOutput` also yields a
    /// `.connected` on the state stream, exactly as the vendored dispatcher does —
    /// so BOTH add-success seed sites are exercised on every connect), and asserts
    /// each reconnect reflects the CURRENT configured connect volume (scripted via a
    /// mutable box between episodes), on both the model and the wire. It is the
    /// `added`-edge de-dup — not the seed source — that this guards, so it now
    /// drives the connect-volume setting rather than the (no-longer-inherited)
    /// system level.
    @Test func secondReconnectReseedsFromCurrentConnectVolume() async {
        let connectVolume = LockedInt(50)
        let (backend, engine, discovery) = makeBackend(connectVolume: { connectVolume.get() })
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        // Model the vendored dispatcher: every armed addOutput completion is ALSO
        // mirrored onto the device-state stream, so an ordinary connect reaches
        // `applyEngineState`'s add-success branch too (not just convergeDevice's).
        engine.onAddOutputBody = { [weak engine] id in engine?.pushState(id, .connected) }

        let device = ap2Device(id: "AA:BB:CC:DD:EE:2C", name: "Move 2")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        // Drives one connect (setOutputSet ON) at a scripted connect volume and
        // returns once the seed for THIS episode has landed on model + engine.
        func connect(at level: Int) async {
            connectVolume.set(level)
            let baselineVolumeCalls = engine.volumeCalls.count
            backend.setOutputSet([device.id])
            await pollUntil { backend.devices.first { $0.id == device.id }?.isSelected == true }
            // Wait for a NEW push (this episode's seed), not a stale earlier one.
            await pollUntil { engine.volumeCalls.count > baselineVolumeCalls }
        }
        func disconnect() async {
            backend.setOutputSet([])
            await pollUntil { backend.devices.first { $0.id == device.id }?.isSelected == false }
            // Model the dispatcher mirroring the teardown too.
            engine.pushState(device.outputID, .stopped)
            await pollUntil { !netAdded(engine, device.outputID) }
        }

        // Initial connect at 50.
        await connect(at: 50)
        #expect(backend.devices.first { $0.id == device.id }?.volume == 50,
                       "initial connect must seed the current connect volume (50)")

        // Cycle 1: disconnect, raise the connect volume to 75, reconnect.
        await disconnect()
        await connect(at: 75)
        #expect(backend.devices.first { $0.id == device.id }?.volume == 75,
                       "the FIRST reconnect must reseed from the new connect volume (75)")
        #expect(engine.volumeCalls.last.map { $0.0 == device.outputID && abs($0.1 - 0.75) < 0.001 } ?? false,
                      "the first reconnect must push 0.75 to the engine")

        // Cycle 2: disconnect, DROP the connect volume to 25, reconnect. THIS is the
        // exact step that regressed live — the second reconnect kept 75.
        await disconnect()
        await connect(at: 25)
        #expect(backend.devices.first { $0.id == device.id }?.volume == 25,
                       "the SECOND reconnect must ALSO reseed — from 25, not keep the first reconnect's stale 75")
        #expect(engine.volumeCalls.last.map { $0.0 == device.outputID && abs($0.1 - 0.25) < 0.001 } ?? false,
                      "the second reconnect must push 0.25 to the engine, proving the reseed wasn't skipped")
    }

    /// Requirement: a device muted BEFORE it (re)connects must stay effective-0
    /// on the wire — the connect-time seed must never audibly un-mute it — while
    /// its stashed/intended level is updated to track the CURRENT connect volume,
    /// so a later unmute restores to that level rather than whatever the device
    /// happened to hold before it was muted.
    @Test func mutedDeviceStaysEffectiveZeroAfterConnectTimeSeed() async {
        let (backend, engine, discovery) = makeBackend(connectVolume: { 60 })
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device()
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        // Mute BEFORE connecting (e.g. a group-mute applied ahead of selection).
        backend.setMuted(true, for: device.id)
        await pollUntil { backend.devices.first { $0.id == device.id }?.isMuted == true }

        // Now connect.
        backend.setOutputSet([device.id])
        await pollUntil { backend.devices.first { $0.id == device.id }?.isSelected == true }
        await pollUntil { engine.volumeCalls.contains { $0.0 == device.outputID } }

        // (a) The device is not audibly un-muted: the engine must never see the
        // seeded system level (0.60) on the wire for this output, only 0.
        #expect(!(engine.volumeCalls.contains { $0.0 == device.outputID && abs($0.1 - 0.60) < 0.001 }),
                       "a muted device's connect-time seed must never push the unmuted level to the engine")
        #expect(engine.volumeCalls.allSatisfy { $0.0 != device.outputID || $0.1 == 0.0 },
                      "every engine push for a muted device must stay 0")

        // (b) The intended level tracks the CURRENT system level (60) — proven
        // by unmuting and observing the restore. Before the connect-time seed,
        // the pre-mute stash would have been 50 (the device's default), so
        // restoring 60 here proves the seed updated the stash, not left it stale.
        backend.setMuted(false, for: device.id)
        await pollUntil { backend.devices.first { $0.id == device.id }?.isMuted == false }
        #expect(backend.devices.first { $0.id == device.id }?.volume == 60,
                       "unmuting after a connect-time seed must restore the current system level (60), not a stale pre-mute value")
        // Poll for the push, not the model edge: `last` is only the unmute's push
        // once that push has actually landed.
        await pollUntil { engine.volumeCalls.last.map { $0.0 == device.outputID && abs($0.1 - 0.60) < 0.001 } ?? false }
        #expect(engine.volumeCalls.last.map { $0.0 == device.outputID && abs($0.1 - 0.60) < 0.001 } ?? false,
                      "unmute must push the seeded system level (0.60) to the engine")
    }

    /// Mute stashes the pre-mute volume and pushes 0 to the engine; unmute restores
    /// the stashed level and pushes it back (shim pattern).
    @Test func muteStashAndRestore() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device()
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        // Set a known level first.
        backend.setVolume(70, for: device.id)
        await pollUntil { backend.devices.first { $0.id == device.id }?.volume == 70 }

        // Mute: model shows volume 0 + isMuted; engine pushed 0.0.
        backend.setMuted(true, for: device.id)
        await pollUntil {
            let d = backend.devices.first { $0.id == device.id }
            return d?.isMuted == true && d?.volume == 0
        }
        // The model settles BEFORE the engine push lands, so poll for the push
        // itself — asserting straight off the model's edge reads volumeCalls too
        // early and fails only when the machine is busy enough to widen the gap.
        await pollUntil { engine.volumeCalls.contains { $0.0 == device.outputID && $0.1 == 0.0 } }
        #expect(engine.volumeCalls.contains { $0.0 == device.outputID && $0.1 == 0.0 },
                      "mute should push engine volume 0.0")

        // Unmute: restores 70 in the model AND pushes 0.7 to the engine.
        backend.setMuted(false, for: device.id)
        await pollUntil {
            let d = backend.devices.first { $0.id == device.id }
            return d?.isMuted == false && d?.volume == 70
        }
        await pollUntil { engine.volumeCalls.contains { $0.0 == device.outputID && abs($0.1 - 0.7) < 0.001 } }
        #expect(engine.volumeCalls.contains { $0.0 == device.outputID && abs($0.1 - 0.7) < 0.001 },
                      "unmute should restore the stashed level (0.7) to the engine")
    }

    /// A disappeared AP2 device is marked unavailable (kept in the model) and its
    /// descriptor is removed from the engine's discovery.
    @Test func disappearedMarksUnavailableAndRemovesFromEngine() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device()
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        let events = await collect(from: backend) { events in
            events.contains { if case .deviceUpdated(let d) = $0 { return d.id == device.id && !d.isAvailable } else { return false } }
        } after: { discovery.fire(.disappeared(id: device.id, wasAirPlay2Supported: true)) }

        #expect(events.contains { if case .deviceUpdated(let d) = $0 { return d.id == device.id && !d.isAvailable } else { return false } })
        // Still present in the model (not removed).
        #expect(backend.devices.contains { $0.id == device.id })
        // Engine discovery got the removal.
        await pollUntil { engine.discoveryRemovedNames.contains(device.descriptor.name) }
        #expect(engine.discoveryRemovedNames.contains(device.descriptor.name))
    }

    /// Teardown-on-leave keys on REACHABILITY, not the AP2 flag (T7). The
    /// "AP2→AP1 downgrade" scenario the sticky rule now prevents at the discovery
    /// layer is no longer a teardown trigger: a same-id `.updated` that is still
    /// AVAILABLE keeps its live engine session (AP1 is a valid engine target now),
    /// even if it were to report `isAirPlay2Supported == false`. Only an
    /// unavailable update tears the session down — see
    /// `testAP2GoingOfflineStaysAP2Unavailable`.
    @Test func availableUpdateKeepsEngineSession() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let ap2 = ap2Device(id: "AA:BB:CC:DD:EE:07", name: "Flipper")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == ap2.id } else { return false } }
        } after: { discovery.fire(.appeared(ap2)) }

        // Select it so it is a live engine output.
        backend.setOutputSet([ap2.id])
        await pollUntil { engine.addedIDs.contains(ap2.outputID) }
        await pollUntil { backend.stateQueue.sync { backend.added.contains(ap2.id) } }

        // A still-available `.updated` for the same id (whatever the AP2 flag) must
        // NOT tear the session down.
        let stillAvailable = DiscoveredDevice(
            id: ap2.id,
            descriptor: ap2.descriptor,
            outputID: ap2.outputID,
            isAirPlay2Supported: false,
            isAvailable: true)
        discovery.fire(.updated(stillAvailable))

        // A teardown is decided on the caller's thread (it drops the device from
        // `added` there) before its engine call; the update itself lands on
        // `stateQueue`, and anything it kicks shows up as a converge.
        await awaitConvergesSettled(backend)
        #expect(backend.stateQueue.sync { backend.added.contains(ap2.id) },
                "an available `.updated` must leave the session in `added` (T7)")
        #expect(!(engine.removedIDs.contains(ap2.outputID)),
                       "an available `.updated` must NOT removeOutput the live session (T7)")
        #expect(!(engine.discoveryRemovedNames.contains(ap2.descriptor.name)),
                       "an available `.updated` must NOT deregister the engine descriptor (T7)")
        #expect(backend.devices.first { $0.id == ap2.id }?.isAvailable == true,
                       "the device stays available and driven")
    }

    /// THE BUG (live-gated 2026-07-17): a real AP2 device (Sonos Move) powered OFF
    /// loses its `_airplay._tcp` advert while `_raop._tcp` lingers. Discovery now
    /// reports this as an `.updated` with `isAirPlay2Supported == true` (STICKY)
    /// and `isAvailable == false`. The backend must: keep `supportsAirPlay2 == true`
    /// (so the device isn't misreported as AP1-only — `supportsAirPlay2` is now
    /// purely informational, since AP1 rows render live/enabled the same as AP2,
    /// T10), mark the device `isAvailable == false` and deselected, tear down any
    /// live engine session/descriptor, and surface a `.failed` (retry-on-click)
    /// dot — NOT the AP1 `.off` state.
    @Test func aP2GoingOfflineStaysAP2Unavailable() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let ap2 = ap2Device(id: "AA:BB:CC:DD:EE:08", name: "Sonos Move")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == ap2.id } else { return false } }
        } after: { discovery.fire(.appeared(ap2)) }

        // Stream to it (live engine output).
        backend.setOutputSet([ap2.id])
        await pollUntil { engine.addedIDs.contains(ap2.outputID) }

        // Power OFF: airplay advert dropped, raop lingers → sticky-AP2 offline.
        let offline = DiscoveredDevice(
            id: ap2.id,
            descriptor: ap2.descriptor,
            outputID: ap2.outputID,
            isAirPlay2Supported: true,   // STICKY — did NOT downgrade
            isAvailable: false)          // but went offline
        discovery.fire(.updated(offline))

        // Engine session torn down + descriptor deregistered (no leaked RTSP/PTP).
        await pollUntil { engine.removedIDs.contains(ap2.outputID) }
        #expect(engine.removedIDs.contains(ap2.outputID),
                      "an AP2 device going offline must removeOutput the live engine session")
        await pollUntil { engine.discoveryRemovedNames.contains(ap2.descriptor.name) }
        #expect(engine.discoveryRemovedNames.contains(ap2.descriptor.name),
                      "an AP2 device going offline must deregister the engine descriptor")

        // Model: STILL AP2, now unavailable, deselected, resting .failed dot.
        await pollUntil {
            let d = backend.devices.first { $0.id == ap2.id }
            return d?.supportsAirPlay2 == true && d?.isAvailable == false && d?.isSelected == false
        }
        let d = backend.devices.first { $0.id == ap2.id }
        #expect(d?.supportsAirPlay2 == true,
                       "an offline AP2 device MUST stay supportsAirPlay2==true — NOT reclassified AP1-only (the bug)")
        #expect(d?.isAvailable == false, "an offline AP2 device is unavailable")
        #expect(d?.isSelected == false)
        #expect(d?.connectionState == .failed(ConnectionFailure(cause: .vanished)),
                       "an offline AP2 device shows a retry-on-click .vanished dot — it literally stopped advertising — not the AP1 .off state")
    }

    /// An offline AP2 device coming back (airplay advert re-resolves → `.updated`
    /// with `isAvailable == true`) recovers to available AP2 and is re-feedable.
    @Test func aP2OfflineThenBackRecoversAvailable() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let ap2 = ap2Device(id: "AA:BB:CC:DD:EE:09", name: "Sonos")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == ap2.id } else { return false } }
        } after: { discovery.fire(.appeared(ap2)) }

        // Offline.
        discovery.fire(.updated(DiscoveredDevice(
            id: ap2.id, descriptor: ap2.descriptor, outputID: ap2.outputID,
            isAirPlay2Supported: true, isAvailable: false)))
        await pollUntil { backend.devices.first { $0.id == ap2.id }?.isAvailable == false }

        // Back online (available AP2 again).
        discovery.fire(.updated(ap2))   // ap2Device() is available by default
        await pollUntil { backend.devices.first { $0.id == ap2.id }?.isAvailable == true }
        let d = backend.devices.first { $0.id == ap2.id }
        #expect(d?.isAvailable == true, "a returning AP2 device is available again")
        #expect(d?.supportsAirPlay2 == true)
    }

    /// A speaker nobody connected to that keeps going offline, disappearing and
    /// returning must stay `.off`: each `.off → .failed` edge sent a
    /// `connection:failed` and reopened the diagnosis panel (706 from one install).
    /// Turns red if merge's sticky-AirPlay-2 offline branch writes .failed(.vanished)
    /// over a speaker whose connection state is .off.
    @Test func aP2OfflineCycleWithoutASessionStaysOff() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let ap2 = ap2Device(id: "AA:BB:CC:DD:EE:A1", name: "Kitchen")
        let offline = DiscoveredDevice(
            id: ap2.id, descriptor: ap2.descriptor, outputID: ap2.outputID,
            isAirPlay2Supported: true, isAvailable: false)
        func device() -> Device? { backend.devices.first { $0.id == ap2.id } }

        discovery.fire(.appeared(ap2)); drainQueues(backend)
        discovery.fire(.updated(offline)); drainQueues(backend)
        #expect(device()?.isAvailable == false)
        #expect(device()?.isSelected == false)
        #expect(device()?.supportsAirPlay2 == true)
        #expect(device()?.connectionState == .off)

        discovery.fire(.disappeared(id: ap2.id, wasAirPlay2Supported: true)); drainQueues(backend)
        discovery.fire(.appeared(ap2)); drainQueues(backend)
        #expect(device()?.isAvailable == true)
        discovery.fire(.updated(offline)); drainQueues(backend)
        #expect(device()?.isAvailable == false)
        #expect(device()?.connectionState == .off)
    }

    /// Turns red if merge's sticky-AirPlay-2 offline branch stops writing
    /// .failed(.vanished) over any state other than .off, or starts writing it over .off.
    @Test func offlineMergeFailsOnlyASpeakerWithAConnectionInPlay() {
        let (backend, _, _) = makeBackend()
        let discovered = Device(id: "AA:BB:CC:DD:EE:A2", name: "Kitchen", kind: .generic,
                                isAvailable: false, supportsAirPlay2: true)
        let vanished = ConnectionState.failed(ConnectionFailure(cause: .vanished))
        let rows: [(ConnectionState, ConnectionState)] = [
            (.off, .off),
            (.connecting, vanished),
            (.reconnecting, vanished),
            (.connected, vanished),
            (.awaitingPassword, vanished),
            (.failed(ConnectionFailure(cause: .notResponding)), vanished),
        ]
        for (state, expected) in rows {
            let existing = Device(id: discovered.id, name: "Kitchen", kind: .generic,
                                  isAvailable: true, isSelected: true, connectionState: state)
            let merged = backend.merge(existing: existing, discovered: discovered)
            #expect(merged.connectionState == expected, "from \(state)")
            #expect(merged.isAvailable == false)
            #expect(merged.isSelected == false)
        }
    }

    /// Finding 7: selecting an AP2 device immediately after it appears must not
    /// spuriously fail. The fire-and-forget `updateDiscovery` feed may not have
    /// resolved yet, so converge re-feeds the descriptor and awaits it before
    /// addOutput — the device ends up selected/available, never failed.
    @Test func selectImmediatelyAfterAppearDoesNotSpuriouslyFail() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device(id: "AA:BB:CC:DD:EE:08", name: "Quick")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        // Select right away — converge must feed the engine before addOutput.
        backend.setOutputSet([device.id])
        await pollUntil {
            let d = backend.devices.first { $0.id == device.id }
            return d?.isSelected == true && d?.isAvailable == true
        }
        let d = backend.devices.first { $0.id == device.id }
        #expect(d?.isSelected == true, "a quickly-selected fresh AP2 device must not be surfaced failed (finding 7)")
        #expect(d?.isAvailable == true)
        #expect(engine.addedIDs.contains(device.outputID))
        // The descriptor was fed to the engine (converge re-feeds before addOutput).
        #expect(engine.fedIDs.contains(device.outputID))
    }

    // MARK: Toggle-spam converge race (2026-07-17 gated session)

    /// Rapid enable/disable spam on one device — N fast toggle flips racing slow op
    /// completions — must (a) never run overlapping add/removeOutput for the same
    /// device (at most one op in flight), (b) coalesce to the LATEST desired state
    /// (intermediate flips dropped), and (c) leave the engine holding the device
    /// IFF the final toggle was ON (no zombie session, no wedge).
    @Test func toggleSpamCoalescesToLatestNoOverlap() async {
        let (backend, engine, discovery) = makeBackend()
        let gate = HoldPoint()
        engine.opGate = gate // ops stay in flight until every flip has been issued
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device(id: "AA:BB:CC:DD:EE:11", name: "Spam Target")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        // Spam 12 alternating flips with no waits between: on,off,on,off,…,on.
        // Final desired = ON (even count of "off"s ⇒ last op is on).
        let flips = 12
        for i in 0..<flips {
            let on = (i % 2 == 0)
            backend.setOutputSet(on ? [device.id] : [])
        }
        // Final flip explicitly ON so the settled state is deterministic.
        backend.setOutputSet([device.id])
        gate.open()

        // Let all ops drain.
        await pollUntil {
            let d = backend.devices.first { $0.id == device.id }
            return d?.isSelected == true && engine.addedIDs.contains(device.outputID)
        }

        // (a) never overlapped ops for the one device.
        #expect(engine.maxConcurrent <= 1,
                                 "at most one add/removeOutput may be in flight per device (root cause 1)")

        // (b) coalesced: far fewer engine ops than the ~13 flips issued (intermediate
        // flips dropped, not one op per flip).
        let totalOps = engine.addedIDs.count + engine.removedIDs.count
        #expect(totalOps < flips,
                          "rapid flips must coalesce, not issue one engine op per flip (got \(totalOps))")

        // (c) final engine state == final toggle state (ON): the engine holds it.
        let d = backend.devices.first { $0.id == device.id }
        #expect(d?.isSelected == true, "final desired ON ⇒ device selected, no wedge")
        #expect(d?.isAvailable == true)
        #expect(engine.addedIDs.contains(device.outputID),
                      "engine holds the device iff final state is on (no zombie)")
    }

    /// The mirror case: spam ending OFF must leave the engine NOT holding the device
    /// (a removeOutput reached it) — no zombie session that keeps streaming while the
    /// UI shows it off.
    @Test func toggleSpamEndingOffTearsDownSession() async {
        let (backend, engine, discovery) = makeBackend()
        let gate = HoldPoint()
        engine.opGate = gate // ops stay in flight until every flip has been issued
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device(id: "AA:BB:CC:DD:EE:12", name: "End Off")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        for i in 0..<10 { backend.setOutputSet((i % 2 == 0) ? [device.id] : []) }
        backend.setOutputSet([]) // final: OFF
        gate.open()

        // Settled: deselected AND every add was matched by a remove (net not added).
        await pollUntil {
            backend.devices.first { $0.id == device.id }?.isSelected == false
                && netAdded(engine, device.outputID) == false
        }

        #expect(engine.maxConcurrent <= 1)
        #expect(!(netAdded(engine, device.outputID)),
                       "spam ending OFF must not leave a live engine session (no zombie)")
        #expect(backend.devices.first { $0.id == device.id }?.isSelected == false)
    }

    /// Root cause 2: repeatedly toggling a device with an UNCHANGED descriptor must
    /// not re-feed the engine's discovery per toggle — the duplicate "Adding AirPlay
    /// device" storm. After a fresh appear + several on/off cycles, updateDiscovery
    /// for that id was called at most once (the initial discovery feed).
    @Test func noDiscoveryRefeedForUnchangedDescriptor() async {
        let (backend, engine, discovery) = makeBackend()
        let gate = HoldPoint()
        engine.opGate = gate // ops stay in flight until every toggle has been issued
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device(id: "AA:BB:CC:DD:EE:13", name: "No Refeed")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        // Wait for the initial discovery-driven feed to land.
        await pollUntil { engine.feedCount(for: device.outputID) >= 1 }

        // Several on/off cycles with the SAME descriptor (no discovery updates).
        for i in 0..<8 { backend.setOutputSet((i % 2 == 0) ? [device.id] : []) }
        backend.setOutputSet([device.id])
        gate.open()

        await pollUntil {
            backend.devices.first { $0.id == device.id }?.isSelected == true
        }
        // A re-feed happens inside a converge, before its add.
        await awaitConvergesSettled(backend)

        #expect(engine.feedCount(for: device.outputID) <= 1,
                                 "an unchanged descriptor must NOT be re-fed per toggle (root cause 2), got \(engine.feedCount(for: device.outputID))")
    }

    /// Root cause 4 + 5: a device whose add fails (engine NACKs SETPEERS under a
    /// session storm) is marked unavailable and PARKED (converge stops issuing
    /// sessions), but must be RECOVERABLE — "Try again" (`retryOutput`) clears
    /// the park for that id and the retry succeeds. (The discovery re-resolve in
    /// between no longer clears the park by itself — same descriptor, so it's
    /// not evidence of recovery under the 2026-08-06 storm fix — but it must not
    /// WEDGE anything either.)
    @Test func setPeersFailureRecoversNotWedged() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device(id: "AA:BB:CC:DD:EE:14", name: "NACKer")
        engine.addFailures = [device.outputID.rawValue]  // first add throws (SETPEERS negative)
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        // Select it: the add fails, device goes unavailable + deselected (wedged look).
        backend.setOutputSet([device.id])
        await pollUntil {
            let d = backend.devices.first { $0.id == device.id }
            return d?.isAvailable == false && d?.isSelected == false
        }
        #expect(backend.devices.first { $0.id == device.id }?.isAvailable == false)

        // RECOVERY: the receiver settles; discovery re-resolves it (same
        // descriptor — availability comes back, the park deliberately does NOT),
        // and the engine now accepts the add.
        engine.addFailures = []
        discovery.fire(.updated(device))
        await pollUntil {
            backend.devices.first { $0.id == device.id }?.isAvailable == true
        }

        // "Try again" now succeeds — the device is not permanently wedged.
        backend.retryOutput(device.id)
        await pollUntil {
            let d = backend.devices.first { $0.id == device.id }
            return d?.isSelected == true && d?.isAvailable == true
        }
        let d = backend.devices.first { $0.id == device.id }
        #expect(d?.isSelected == true, "a NACKed device must be re-enableable after recovery (root cause 4)")
        #expect(d?.isAvailable == true)
        #expect(engine.addedIDs.contains(device.outputID))
    }

    // MARK: Retry-storm damping (2026-08-06 — parked `.failed` devices)

    /// Storm fix, routing-traffic arm: with a device parked `.failed` and still
    /// desired (R12 keeps intent), a membership-NEUTRAL `setOutputSet` — the
    /// exact same set re-issued, which is what a This-Mac toggle, a Main-Out
    /// re-pick, or any unrelated selection change produces — must NOT un-park
    /// or re-kick it: no new engine attempt, no `.connecting` churn. Pre-fix,
    /// the blanket park-clear plus `isRetryOfFailed` turned every such call
    /// into a zero-backoff retry of every parked id (telemetry: 69 identical
    /// `set_output_set added:[] removed:[]` calls in one storm session).
    @Test func membershipNeutralSetOutputSetDoesNotRetryParkedDevice() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)
        let device = ap2Device(id: "AA:BB:CC:DD:EE:60", name: "Parked Speaker")
        let attempts = await parkDevice(backend, engine, discovery, device)

        backend.setOutputSet([device.id])   // membership-neutral: added:[] removed:[]
        // A re-kick would claim a converge slot inside `setOutputSet` itself, so
        // once every converge has finished, any wrong attempt has reached the engine.
        await awaitConvergesSettled(backend)

        #expect(engine.addedIDs.filter { $0 == device.outputID }.count == attempts,
                "a membership-neutral setOutputSet must not re-kick a parked .failed device")
        #expect(isFailedNow(backend, device.id),
                "…and must not strobe its resting .failed through .connecting")
    }

    /// Storm fix, discovery arm: a Bonjour re-resolve of the IDENTICAL
    /// descriptor — a dead-but-still-announcing receiver, re-announced — is not
    /// evidence of recovery and must leave the park (and the engine) alone.
    /// Pre-fix, `addOrUpdate` cleared the gate unconditionally (STABILITY(C7),
    /// "no backoff") and re-kicked every still-desired id per re-announce.
    @Test func sameDescriptorReResolveDoesNotRetryParkedDevice() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)
        let device = ap2Device(id: "AA:BB:CC:DD:EE:61", name: "Announcing Corpse")
        let attempts = await parkDevice(backend, engine, discovery, device)

        discovery.fire(.updated(device))    // same descriptor, isAvailable == true
        // The update lands in one `stateQueue` block, which claims a converge
        // slot for any re-kick, so once every converge has finished, a wrong
        // attempt has reached the engine.
        await awaitConvergesSettled(backend)

        #expect(engine.addedIDs.filter { $0 == device.outputID }.count == attempts,
                "a same-descriptor re-resolve must not re-kick a parked .failed device")
        #expect(isFailedNow(backend, device.id), "the resting .failed survives the re-announce")
    }

    /// The load-bearing auto-reconnect (R12) survives the damping: a re-resolve
    /// announcing a CHANGED descriptor (the receiver restarted / moved — here a
    /// new port) IS evidence the device came back, so the park clears and the
    /// still-desired id reconnects with no user action.
    @Test func changedDescriptorReResolveAutoReconnectsParkedDevice() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)
        let device = ap2Device(id: "AA:BB:CC:DD:EE:62", name: "Restarted Speaker")
        _ = await parkDevice(backend, engine, discovery, device)

        engine.addFailures = []
        let restarted = DiscoveredDevice(
            id: device.id,
            descriptor: DeviceDescriptor(
                name: device.descriptor.name, address: device.descriptor.address,
                family: .ipv4, port: device.descriptor.port + 1,
                txtRecord: device.descriptor.txtRecord),
            outputID: device.outputID, isAirPlay2Supported: true)
        discovery.fire(.updated(restarted))

        await pollUntil {
            backend.devices.first { $0.id == device.id }?.connectionState == .connected
        }
        #expect(backend.devices.first { $0.id == device.id }?.connectionState == .connected,
                "a changed-descriptor re-resolve auto-reconnects a still-desired parked device")
    }

    /// The other load-bearing recovery arm: a parked device that DISAPPEARS
    /// entirely and later re-appears — even with the identical descriptor —
    /// auto-reconnects, because the disappear ended the failure episode
    /// (`markDisappeared` drops the park along with the `.failed` state).
    @Test func reappearAfterDisappearAutoReconnectsParkedDevice() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)
        let device = ap2Device(id: "AA:BB:CC:DD:EE:63", name: "Round Tripper")
        _ = await parkDevice(backend, engine, discovery, device)

        _ = await collect(from: backend) { events in
            events.contains {
                if case .deviceUpdated(let d) = $0 { return d.id == device.id && d.connectionState == .off }
                else { return false }
            }
        } after: { discovery.fire(.disappeared(id: device.id, wasAirPlay2Supported: true)) }

        engine.addFailures = []
        discovery.fire(.appeared(device))   // identical descriptor
        await pollUntil {
            backend.devices.first { $0.id == device.id }?.connectionState == .connected
        }
        #expect(backend.devices.first { $0.id == device.id }?.connectionState == .connected,
                "drop-off-and-return auto-reconnects a still-desired device (episode ended at disappear)")
    }

    // MARK: State-stream vs converge ordering (2026-07-17 findings)

    /// High finding: a stale `.streaming`/`.connected` state event that arrives AFTER
    /// a successful OFF converge must NOT re-wedge the device ON. The real engine
    /// yields the good transition on the state stream behind the op completion (STATE
    /// STREAM contract), so an OFF that lands before the queued `.streaming` is
    /// processed could otherwise leave the device selected+available+metering with
    /// desiredOn=false and no converge scheduled — a session shown on while the user
    /// turned it off. The state-stream event must reconcile against `desiredOn`.
    @Test func staleStreamingAfterOffDoesNotReWedge() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device(id: "AA:BB:CC:DD:EE:21", name: "Stale Streamer")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }
        let marker = await discoverMarker(backend, discovery)

        // Turn it ON: converge issues addOutput; it succeeds and the device selects.
        backend.setOutputSet([device.id])
        await pollUntil {
            let d = backend.devices.first { $0.id == device.id }
            return d?.isSelected == true && engine.addedIDs.contains(device.outputID)
        }

        // Turn it OFF: converge issues removeOutput; it succeeds and the device
        // deselects. desiredOn[id] is now false and no loop is scheduled.
        backend.setOutputSet([])
        await pollUntil {
            let d = backend.devices.first { $0.id == device.id }
            return d?.isSelected == false && engine.removedIDs.contains(device.outputID)
        }

        // The real engine now yields the queued `.streaming` from the ON op (which
        // resolved behind the op completion). It is STALE — the user turned the
        // device off. It must NOT re-select / re-mark-available the device.
        engine.pushState(device.outputID, .streaming)
        // State reports are applied in order, so once the marker's has been,
        // the stale one has been (mis)handled too.
        await awaitStateReportsApplied(backend, engine, marker: marker)
        await awaitConvergesSettled(backend)

        let d = backend.devices.first { $0.id == device.id }
        #expect(d?.isSelected == false,
                       "a stale .streaming after a successful OFF must not re-select the device")
        // And no phantom re-add of the engine session: removes >= adds (net off).
        #expect(!(netAdded(engine, device.outputID)),
                       "a stale .streaming must not leave a live engine session the user turned off")
    }

    /// High finding, in-flight variant: a stale `.streaming` arrives while the device
    /// is STILL in `added` (the OFF converge hasn't torn it down yet, e.g. the good
    /// transition raced ahead) and desiredOn is false. The state-stream handler must
    /// re-kick converge so the stale session is torn down, not leave it selected.
    @Test func staleStreamingWhileAddedReKicksTeardown() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device(id: "AA:BB:CC:DD:EE:22", name: "InFlight Stale")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        // ON, let it fully settle (added contains id, selected).
        backend.setOutputSet([device.id])
        await pollUntil {
            let d = backend.devices.first { $0.id == device.id }
            return d?.isSelected == true && engine.addedIDs.contains(device.outputID)
        }

        // Turn OFF but push the stale .streaming immediately, BEFORE the (slow)
        // removeOutput completes. At this instant desiredOn=false and the device is
        // still in `added`. The handler must re-kick converge to tear it down rather
        // than re-selecting it.
        // The OFF converge's removeOutput waits at the gate, so the stale
        // `.streaming` is pushed while it is provably still in flight.
        let gate = HoldPoint()
        engine.opGate = gate
        backend.setOutputSet([])
        await pollUntil { gate.entered }
        engine.pushState(device.outputID, .streaming)
        gate.open()

        // Eventually the device is off and the engine holds no session.
        await pollUntil {
            let d = backend.devices.first { $0.id == device.id }
            return d?.isSelected == false && !netAdded(engine, device.outputID)
        }
        #expect(backend.devices.first { $0.id == device.id }?.isSelected == false,
                       "a stale .streaming with desiredOn=false must converge OFF, not re-wedge ON")
        #expect(!(netAdded(engine, device.outputID)))
        #expect(engine.maxConcurrent <= 1,
                                 "the re-kick must not overlap ops for the same device")
    }

    /// Medium finding: an out-of-band `.failed` that lands between addOutput returning
    /// and its post-success write must not be clobbered. The post-write must respect
    /// the interim failure park instead of force-selecting a dead session — otherwise
    /// the device shows selected+available while the engine session actually failed,
    /// with no scheduled recovery.
    @Test func outOfBandFailedNotClobberedByAddSuccessWrite() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device(id: "AA:BB:CC:DD:EE:23", name: "Racey Fail")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        // Deterministically reproduce the interleave: inject the out-of-band `.failed`
        // from INSIDE addOutput's body (after the add is recorded, before it returns),
        // then block briefly so the state-stream consumer runs `applyEngineState` and
        // sets the failure park BEFORE addOutput returns and NativeBackend's
        // post-success write executes. The post-write must respect that park.
        engine.onAddOutputBody = { [weak engine] id in
            engine?.pushState(id, .failed)
        }
        // Hold the add open until `applyEngineState` has parked the id (it marks
        // the device unavailable), so the park lands first.
        engine.onAddOutputHold = { id, _ in
            guard id == device.outputID else { return }
            await pollUntil { backend.devices.first { $0.id == device.id }?.isAvailable == false }
        }

        backend.setOutputSet([device.id])

        // Let everything settle: the post-write should have deferred to the park.
        await awaitConvergesSettled(backend)

        let d = backend.devices.first { $0.id == device.id }
        #expect(d?.isAvailable == false,
                       "an interim .failed must not be clobbered by the add-success write")
        #expect(d?.isSelected == false,
                       "a failed session must not be shown selected")
    }

    // MARK: connectionState wiring (T2 state machine semantics)

    /// add → connecting → connected: `setOutputSet` flips the id ON, which must go
    /// `.connecting` immediately (before the engine op resolves), then `.connected`
    /// once `addOutput` succeeds and the post-success write lands.
    @Test func connectionStateAddGoesConnectingThenConnected() async {
        let (backend, engine, discovery) = makeBackend()
        let gate = HoldPoint()
        engine.opGate = gate // the add stays in flight until the connecting frame is seen
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device(id: "AA:BB:CC:DD:EE:30", name: "State Machine")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }
        #expect(backend.devices.first { $0.id == device.id }?.connectionState == .off)

        let events = await collect(from: backend) { events in
            events.contains {
                if case .deviceUpdated(let d) = $0 { return d.id == device.id && d.connectionState == .connecting }
                else { return false }
            }
        } after: { backend.setOutputSet([device.id]) }
        #expect(events.contains {
            if case .deviceUpdated(let d) = $0 { return d.id == device.id && d.connectionState == .connecting }
            else { return false }
        }, "a newly-desired-on device must go .connecting immediately, before the op resolves")
        gate.open()

        await pollUntil {
            backend.devices.first { $0.id == device.id }?.connectionState == .connected
        }
        let final = backend.devices.first { $0.id == device.id }
        #expect(final?.connectionState == .connected, "a successful addOutput must land .connected")
        #expect(final?.isSelected == true)
    }

    /// NACK → failed: an `addOutput` throw (engine NACK) must land `.failed`, not
    /// just `isAvailable = false` — the status dot must light up amber.
    @Test func connectionStateAddFailureGoesFailed() async {
        let (backend, engine, discovery) = makeBackend()
        let device = ap2Device(id: "AA:BB:CC:DD:EE:31", name: "NACKer")
        engine.addFailures = [device.outputID.rawValue]
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        backend.setOutputSet([device.id])
        await pollUntil {
            let d = backend.devices.first { $0.id == device.id }
            if case .failed = d?.connectionState { return true }
            return false
        }
        let d = backend.devices.first { $0.id == device.id }
        guard case .failed(let failure) = d?.connectionState else {
            Issue.record("expected .failed after a NACKed addOutput, got \(String(describing: d?.connectionState))")
            return
        }
        #expect(failure.cause == .unknown,
                "a bare session failure carries no evidence for a specific cause — guessing one would be worse than vague")
        #expect(failure.detail != nil, "the engine's raw error backs Copy Details")
        #expect(d?.isAvailable == false)
        #expect(d?.isSelected == false)
    }

    /// A timed-out connect op says so: the engine's `opTimedOut` is exactly
    /// `.timedOut`'s copy ("the connection attempt didn't complete"), so it must
    /// not flatten to "failed for an unknown reason".
    @Test func connectionStateAddTimeoutMapsToTimedOut() async {
        let (backend, engine, discovery) = makeBackend()
        let device = ap2Device(id: "AA:BB:CC:DD:EE:3A", name: "Slowpoke")
        engine.addFailures = [device.outputID.rawValue]
        engine.addFailureError = .opTimedOut
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        backend.setOutputSet([device.id])
        await pollUntil {
            if case .failed = backend.devices.first(where: { $0.id == device.id })?.connectionState { return true }
            return false
        }
        guard case .failed(let failure) = backend.devices.first(where: { $0.id == device.id })?.connectionState else {
            Issue.record("expected .failed after a timed-out addOutput")
            return
        }
        #expect(failure.cause == .timedOut, "an op whose completion never arrived IS the timed-out story")
        #expect(failure.detail != nil, "the engine's raw error backs Copy Details")
    }

    /// A LIVE session dying out-of-band is "was connected, silently dropped" —
    /// the one shape the engine's own state stream can prove, and a materially
    /// more useful sentence than the unknown-reason fallback.
    @Test func connectionStateLiveSessionDeathMapsToDroppedMidStream() async {
        let (backend, engine, discovery) = makeBackend()
        let device = ap2Device(id: "AA:BB:CC:DD:EE:3B", name: "Dropper")
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        backend.setOutputSet([device.id])
        await pollUntil {
            backend.devices.first { $0.id == device.id }?.connectionState == .connected
        }

        engine.pushState(device.outputID, .failed)
        await pollUntil {
            if case .failed = backend.devices.first(where: { $0.id == device.id })?.connectionState { return true }
            return false
        }
        guard case .failed(let failure) = backend.devices.first(where: { $0.id == device.id })?.connectionState else {
            Issue.record("expected .failed after the engine reported the live session dead")
            return
        }
        #expect(failure.cause == .droppedMidStream,
                "a device that WAS streaming when the engine reported .failed dropped mid-stream")
        #expect(failure.detail != nil, "the engine state backs Copy Details")
    }

    /// Recovery clears to connecting/connected: after a NACK parks the device
    /// `.failed`, "Try again" (`retryOutput`) clears the park (root cause 4) and
    /// retries — the connection dot must follow through
    /// `.failed → .connecting → .connected`, not stay stuck amber.
    @Test func connectionStateRecoveryClearsFailedThenReconnects() async {
        let (backend, engine, discovery) = makeBackend()
        let device = ap2Device(id: "AA:BB:CC:DD:EE:32", name: "Recoverer")
        engine.addFailures = [device.outputID.rawValue]
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        backend.setOutputSet([device.id])
        await pollUntil {
            if case .failed = backend.devices.first(where: { $0.id == device.id })?.connectionState { return true }
            return false
        }

        // The receiver settles; discovery re-resolves it (same descriptor — the
        // park deliberately survives, storm fix 2026-08-06). This is not a
        // retry, so the dot must NOT jump to .connecting on its own here — it
        // stays .failed (sticky) until the user acts.
        engine.addFailures = []
        discovery.fire(.updated(device))
        await pollUntil { backend.devices.first { $0.id == device.id }?.isAvailable == true }
        #expect({ if case .failed = backend.devices.first(where: { $0.id == device.id })?.connectionState { return true }; return false }(),
                "a same-descriptor re-resolve is not a retry — the resting .failed dot survives it")

        // "Try again": the dot must move .failed → .connecting → .connected.
        backend.retryOutput(device.id)
        await pollUntil {
            backend.devices.first { $0.id == device.id }?.connectionState == .connected
        }
        let d = backend.devices.first { $0.id == device.id }
        #expect(d?.connectionState == .connected, "a retry after recovery must reach .connected")
        #expect(d?.isSelected == true)
    }

    /// toggle-off → off: deselecting a connected device must clear the dot back to
    /// `.off` (NativeBackend has no sticky-failed-survives-deselect behavior — its
    /// failure park is unconditionally cleared on any toggle, so the connection dot
    /// mirrors that and does not stay amber after the user turns the device off).
    @Test func connectionStateToggleOffGoesOff() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device(id: "AA:BB:CC:DD:EE:33", name: "Toggle Off")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        backend.setOutputSet([device.id])
        await pollUntil {
            backend.devices.first { $0.id == device.id }?.connectionState == .connected
        }

        backend.setOutputSet([])
        // The dot goes .off eagerly (synchronously, ahead of the removeOutput op
        // resolving) — wait for isSelected to catch up too so the assertion below
        // isn't racing the in-flight removal.
        await pollUntil {
            let d = backend.devices.first { $0.id == device.id }
            return d?.connectionState == .off && d?.isSelected == false
        }
        let d = backend.devices.first { $0.id == device.id }
        #expect(d?.connectionState == .off)
        #expect(d?.isSelected == false)
    }

    /// An AP1 device rides the SAME connection-state hooks as AP2 now (T7): it rests
    /// `.off` until selected, goes `.connecting` immediately on select, and settles
    /// `.connected` once the engine confirms the add.
    @Test func connectionStateAP1DrivesLikeAP2() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let ap1 = ap1Device()
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == ap1.id } else { return false } }
        } after: { discovery.fire(.appeared(ap1)) }
        #expect(backend.devices.first { $0.id == ap1.id }?.connectionState == .off,
                       "an unselected AP1 device rests .off")

        backend.setOutputSet([ap1.id])
        await pollUntil {
            let d = backend.devices.first { $0.id == ap1.id }
            return d?.connectionState == .connected && engine.addedIDs.contains(ap1.outputID)
        }
        let d = backend.devices.first { $0.id == ap1.id }
        #expect(d?.connectionState == .connected, "a selected AP1 device converges to .connected (T7)")
        #expect(engine.addedIDs.contains(ap1.outputID))
    }

    // MARK: Capture gate
    //
    // The tap is `.mutedWhenTapped` — while it runs, the Mac's own speakers are
    // SILENT. `start()` used to run it unconditionally, so the default
    // out-of-the-box state (passthrough: no AirPlay outputs selected) muted system
    // audio and sent the capture nowhere: total silence. Capture must run IF AND
    // ONLY IF at least one real receiver output (AP1 or AP2) is selected.

    /// THE BUG: passthrough (the default launch state — `start()` with no
    /// selection, and the empty `setOutputSet` GroupController.applyRouting sends
    /// when Selected Devices == {local Mac}) must NEVER run the tap.
    @Test func passthroughNeverStartsCapture() async {
        let (backend, engine, _) = makeBackend()
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        // start() alone: nothing selected yet. Its engine task wires the capture
        // callbacks last, so once they are in place and both queues have
        // drained, any tap start it made has landed.
        await pollUntil { capture.onDeviceRateRebuild != nil }
        drainQueues(backend)
        #expect(capture.ops == [], "start() must not run the tap — nothing is selected, so it would mute the Mac and send audio nowhere")

        // ...and the empty set GroupController sends for {local Mac} passthrough.
        backend.setOutputSet([])
        drainQueues(backend)
        #expect(capture.ops == [], "passthrough (empty output set) must not run the tap")
        #expect(!(capture.isCapturing))
    }

    /// CAST-SYNC: with no Cast device anywhere in the selection the backend
    /// must never install an AirPlay pre-delay — the timeline stays inert, so
    /// the engine keeps receiving the capture feed the instant it is captured.
    /// Driven across every AirPlay-side composition that ships today (the
    /// Bluetooth ones are pinned in `NativeBackendBTSelectionTests`).
    @Test func noCastSelectionNeverHoldsTheAirPlayFeedBack() async {
        let (backend, engine, discovery) = makeBackend()
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device(id: "AA:BB:CC:DD:EE:5C", name: "Pre-delay Speaker")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }
        await pollUntil { backend.devices.contains { $0.isLocalDevice } }

        // AirPlay only, then AirPlay + the Mac's own speakers, then Mac only,
        // then nothing — the whole no-Cast half of the reduction table.
        backend.setOutputSet([device.id])
        await pollUntil { capture.isCapturing }
        // The pre-delay is published from `stateQueue` onto `captureControlQueue`.
        backend.setOutputSet([device.id, NativeBackend.localDeviceID])
        drainQueues(backend)
        backend.setOutputSet([NativeBackend.localDeviceID])
        drainQueues(backend)
        backend.setOutputSet([])
        await pollUntil { !capture.isCapturing }

        #expect(capture.preDelayMs.allSatisfy { $0 == 0 },
            "no Cast device selected ⇒ no AirPlay pre-delay is ever asked for, got \(capture.preDelayMs)")
    }

    /// Selecting a real AP2 output starts capture; deselecting stops it.
    @Test func captureStartsOnAP2SelectionAndStopsOnDeselect() async {
        let (backend, engine, discovery) = makeBackend()
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device(id: "AA:BB:CC:DD:EE:40", name: "Gate Speaker")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }
        #expect(!(capture.isCapturing), "discovery alone must not start capture")

        backend.setOutputSet([device.id])
        await pollUntil { capture.isCapturing }
        #expect(capture.isCapturing, "a selected AP2 output must start capture")

        backend.setOutputSet([])
        await pollUntil { !capture.isCapturing }
        #expect(!(capture.isCapturing), "deselecting the last AP2 output must stop capture (unmuting the Mac)")
        #expect(capture.ops == ["start", "stop"], "no redundant ops — the gate dedups against its own last decision")
    }

    /// The gate keys on ids that could actually be streamed to. The local Mac device
    /// (`isLocalDevice`, no engine handle) and an id we've never discovered may NOT
    /// start the tap — selecting either would mute the Mac with the audio going
    /// nowhere, which is the original bug wearing a different hat. (An AP1 receiver
    /// IS streamable now and DOES start the tap — see `testCaptureStartsOnAP1Selection`.)
    @Test func nonStreamableSelectionNeverStartsCapture() async {
        let (backend, engine, _) = makeBackend()
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        // The local device + an id we've never discovered — neither is a real output.
        backend.setOutputSet([NativeBackend.localDeviceID, "AA:BB:CC:DD:EE:FF"])
        // The gate decides inside `setOutputSet` and runs on `captureControlQueue`.
        drainQueues(backend)
        #expect(capture.ops == [], "only a real, discovered receiver may start capture")
    }

    /// Selecting an AP1 receiver starts capture (mutes the Mac) just like an AP2
    /// one — it is a real engine output now (T7).
    @Test func captureStartsOnAP1Selection() async {
        let (backend, engine, discovery) = makeBackend()
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let ap1 = ap1Device(id: "AA:BB:CC:DD:EE:41")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == ap1.id } else { return false } }
        } after: { discovery.fire(.appeared(ap1)) }
        #expect(!(capture.isCapturing), "discovery alone must not start capture")

        backend.setOutputSet([ap1.id])
        await pollUntil { capture.isCapturing }
        #expect(capture.isCapturing, "a selected AP1 output must start capture (T7)")

        backend.setOutputSet([])
        await pollUntil { !capture.isCapturing }
        #expect(!(capture.isCapturing), "deselecting the last AP1 output stops capture (unmuting the Mac)")
    }

    /// Toggle spam: the gate's start/stop calls must replay in the order
    /// `stateQueue` decided them (no stale start landing after a stop and re-muting
    /// the Mac), and settle on the LAST intent.
    @Test func captureGateToggleSpamSettlesOnLastIntent() async {
        let (backend, engine, discovery) = makeBackend()
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        let gate = HoldPoint()
        engine.opGate = gate // ops stay in flight until every flip has been issued
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device(id: "AA:BB:CC:DD:EE:42", name: "Spam Target")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        for _ in 0..<10 {
            backend.setOutputSet([device.id])
            backend.setOutputSet([])
        }
        backend.setOutputSet([device.id])   // last intent: ON
        gate.open()

        await pollUntil { capture.isCapturing }
        #expect(capture.isCapturing, "capture must settle ON — the last intent selected an AP2 output")
        // Strictly alternating: the gate never issues start-after-start or
        // stop-after-stop, so the sequence is exactly the decision sequence.
        #expect(capture.ops.first == "start")
        for (i, op) in capture.ops.enumerated() {
            #expect(op == (i.isMultiple(of: 2) ? "start" : "stop"), "capture ops must alternate, in decision order")
        }
    }

    /// `stop()` must leave the tap stopped — the Mac must never stay muted after
    /// the backend is torn down, even if a start was still queued behind it.
    @Test func stopStopsCapture() async {
        let (backend, engine, discovery) = makeBackend()
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start()
        await waitUntilStarted(engine)

        let device = ap2Device(id: "AA:BB:CC:DD:EE:43", name: "Teardown")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        backend.setOutputSet([device.id])
        backend.stop()
        // An op log that is still EMPTY satisfies `!capture.isCapturing`, so a
        // wait on that returns before the queued start has even landed.
        await pollUntil { capture.ops.last == "stop" }
        #expect(!(capture.isCapturing), "stop() must leave the tap stopped, whichever way it raced the queued start")
        #expect(capture.ops.last == "stop")
    }

    /// `applyStartBuffer` flaps `desiredOn` internally (remove-all → set → re-add)
    /// but never touches `expectedSelected` — so it must NOT stop/restart capture.
    /// A tap bounce here would drop audio and briefly unmute the Mac mid-apply.
    @Test func applyStartBufferDoesNotBounceCapture() async {
        let (backend, engine, discovery) = makeBackend()
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device(id: "AA:BB:CC:DD:EE:44", name: "Buffer Apply")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        backend.setOutputSet([device.id])
        await pollUntil { capture.isCapturing }

        await backend.applyStartBuffer(ms: 1500)
        #expect(capture.ops == ["start"], "applyStartBuffer must not bounce the tap — it re-adds outputs, it doesn't change the selection")
        #expect(capture.isCapturing)
    }

    /// T-GATE: `NativeBackend.setMeteringActive` forwards to the capture
    /// coordinator, and a level fired while inactive must never reach the
    /// backend's event stream — the whole point of the gate is that the RMS
    /// work stays switched off (here: the fake never even calls `onLevel`) while
    /// the popover is closed.
    @Test func noLevelEmittedWhileMeteringInactive() async {
        let levelClock = ManualDelayClock()
        let (backend, engine, discovery) = makeBackend(levelDelayClock: levelClock.queueHoppingClock)
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device(id: "AA:BB:CC:DD:EE:55", name: "Gate Test")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        backend.setOutputSet([device.id])
        await pollUntil { capture.isCapturing }

        // Default state: metering inactive until explicitly turned on.
        #expect(!(capture.meteringActive), "metering must default to inactive")
        capture.fireLevelIfActive(0.5)

        let (recorder, collector) = recordEvents(backend)
        capture.fireLevelIfActive(0.5)   // still inactive — must be a no-op
        // Run the meter's drain by hand, then flush: a level it emitted is recorded.
        levelClock.fireAll()
        await recorder.flush(backend)
        #expect(!(recorder.events.contains { if case .level = $0 { return true } else { return false } }),
                        "no .level may be emitted while metering is inactive")

        // Flip it on: NativeBackend must forward to the coordinator.
        (backend as MeteringControlling).setMeteringActive(true)
        await pollUntil { capture.meteringActive }
        #expect(capture.meteringActive, "setMeteringActive(true) must reach the coordinator")
        capture.fireLevelIfActive(0.5)
        // A fired sample is stored, then picked up by the `stateQueue` drain at
        // the display cadence, which this test runs by hand once the gate flip
        // has armed it.
        backend.stateQueue.sync {}
        levelClock.fireAll()
        await pollUntil { recorder.events.contains { if case .level = $0 { return true } else { return false } } }
        #expect(recorder.events.contains { if case .level = $0 { return true } else { return false } },
                       "a level fired while active must reach the event stream")

        collector.cancel()

        // stop() must leave metering inactive (teardown discipline).
        backend.stop()
        await pollUntil { !capture.meteringActive }
        #expect(!(capture.meteringActive), "stop() must leave metering inactive")
    }

    /// The Touch Bar pulses its play button for `slowOutputDelayMs` after a
    /// start or stop. Turns red if a room with nothing slow reports a delay (the
    /// button would pulse on every play with plain AirPlay), or if a slow
    /// output's raised room delay stops being reported (no pulse for Cast).
    @Test func slowOutputDelayOnlyWhenAnOutputRaisesTheRoomDelay() async {
        let (backend, _, _) = makeBackend()
        let read = { await withCheckedContinuation { c in backend.slowOutputDelayMs { c.resume(returning: $0) } } }
        #expect(await read() == nil)
        backend.stateQueue.sync { backend.btRoomTermMs = 5500 }
        #expect(await read() == 5500)
    }

    /// The Touch Bar's play/pause glyph reads `.level`, and the popover gate
    /// keeps `.level` off whenever the popover is closed, which is nearly always
    /// while someone uses the Touch Bar. `setDeviceLevelsWanted(true)` must keep
    /// the per-device level flowing with the popover closed, and must NOT start
    /// a metering-only per-app tap, which only the popover's app rows need.
    /// Turns red if a closed popover again silences `.level` for the Touch Bar
    /// (the glyph sticks on play while music plays), or if the Touch Bar's
    /// request starts per-app metering taps for the whole session.
    @Test func deviceLevelsFlowWithPopoverClosedWhenWanted() async {
        let registry = TapRegistry()
        let metering = registeringPerAppCapture(muteBehavior: .unmuted, bundleIDs: ["com.plain"], into: registry)
        let (backend, engine, discovery) = makeBackend(injectedMeteringCapture: metering)
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device(id: "AA:BB:CC:DD:EE:56", name: "Touch Bar Glyph")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }
        backend.setOutputSet([device.id])
        await pollUntil { backend.devices.first { $0.id == device.id }?.isSelected == true }
        backend.updateAppRoutes([AppRoute(bundleID: "com.plain", displayName: "Plain")])

        let (levels, task) = subscribeLevels(backend); defer { task.cancel() }

        (backend as MeteringControlling).setDeviceLevelsWanted(true)
        // Keep delivering, as the real tap does: `noteSystemRMS` drops a sample
        // that meets the drain holding its lock.
        await pollUntil {
            capture.fireLevelIfActive(0.4)
            return (levels.lastDeviceLevel(device.id) ?? 0) > 0
        }
        #expect(abs((levels.lastDeviceLevel(device.id) ?? 0) - 0.4) <= 0.001,
                "with the popover closed, the Touch Bar's request must keep .level flowing")
        drainQueues(backend)   // a metering tap starts on `captureControlQueue`
        if case .idle = metering.state(for: "com.plain") {} else {
            Issue.record("the Touch Bar's request must not start a metering-only per-app tap")
        }

        // Withdrawing it with the popover still closed switches the RMS work off.
        (backend as MeteringControlling).setDeviceLevelsWanted(false)
        await pollUntil { !capture.meteringActive }
        #expect(!capture.meteringActive, "levels must stop once nobody wants them")
    }

    /// D3: a burst of rapid capture-buffer RMS callbacks (far above the ~25 Hz
    /// display cadence) must be coalesced per device — not fanned out 1:1 as
    /// `.level` events — while still guaranteeing the burst's final value lands
    /// (the trailing-edge flush), so the meter never freezes on a stale value.
    @Test func levelEmissionIsCoalescedToDisplayCadence() async {
        // The meter's drain, its trailing flush and its "now" all run on this
        // clock, so the burst below spans exactly the time it says it does.
        let levelClock = ManualDelayClock()
        let (backend, engine, discovery) = makeBackend(
            levelDelayClock: levelClock.queueHoppingClock, levelUptimeNanos: levelClock.uptimeNanos)
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device(id: "AA:BB:CC:DD:EE:45", name: "Meter Speaker")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        backend.setOutputSet([device.id])
        // This backend's level emission is metering-gated, so turn metering ON for
        // levels to flow at all (the gate defaults off).
        (backend as MeteringControlling).setMeteringActive(true)
        await pollUntil { engine.addedIDs.contains(device.outputID) }
        await pollUntil { backend.devices.first { $0.id == device.id }?.isSelected == true }

        // Collect .level events on our own stream (the shared `collect` helper
        // filters .level out).
        let stream = backend.makeEventStream()
        // Lock-guarded rather than an actor so `pollUntil`'s synchronous
        // condition can read it.
        final class LevelBox: @unchecked Sendable {
            private let lock = NSLock()
            private var _levels: [Float] = []
            var levels: [Float] { lock.withLock { _levels } }
            func append(_ v: Float) { lock.withLock { _levels.append(v) } }
        }
        let box = LevelBox()
        let collector = Task {
            for await event in stream {
                if case .level(let id, let rms) = event, id == device.id {
                    box.append(rms)
                }
            }
        }
        // Fire a burst: 40 callbacks over 100 ms of the test clock (every 2.5 ms)
        // — far above the 40ms/~25Hz coalescing window. Last value is a
        // distinctive sentinel so we can confirm the burst's final value lands.
        // After each step, `stateQueue.sync` lets a drain or flush that just came
        // due run before the next callback.
        let steps = 40
        let step = 0.0025
        let finalValue: Float = 0.987
        for i in 0..<steps {
            let value: Float = i == steps - 1 ? finalValue : Float(i) / Float(steps)
            capture.onLevel?(value)
            levelClock.advance(by: step)
            backend.stateQueue.sync {}
        }

        // One more display interval: the next drain picks up the final value.
        levelClock.advance(by: 0.04)
        backend.stateQueue.sync {}
        await pollUntil { box.levels.last == finalValue }
        let windowMs = (Double(steps) * step + 0.04) * 1000
        collector.cancel()

        let levels = box.levels
        // Ideal is ceil(window/40)+1; +50% and the floor of 8 keep the bound the
        // suite used on the wall clock. Still far below 40 — one event per
        // callback — which is the property under test.
        let allowed = min(max(8, Int((ceil(windowMs / 40.0) + 1) * 1.5)), 39)
        #expect(levels.count <= allowed,
            "level emission must be coalesced to ~25Hz, not fanned out per capture buffer (D3): got \(levels.count) events for \(steps) callbacks over \(Int(windowMs))ms (allowed \(allowed))")
        #expect(levels.count > 0, "meter must still receive events")
        #expect(levels.last == finalValue,
            "the burst's final value must eventually land via the trailing-edge flush, so the meter never freezes on a stale pre-quiet value")
    }

    // MARK: Whole-system capture retry (T16, E10)
    //
    // Before this fix `captureCoordinator.onStateChange` was never wired to
    // anything at all — a `.failed` whole-system tap (TCC lost mid-session, a
    // HAL hiccup building the aggregate device, a bad ASBD read) stayed dead
    // until the user happened to toggle a Selected Device (the only OTHER path
    // that re-invokes `reconcileCaptureGate`). These mirror the T8
    // `.processNotYetAudible` retry tests above (bounded/backoff/cancellation),
    // but for the ONE whole-system tap rather than a per-bundle-ID capture —
    // plus the extra "must not restart a tap nobody wants any more" guard that
    // has no per-app equivalent (see `scheduleCaptureRetry`'s doc comment).
    //
    // `FakeCapture` has no real state machine of its own — `fireState(_:)`
    // drives `NativeBackend.handleCaptureCoordinatorStateChange` directly, the
    // same way the real `NativeCaptureCoordinator.onStateChange` would, with no
    // Core Audio tap in the loop.

    /// A transient `.failed` (e.g. `.tapCreationFailed`) while capture is
    /// desired must self-heal: the backend's own backoff retry re-invokes
    /// `coordinator.start()` with NO further UI action (no re-toggle of the
    /// Selected Device).
    @Test func wholeSystemCaptureFailedSchedulesRetryThatRestartsTheTap() async {
        let retries = ManualDelayClock()
        let (backend, engine, discovery) = makeBackend(
            captureRetryDelay: 1, captureRetryMaxBackoff: 4, delayClock: retries.clock)
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device(id: "AA:BB:CC:DD:EE:90", name: "Retry Speaker")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        backend.setOutputSet([device.id])
        await pollUntil { capture.isCapturing }
        #expect(capture.startCount == 1)

        capture.fireState(.failed(.tapCreationFailed(reason: "test failure")))
        #expect(backend.test_hasPendingCaptureRetry(), "the failure must schedule a retry")
        retries.fireAll()   // the backoff elapses

        await pollUntil { capture.startCount >= 2 }
        #expect(capture.startCount >= 2, "a transient whole-system-tap failure must self-heal via a backoff retry (T16, E10)")
    }

    /// A dead tap is silence on EVERY speaker while their rows still read
    /// "Connected" — the one condition no per-device state can express. It must
    /// reach the UI as a `.captureFailed` event carrying the error's own
    /// user-facing message, and must retire itself when capture recovers.
    @Test func wholeSystemCaptureFailureEmitsAndClearsTheNote() async {
        let (backend, engine, discovery) = makeBackend(captureRetryDelay: 5, captureRetryMaxBackoff: 5)
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device(id: "AA:BB:CC:DD:EE:96", name: "Note Speaker")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }
        backend.setOutputSet([device.id])
        await pollUntil { capture.isCapturing }

        let error = NativeCaptureError.tapCreationFailed(reason: "x")
        let failEvents = await collect(from: backend) { events in
            events.contains { if case .captureFailed(let m, _) = $0 { return m != nil } else { return false } }
        } after: { capture.fireState(.failed(error)) }
        let reported = failEvents.compactMap { event -> (String?, Bool)? in
            if case .captureFailed(let m, let retrying) = event { return (m, retrying) } else { return nil }
        }.first
        #expect(reported?.0 == error.userMessage, "the note renders the capture error's own message verbatim")
        #expect(reported?.1 == true, "a retryable failure says the backoff retry is armed")

        let format = TapFormat(sampleRate: 44100, channels: 2, bitsPerSample: 16, isFloat: false, isInterleaved: true)
        let clearEvents = await collect(from: backend) { events in
            events.contains { if case .captureFailed(let m, _) = $0 { return m == nil } else { return false } }
        } after: { capture.fireState(.capturing(format)) }
        #expect(clearEvents.contains { if case .captureFailed(let m, _) = $0 { return m == nil } else { return false } },
                "recovering to .capturing retires the note")
    }

    /// `.osUnsupported` still surfaces — it is the WORST case for the user (no
    /// retry will ever fix it) — but it must say so: `retrying: false`.
    @Test func wholeSystemCaptureFailureNoteSaysWhenNoRetryIsArmed() async {
        let (backend, engine, discovery) = makeBackend(captureRetryDelay: 5, captureRetryMaxBackoff: 5)
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device(id: "AA:BB:CC:DD:EE:97", name: "Permanent Speaker")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }
        backend.setOutputSet([device.id])
        await pollUntil { capture.isCapturing }

        let events = await collect(from: backend) { events in
            events.contains { if case .captureFailed(let m, _) = $0 { return m != nil } else { return false } }
        } after: { capture.fireState(.failed(.osUnsupported(minimum: "14.2"))) }
        let retrying = events.compactMap { event -> Bool? in
            if case .captureFailed(let m, let retrying) = event, m != nil { return retrying } else { return nil }
        }.first
        #expect(retrying == false, "a permanently-dead failure must not claim a retry is coming")
    }

    /// A tap failure while NOTHING is selected is noise, not news — nobody is
    /// listening, so it must not put a warning in the popover.
    @Test func wholeSystemCaptureFailureWithNothingSelectedEmitsNoNote() async {
        let (backend, engine, discovery) = makeBackend(captureRetryDelay: 5, captureRetryMaxBackoff: 5)
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        // The tap failure is emitted synchronously if at all, and the discovery
        // that follows it is the marker that the stream has caught up — so a
        // `.captureFailed` would have to appear before the `.deviceAdded`.
        let device = ap2Device(id: "AA:BB:CC:DD:EE:98", name: "Bystander")
        let events = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: {
            capture.fireState(.failed(.tapCreationFailed(reason: "test")))
            discovery.fire(.appeared(device))
        }
        #expect(!events.contains { if case .captureFailed = $0 { return true } else { return false } },
                "a failure while capture isn't desired must never surface a note")
    }

    /// A `.capturing` transition — recovery, whether from our own retry or a
    /// device-change rebuild inside the real coordinator — must cancel any
    /// pending retry immediately and reset the backoff attempt counter, so a
    /// LATER unrelated failure starts its backoff from attempt 1 again, not
    /// wherever the prior chain left off.
    @Test func wholeSystemCaptureRetryCancelledOnRecovery() async {
        let retries = ManualDelayClock()
        let (backend, engine, discovery) = makeBackend(
            captureRetryDelay: 1, captureRetryMaxBackoff: 4, delayClock: retries.clock)
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device(id: "AA:BB:CC:DD:EE:91", name: "Recovery Speaker")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }
        backend.setOutputSet([device.id])
        await pollUntil { capture.isCapturing }

        capture.fireState(.failed(.aggregateDeviceFailed(reason: "test")))
        await pollUntil { backend.test_hasPendingCaptureRetry() }
        #expect(backend.test_captureRetryCount() == 1)

        // Recovered before the backoff fires.
        let format = TapFormat(sampleRate: 44100, channels: 2, bitsPerSample: 16, isFloat: false, isInterleaved: true)
        capture.fireState(.capturing(format))

        #expect(!(backend.test_hasPendingCaptureRetry()), "recovering to .capturing must cancel any pending retry immediately")
        #expect(backend.test_captureRetryCount() == 0, "recovery resets the backoff attempt counter")

        // The cancelled timer's deadline passes: no stray start() may land from it.
        // A retry that does run queues its start() on `captureControlQueue`.
        let countAfterRecover = capture.startCount
        retries.fireAll()
        backend.captureControlQueue.sync {}
        #expect(capture.startCount == countAfterRecover, "a cancelled retry must never fire a stray start() after recovery")
    }

    /// Single-flighting: N `.failed` events in a row (well within the backoff
    /// window) must replace, never stack, the pending retry timer — so exactly
    /// ONE retry-driven `start()` lands, not N of them landing back-to-back.
    /// The attempt counter still grows per failure (it feeds the backoff delay
    /// math), even though only the LAST scheduled timer ever fires.
    @Test func wholeSystemCaptureRetryIsSingleFlighted() async {
        let retries = ManualDelayClock()
        let (backend, engine, discovery) = makeBackend(
            captureRetryDelay: 1, captureRetryMaxBackoff: 4, delayClock: retries.clock)
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device(id: "AA:BB:CC:DD:EE:92", name: "SingleFlight Speaker")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }
        backend.setOutputSet([device.id])
        await pollUntil { capture.isCapturing }
        let startsBefore = capture.startCount

        // Two `.failed` events back to back, inside the first's backoff window —
        // the second must REPLACE the first's timer.
        capture.fireState(.failed(.tapCreationFailed(reason: "first")))
        capture.fireState(.failed(.tapCreationFailed(reason: "second")))

        #expect(backend.test_captureRetryCount() == 2, "the attempt counter still grows per failure (feeds the backoff delay)")

        // Both timers' deadlines pass. Had the first NOT been cancelled, it would
        // run here too and add a 2nd extra start() beyond the surviving timer's.
        retries.fireAll()
        backend.captureControlQueue.sync {}
        #expect(capture.startCount == startsBefore + 1, "N `.failed` events in a row must never stack N retry timers (single-flighting)")
    }

    /// `.osUnsupported` is the one permanently-dead `NativeCaptureError` — no
    /// retry can ever fix an OS-version gate, so it must never schedule one
    /// (matches `PerAppCaptureError.isRetryable`'s exact same carve-out).
    @Test func wholeSystemCaptureRetryDoesNotSpinOnOSUnsupported() async {
        let retries = ManualDelayClock()
        let (backend, engine, discovery) = makeBackend(
            captureRetryDelay: 1, captureRetryMaxBackoff: 4, delayClock: retries.clock)
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device(id: "AA:BB:CC:DD:EE:93", name: "Unsupported Speaker")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }
        backend.setOutputSet([device.id])
        await pollUntil { capture.isCapturing }
        let startsBefore = capture.startCount

        capture.fireState(.failed(.osUnsupported(minimum: "14.2")))

        // Any backoff elapses: a permanently-dead failure must never spin a retry.
        retries.fireAll()
        backend.captureControlQueue.sync {}
        #expect(!(backend.test_hasPendingCaptureRetry()), "a permanently-dead failure (.osUnsupported) must not schedule a retry")
        #expect(capture.startCount == startsBefore, "an unretryable failure must never re-invoke start()")
    }

    /// A `.failed` while NOTHING is selected (capture was never desired) must
    /// be a pure no-op — there is no per-bundle route to check against for the
    /// whole-system tap, only `captureRunning`, and it must gate the retry here
    /// too, not just at fire time.
    @Test func wholeSystemCaptureFailedWithNothingSelectedNeverSchedulesRetry() async {
        let retries = ManualDelayClock()
        let (backend, engine, _) = makeBackend(
            captureRetryDelay: 1, captureRetryMaxBackoff: 4, delayClock: retries.clock)
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        capture.fireState(.failed(.tapCreationFailed(reason: "test")))
        retries.fireAll()   // any backoff elapses
        backend.captureControlQueue.sync {}

        #expect(!(backend.test_hasPendingCaptureRetry()), "a `.failed` while capture isn't desired at all must never schedule a retry")
        #expect(capture.startCount == 0, "start() must never be called with nothing selected")
    }

    /// The whole-system tap is the ONE global `.mutedWhenTapped` tap — unlike an
    /// orphaned per-app retry (harmless: it's caught and stopped at its OWN
    /// `.capturing` landing site), blindly restarting THIS tap once capture is
    /// no longer desired would mute the Mac's speakers with nowhere for the
    /// captured audio to go. Deselecting during the backoff wait must cancel
    /// the pending retry so it never fires at all.
    @Test func wholeSystemCaptureRetryDoesNotFireAfterDeselect() async {
        let retries = ManualDelayClock()
        let (backend, engine, discovery) = makeBackend(
            captureRetryDelay: 1, captureRetryMaxBackoff: 4, delayClock: retries.clock)
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device(id: "AA:BB:CC:DD:EE:94", name: "Deselect Speaker")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }
        backend.setOutputSet([device.id])
        await pollUntil { capture.isCapturing }
        let startsBefore = capture.startCount

        capture.fireState(.failed(.deviceLost(reason: "test")))
        await pollUntil { backend.test_hasPendingCaptureRetry() }

        // Deselect everything DURING the backoff wait.
        backend.setOutputSet([])
        await pollUntil { capture.ops.last == "stop" }
        #expect(!(backend.test_hasPendingCaptureRetry()), "deselecting must cancel the pending retry (reconcileCaptureGate's own hygiene)")

        // Past the original backoff deadline: no stray start() must land.
        retries.fireAll()
        backend.captureControlQueue.sync {}
        #expect(capture.startCount == startsBefore, "a retry must never restart the whole-system tap once capture is no longer desired — it would mute the Mac with the audio going nowhere")
    }

    // MARK: Scheduling snapshot poll re-arm (T2, send_sched dead-code fix —
    // whole-system-dropout investigation, docs/plans/
    // PLAN-WHOLE-SYSTEM-AUDIO-DROPOUT-JUDDER-INVESTIGATION.md)
    //
    // `pollSchedulingSnapshot()` used to be armed exactly ONCE, at `start()`,
    // before any device is ever selected (`captureRunning` is always false
    // there) — so `send_sched` telemetry had never fired once, on any
    // machine, in this app's history. The fix re-arms/cancels the poll from
    // `reconcileCaptureGate()` itself, on the SAME `captureRunning` edges the
    // gate already decides every selection change on. These tests prove the
    // three properties the fix must have: it arms on the false->true edge
    // (and that arm has an observable effect — `send_sched` actually logs);
    // it's cancelled on the true->false edge, both via a plain deselect (the
    // new code, in `reconcileCaptureGate`'s `else` branch) and via `stop()`
    // (pre-existing code, re-asserted as a regression guard now that arming
    // actually happens); and re-deciding "still true" never re-arms.

    /// A plain deselect (the gate's true->false edge via `setOutputSet([])`,
    /// NOT `stop()`) must ALSO cancel the poll — this exercises the actual NEW
    /// code added to `reconcileCaptureGate()`'s `else` branch.
    @Test func wholeSystemCaptureDeselectCancelsSchedulingPoll() async {
        let (backend, engine, discovery) = makeBackend()
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device(id: "AA:BB:CC:DD:EE:A3", name: "Deselect Poll Speaker")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }
        backend.setOutputSet([device.id])
        await pollUntil { capture.isCapturing }
        await pollUntil { backend.test_hasPendingSchedulingPoll() }

        backend.setOutputSet([])
        await pollUntil { capture.ops.last == "stop" }
        #expect(!backend.test_hasPendingSchedulingPoll(), "deselecting (captureRunning true->false via reconcileCaptureGate, not stop()) must cancel the scheduling poll")
    }

    /// `stop()` (full backend teardown) must also cancel the poll —
    /// pre-existing behavior (the cancel already lived in `stop()`), re-
    /// asserted as a regression guard now that arming actually happens.
    @Test func wholeSystemCaptureStopCancelsSchedulingPoll() async {
        let (backend, engine, discovery) = makeBackend()
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start()
        await waitUntilStarted(engine)

        let device = ap2Device(id: "AA:BB:CC:DD:EE:A2", name: "Stop Poll Speaker")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }
        backend.setOutputSet([device.id])
        await pollUntil { capture.isCapturing }
        await pollUntil { backend.test_hasPendingSchedulingPoll() }

        backend.stop()
        await pollUntil { !backend.test_hasPendingSchedulingPoll() }
        #expect(!backend.test_hasPendingSchedulingPoll(), "stop() must cancel the scheduling poll's pending work item")
    }

    // MARK: Sleep/wake (B6b)

    /// A willSleep → didWake cycle PRESERVES the selection intent and re-kicks
    /// convergence: the device is torn down on sleep and re-added on wake, with no
    /// intervening `setOutputSet`.
    @Test func sleepWakePreservesIntentAndReconverges() async {
        let (backend, engine, discovery) = makeBackend()
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:60", name: "Sleep Speaker")
        await connectAP2(backend, engine, discovery, device)
        await pollUntil { capture.isCapturing }

        // Sleep: the engine output is removed, intent (isSelected) is preserved, and
        // the tap stops (Mac un-muted while asleep).
        backend.handleSystemWillSleep()
        await pollUntil { engine.removedIDs.contains(device.outputID) }
        await pollUntil { !capture.isCapturing }
        #expect(backend.devices.first { $0.id == device.id }?.isSelected == true,
                       "sleep must NOT clear the selection intent")

        let addsBeforeWake = engine.addedIDs.filter { $0 == device.outputID }.count

        // Wake: convergence re-kicks with no new setOutputSet, re-adding the device
        // and re-muting the Mac.
        backend.handleSystemDidWake()
        await pollUntil { engine.addedIDs.filter { $0 == device.outputID }.count > addsBeforeWake }
        await pollUntil { capture.isCapturing }
        #expect(backend.devices.first { $0.id == device.id }?.isSelected == true)
    }

    /// The sleep teardown must NOT emit a `deviceUpdated` deselect — that's what
    /// GroupController's reverse auto-swap keys off, and firing it would clear the
    /// user's intent (the whole thing sleep preserves).
    @Test func sleepDoesNotEmitDeselectEvent() async {
        let (backend, engine, discovery) = makeBackend()
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:61", name: "No Swap Speaker")
        await connectAP2(backend, engine, discovery, device)

        // Record every event straddling the sleep, then assert none is a
        // deselect/unavailable echo for our device (the predicate here can never
        // be "satisfied", so we record manually rather than via `collect`).
        let (recorder, task) = recordEvents(backend)
        defer { task.cancel() }
        backend.handleSystemWillSleep()
        await pollUntil { engine.removedIDs.contains(device.outputID) }   // teardown really happened
        // Sleep emits from its own `stateQueue` block; the flush has recorded it.
        await recorder.flush(backend)
        let events = recorder.events

        #expect(!(
            events.contains {
                if case .deviceUpdated(let d) = $0 { return d.id == device.id && (!d.isSelected || !d.isAvailable) }
                return false
            }),
            "sleep teardown must emit no deselect — reverse auto-swap must not fire")
    }

    /// With a 1-minute (here: sub-second) fallback and no reconnect after wake, the
    /// watchdog un-gates capture so the Mac's own output un-mutes — WITHOUT clearing
    /// the selection intent.
    @Test func wakeWatchdogUnGatesCaptureWhenNoReconnect() async {
        let (backend, engine, discovery) = makeBackend()
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:62", name: "Watchdog Speaker")
        await connectAP2(backend, engine, discovery, device)
        await pollUntil { capture.isCapturing }

        // Short fallback so the test doesn't wait real minutes.
        backend.setWakeAudioRestoreDelay(0.03)
        // Make re-adds fail so NOTHING reconnects after wake.
        engine.addFailures = [device.outputID.rawValue]

        backend.handleSystemWillSleep()
        await pollUntil { !capture.isCapturing }
        backend.handleSystemDidWake()

        // The watchdog fires (~0.03s) and un-gates: capture stays/returns to OFF
        // even though the device is still selected (intent), so the Mac un-mutes.
        await pollUntil { capture.ops.last == "stop" }
        await pollUntil { capture.isCapturing == false }
        #expect(capture.isCapturing == false,
                       "watchdog must leave capture off so the Mac un-mutes when no speaker returns")
        #expect(backend.test_expectedSelected.contains(device.id),
                      "watchdog must un-gate capture WITHOUT clearing the selection intent")
    }

    /// A successful reconnect after wake disarms the watchdog: capture stays gated
    /// (Mac muted, streaming) and never un-gates.
    @Test func wakeWatchdogDisarmedOnReconnect() async {
        let scheduler = ManualWatchdogScheduler()
        let (backend, engine, discovery) = makeBackend(watchdogScheduler: scheduler)
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:63", name: "Reconnect Speaker")
        await connectAP2(backend, engine, discovery, device)
        await pollUntil { capture.isCapturing }

        backend.setWakeAudioRestoreDelay(0.03)
        backend.handleSystemWillSleep()
        await pollUntil { !capture.isCapturing }
        backend.handleSystemDidWake()

        // The re-add succeeds (default engine), which disarms the watchdog, so
        // capture returns and stays ON past the watchdog's deadline.
        await pollUntil { capture.isCapturing }
        await pollUntil { !scheduler.hasPending }
        scheduler.fireAll()   // the watchdog's deadline passes
        drainQueues(backend)  // a fired watchdog un-gates on `stateQueue`, then stops the tap
        #expect(capture.isCapturing,
                      "a successful reconnect must keep capture gated on (Mac muted), not un-gate")
    }

    /// Setting = Never (nil delay) arms no watchdog: even with no reconnect after
    /// wake, capture stays gated (the intent-keyed gate holds, un-muting deferred to
    /// the user).
    @Test func wakeWatchdogNeverArmsNothing() async {
        let scheduler = ManualWatchdogScheduler()
        let (backend, engine, discovery) = makeBackend(watchdogScheduler: scheduler)
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:64", name: "Never Speaker")
        await connectAP2(backend, engine, discovery, device)
        await pollUntil { capture.isCapturing }

        backend.setWakeAudioRestoreDelay(nil)   // "Never"
        engine.addFailures = [device.outputID.rawValue]   // nothing reconnects

        backend.handleSystemWillSleep()
        await pollUntil { !capture.isCapturing }
        let stopsAfterSleep = capture.ops.filter { $0 == "stop" }.count
        backend.handleSystemDidWake()

        // No watchdog: the gate is driven only by suspend lifting. With intent still
        // set and suspend cleared, the gate wants ON again (even though the re-add
        // fails); it must NOT be un-gated by any watchdog. Once the failing re-add
        // has settled, run whatever countdown is armed and let it (not) un-gate.
        await awaitConvergesSettled(backend)
        scheduler.fireAll()
        drainQueues(backend)
        // Intent intact, and no watchdog-driven extra stop beyond the sleep one.
        #expect(backend.test_expectedSelected.contains(device.id))
        #expect(capture.ops.filter { $0 == "stop" }.count == stopsAfterSleep,
                       "Never must arm no watchdog — no extra un-gate stop after wake")
    }

    // MARK: Whole-system tap rebuild → AirPlay session reset (T2)

    /// A plain connect — the tap starts and reaches `.capturing`, the device is
    /// added by `convergeDevice` — must NOT reset any AirPlay session. The
    /// coordinator only fires `onDeviceRateRebuild` for a device/nominal-rate
    /// rebuild; the benign tap rebuilds that happen on a normal Mac+AirPlay connect
    /// (attaching the synced-local sink adds its render pid to the exclusion set,
    /// recreating the tap) are `.exclusionChange` and never fire it. Modelled here
    /// by NOT firing `onDeviceRateRebuild`: no removeOutput→addOutput beyond the
    /// single converge add. This is the regression guard for "connects fast, then a
    /// long silence" — a redundant reset on every connect.
    @Test func wholeSystemConnectWithoutDeviceRateRebuildDoesNotResetSession() async {
        let (backend, engine, discovery) = makeBackend()
        let capture = FakeCapture()
        let device = ap2Device()
        await startSelectAndStream(backend, engine, discovery, capture, device)
        defer { backend.stop() }

        let addsBefore = engine.addedIDs.filter { $0 == device.outputID }.count
        #expect(addsBefore == 1, "converge added the device exactly once")

        // No device/rate rebuild fired (a plain connect, or a benign exclusion-set
        // rebuild). A rebind holds the device's converge slot until its ops end,
        // so once every converge has finished, an erroneous one has run.
        await awaitConvergesSettled(backend)

        #expect(engine.addedIDs.filter { $0 == device.outputID }.count == 1,
                       "a connect without a device/rate rebuild must NOT rebind — no extra addOutput")
        #expect(engine.removedIDs.filter { $0 == device.outputID }.isEmpty,
                      "a connect without a device/rate rebuild must NOT rebind — no removeOutput")
    }

    /// A device/nominal-rate rebuild (`onDeviceRateRebuild`, fired by the
    /// coordinator's `recreateTap(cause: .deviceOrRateChange)`) resets every
    /// streaming Selected Device's whole-system session — and, as of
    /// F-REANCHOR going live-verified/default, does so via a FLUSH re-anchor, NOT
    /// a removeOutput→addOutput teardown: the flush keeps the session alive
    /// (no fresh RTSP/RTP session, no audible drop), so a device with a healthy
    /// receiver never sees an extra remove/add pair.
    @Test func wholeSystemDeviceRateRebuildFlushesInsteadOfTearingDown() async {
        let (backend, engine, discovery) = makeBackend()
        let capture = FakeCapture()
        let device = ap2Device()
        await startSelectAndStream(backend, engine, discovery, capture, device)
        defer { backend.stop() }

        let removesBefore = engine.removedIDs.filter { $0 == device.outputID }.count
        let addsBefore = engine.addedIDs.filter { $0 == device.outputID }.count

        capture.fireDeviceRateRebuild()   // device/rate change rebuilt the tap
        await pollUntil { engine.flushedIDs.contains(device.outputID) }

        #expect(engine.flushedIDs.filter { $0 == device.outputID }.count == 1,
                       "recapture must FLUSH the device exactly once")
        #expect(engine.removedIDs.filter { $0 == device.outputID }.count == removesBefore,
                       "a successful flush must NOT tear down — no removeOutput")
        #expect(engine.addedIDs.filter { $0 == device.outputID }.count == addsBefore,
                       "a successful flush must NOT tear down — no extra addOutput beyond the initial converge")
    }

    /// The automatic safety fallback: if the FLUSH re-anchor throws (a receiver
    /// that NACKs or can't apply it), the recovery must fall through to the
    /// proven removeOutput→addOutput teardown — exactly one remove/add per
    /// device, on the single-stream `addOutput(_:)` (NOT the per-app
    /// `addOutput(_:streamId:)`) — so a failed flush can never leave the device
    /// silent. This is the pre-F-REANCHOR default's exact behavior, now reachable
    /// only via the fallback path.
    @Test func wholeSystemDeviceRateRebuildFallsBackToTeardownWhenFlushThrows() async {
        let (backend, engine, discovery) = makeBackend()
        let capture = FakeCapture()
        let device = ap2Device()
        await startSelectAndStream(backend, engine, discovery, capture, device)
        defer { backend.stop() }

        engine.flushFailures = [device.outputID.rawValue]
        let streamAddsBefore = engine.streamAddCalls.filter { $0.0 == device.outputID }.count

        capture.fireDeviceRateRebuild()   // device/rate change rebuilt the tap
        await pollUntil { engine.removedIDs.contains(device.outputID) }

        #expect(engine.flushedIDs.filter { $0 == device.outputID }.count == 1,
                       "recovery must attempt the flush first, even though it fails")
        #expect(engine.removedIDs.filter { $0 == device.outputID }.count == 1,
                       "a thrown flush must fall back to exactly one removeOutput")
        #expect(engine.addedIDs.filter { $0 == device.outputID }.count == 2,
                       "the fallback re-adds via single-stream addOutput: converge(1) + recovery(1)")
        #expect(engine.streamAddCalls.filter { $0.0 == device.outputID }.count == streamAddsBefore,
                       "whole-system reset must NOT use the per-app addOutput(_:streamId:)")
    }

    /// REGRESSION (adversarial review, 2026-07-26): a FLUSH that silently NO-OPs —
    /// the vendored `airplay_device_flush` returns 0 because the session isn't
    /// STREAMING (a device swept into the whole-system reset loop while momentarily
    /// not streaming, or one whose session just dropped) — returns `false`, NOT a
    /// throw. Before the discriminator fix, `performRebindRecovery` treated any
    /// non-throw as success and SKIPPED the teardown, leaving that device silent
    /// forever. The recovery must treat a no-op exactly like a failure: fall through
    /// to the removeOutput→addOutput teardown that actually re-establishes the session.
    @Test func wholeSystemDeviceRateRebuildFallsBackToTeardownWhenFlushNoOps() async {
        let (backend, engine, discovery) = makeBackend()
        let capture = FakeCapture()
        let device = ap2Device()
        await startSelectAndStream(backend, engine, discovery, capture, device)
        defer { backend.stop() }

        engine.flushNoOps = [device.outputID.rawValue]   // flush returns false, no throw

        capture.fireDeviceRateRebuild()
        await pollUntil { engine.removedIDs.contains(device.outputID) }

        #expect(engine.flushedIDs.filter { $0 == device.outputID }.count == 1,
                       "recovery must attempt the flush first")
        #expect(engine.removedIDs.filter { $0 == device.outputID }.count == 1,
                       "a NO-OP flush must fall back to exactly one removeOutput — NOT be mistaken for success")
        #expect(engine.addedIDs.filter { $0 == device.outputID }.count == 2,
                       "the fallback re-adds via single-stream addOutput: converge(1) + recovery(1)")
    }

    /// T8: the signal-only `.streamHealth` echo of the same recapture/rebind
    /// detection T2's test above exercises. `recovering == true` must fire the
    /// moment the whole-system recapture is detected (the rebind is enqueued,
    /// receiver known-silent from here) and `recovering == false` must fire once
    /// that rebind actually SUCCEEDS (not merely enqueued) — ordered strictly
    /// true-then-false, keyed by the device's id.
    @Test func wholeSystemRecaptureEmitsRecoveringThenClears() async {
        let (backend, engine, discovery) = makeBackend()
        let capture = FakeCapture()
        let device = ap2Device()
        await startSelectAndStream(backend, engine, discovery, capture, device)
        defer { backend.stop() }

        // Subscribe BEFORE firing the recapture so neither signal can be missed,
        // and collect until BOTH the in-flight `true` and the resolved `false`
        // have arrived for this device.
        let events = await collect(from: backend) { events in
            let sawRecovering = events.contains {
                if case .streamHealth(let id, let recovering) = $0 { return id == device.id && recovering }
                return false
            }
            let sawCleared = events.contains {
                if case .streamHealth(let id, let recovering) = $0 { return id == device.id && !recovering }
                return false
            }
            return sawRecovering && sawCleared
        } after: { capture.fireDeviceRateRebuild() }   // device/rate change rebuilt the tap

        let healthEvents: [Bool] = events.compactMap {
            if case .streamHealth(let id, let recovering) = $0, id == device.id { return recovering }
            return nil
        }
        #expect(healthEvents == [true, false],
                       "recapture must emit recovering:true the instant the rebind is enqueued, then recovering:false only once that rebind actually succeeds — in that order")
    }

    /// A normal deselect→reselect cycle must NOT trigger a whole-system session
    /// reset. Each reselect starts the tap afresh (it reaches `.capturing` again)
    /// and re-attaches the synced-local sink (a benign `.exclusionChange` rebuild) —
    /// none of which fire `onDeviceRateRebuild`. Only the deselect's own
    /// `convergeDevice` removeOutput and the reselect's own addOutput should appear;
    /// no extra rebind-recovery removeOutput→addOutput. This is the "every reconnect
    /// is equally slow" scenario: without cause-based gating, each reconnect's benign
    /// rebuild would fire a redundant session reset.
    @Test func wholeSystemDeselectReselectCycleDoesNotResetSession() async {
        let (backend, engine, discovery) = makeBackend()
        let capture = FakeCapture()
        let device = ap2Device()
        await startSelectAndStream(backend, engine, discovery, capture, device)
        defer { backend.stop() }

        // Deselect, then reselect — a full reconnect cycle.
        backend.setOutputSet([])
        await pollUntil { engine.removedIDs.contains(device.outputID) }
        let removesAfterDeselect = engine.removedIDs.filter { $0 == device.outputID }.count
        backend.setOutputSet([device.id])
        await pollUntil { engine.addedIDs.filter { $0 == device.outputID }.count >= 2 }

        // A rebind recovery holds the device's converge slot until its ops end,
        // so once every converge has finished, an erroneous one has run.
        await awaitConvergesSettled(backend)

        #expect(engine.removedIDs.filter { $0 == device.outputID }.count == removesAfterDeselect,
                       "reconnect must NOT add a rebind-recovery removeOutput on top of the deselect's own")
        #expect(engine.addedIDs.filter { $0 == device.outputID }.count == 2,
                       "reconnect adds exactly once (initial converge + reselect converge) — no reset re-add")
    }

    /// T2/T4 single-flight: a SECOND whole-system recapture arriving while the
    /// FIRST recapture's rebind attempt has already failed and is waiting on its
    /// backoff timer must SUPERSEDE it — bump the shared `rebindRecoveryGen` and
    /// cancel the stale `pendingRebindRecoveries` work item — rather than letting
    /// both chains race to retry the same device. Mirrors the plan's "Rate-bounce
    /// coalescing" risk: a rapid 44.1->48->44.1 flip must not thrash the rebind.
    /// Proven by using a backoff delay long enough that a NOT-cancelled stale
    /// retry would still be pending (and would fire) well after the test's
    /// observation window closes.
    @Test func wholeSystemRapidRecaptureSupersedesStaleBackoffRetry() async {
        let engine = SpyEngine()
        let discovery = FakeDiscovery()
        let capture = FakeCapture()
        // Backoff retries fire only when the test says. On the wall clock a
        // loaded run let short retries spend all five attempts before
        // recapture #2, which then found no session to rebind and never added.
        let retries = ManualDelayClock()
        let backend = NativeBackend(
            engineControl: engine, discoverySource: discovery, systemVolume: FakeSystemVolume(),
            ptpHelperActivator: AlwaysReadyPTPHelperActivator(),
            maxRebindRecoveryAttempts: 5, rebindRecoveryRetryDelay: 1,
            delayClock: retries.clock,
            aggregateControl: NoOpAggregateControl(),
            handoffWatcherFactory: { onBlockedAttempt in
                AirPlayHandoffWatcher(spawn: NoOpLogStream(), onBlockedAttempt: onBlockedAttempt)
            })
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:90", name: "Single-Flight Speaker")
        await startSelectAndStream(backend, engine, discovery, capture, device)

        // This test exercises the removeOutput→addOutput teardown/backoff path
        // specifically, so force the FLUSH re-anchor to fail for this device —
        // every recapture below falls straight through to the fallback.
        engine.flushFailures = [device.outputID.rawValue]

        // Recapture #1: force its addOutput to fail so a backoff retry gets
        // scheduled (bumps rebindRecoveryGen to 1, schedules attempt 2).
        engine.addFailures = [device.outputID.rawValue]
        capture.fireDeviceRateRebuild()
        await pollUntil { backend.test_hasPendingRebindRecovery(deviceID: device.id) }
        let addsAfterFirstAttempt = engine.addedIDs.filter { $0 == device.outputID }.count

        // Recapture #2 arrives immediately — inside the backoff window — and
        // must SUPERSEDE recapture #1's stale attempt-2 retry (bump the
        // generation and cancel its pending `DispatchWorkItem`). Let its own fresh
        // attempt succeed.
        engine.addFailures = []
        capture.fireDeviceRateRebuild()
        await pollUntil {
            engine.addedIDs.filter { $0 == device.outputID }.count > addsAfterFirstAttempt
        }
        let addsAfterSecondRecapture = engine.addedIDs.filter { $0 == device.outputID }.count
        let removesAfterSecondRecapture = engine.removedIDs.filter { $0 == device.outputID }.count

        // The FIRST recapture's backoff elapses. Had its retry NOT been
        // superseded/cancelled, it would run here and grow the counts; such a
        // retry holds the device's converge slot until its engine ops end.
        retries.fireAll()
        await awaitConvergesSettled(backend)
        #expect(engine.addedIDs.filter { $0 == device.outputID }.count == addsAfterSecondRecapture,
                       "a newer recapture must cancel the older recapture's pending backoff retry (single-flight)")
        #expect(engine.removedIDs.filter { $0 == device.outputID }.count == removesAfterSecondRecapture,
                       "no stale retry means no extra removeOutput either")
    }

    /// Adversarial-review Finding 1: the whole-system rebind recovery
    /// (`resetAirPlaySessionForWholeSystem` → `enqueueRebindRecovery` →
    /// `performRebindRecovery`) used to run its removeOutput→addOutput purely on
    /// `bindTail`, a SEPARATE serialization domain from the one `convergeDevice`
    /// uses (the `converging` slot claimed in `setOutputSet`). A user deselect
    /// landing between the recovery's own removeOutput and addOutput could let
    /// the engine end up re-added even though the backend's `desiredOn`/`added`
    /// say the device is off — a zombie AirPlay session.
    ///
    /// Reproduces the race with an engine spy: hold the recovery's engine ops at
    /// `opGate`, fire a tap-rebuild recapture (which enqueues the whole-system
    /// recovery), then deselect the device while the recovery's remove/add pair
    /// is still in flight. The fix claims `converging`
    /// for the device before starting recovery, so `setOutputSet`'s deselect
    /// cannot kick a concurrent `convergeDevice` — it only updates `desiredOn`,
    /// and the recovery's own completion re-checks that target and issues the
    /// real removeOutput itself once it releases the slot. Proof: the LAST engine
    /// op recorded for this device is a `remove` (never a trailing `add`), and at
    /// no point were two ops for the device in flight concurrently.
    @Test func wholeSystemDeselectDuringRebindRecoveryNeverLeavesEngineStreaming() async {
        let engine = SpyEngine()
        let discovery = FakeDiscovery()
        let capture = FakeCapture()
        let backend = NativeBackend(
            engineControl: engine, discoverySource: discovery, systemVolume: FakeSystemVolume(),
            ptpHelperActivator: AlwaysReadyPTPHelperActivator(),
            maxRebindRecoveryAttempts: 5, rebindRecoveryRetryDelay: 1,
            aggregateControl: NoOpAggregateControl(),
            handoffWatcherFactory: { onBlockedAttempt in
                AirPlayHandoffWatcher(spawn: NoOpLogStream(), onBlockedAttempt: onBlockedAttempt)
            })
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:91", name: "Race Speaker")
        await startSelectAndStream(backend, engine, discovery, capture, device)

        // This test proves the remove→add teardown race is safe, so force the
        // FLUSH re-anchor to fail for this device — recovery falls straight
        // through to the fallback pair the race window below is built around.
        engine.flushFailures = [device.outputID.rawValue]

        // Hold every subsequent engine op at the gate, so the recovery's
        // remove→add pair is provably in flight when the deselect lands.
        let gate = HoldPoint()
        engine.opGate = gate

        capture.fireDeviceRateRebuild()   // device/rate rebuild: enqueues recovery
        // The recovery has started (claimed `converging`, issued its first op)
        // once that op reaches the gate.
        await pollUntil { gate.entered }
        backend.setOutputSet([])   // concurrent user deselect
        gate.open()

        // Let everything settle: the recovery's remove/add, then (if the
        // deselect's target survived) a requeued real convergeDevice removeOutput.
        await pollUntil {
            !backend.devices.contains { $0.id == device.id && $0.isSelected }
        }
        // Drain any trailing op still mid-flight: each holds the device's
        // converge slot until it ends.
        await awaitConvergesSettled(backend)

        #expect(engine.maxConcurrentPerDevice == 1,
                       "the recovery and a concurrent deselect must never run overlapping engine ops for the same device")
        #expect(!(backend.devices.first { $0.id == device.id }!.isSelected),
                       "the backend must reflect the deselect")
        let deviceOps = engine.ops.filter {
            $0.hasPrefix("add:\(device.outputID.rawValue)") || $0.hasPrefix("remove:\(device.outputID.rawValue)")
        }
        #expect(!(deviceOps.isEmpty), "expected at least the recovery's own remove/add")
        #expect(deviceOps.last!.hasPrefix("remove:"),
                      "the LAST engine op for a deselected device must be a remove — a trailing add would be a zombie AirPlay session still streaming a device the backend considers off")
    }

    /// Adversarial-review Finding 1, reverse direction: a select/deselect already
    /// IN FLIGHT (holding the `converging` slot) when a whole-system tap-rebuild
    /// recapture fires must make the recovery bow out entirely — not queue a
    /// redundant removeOutput/addOutput that could interleave with
    /// `convergeDevice`'s own op and leave a device the user just (re)selected
    /// silently un-added. `resetAirPlaySessionForWholeSystem` checks
    /// `!converging.contains(deviceID)` before claiming the slot, so a rebuild
    /// landing mid-toggle skips that device — the in-flight `convergeDevice`
    /// alone decides the device's final engine state.
    @Test func wholeSystemRebuildDuringInFlightSelectSkipsRecoveryAndDeviceEndsSelected() async {
        let engine = SpyEngine()
        let discovery = FakeDiscovery()
        let capture = FakeCapture()
        let backend = NativeBackend(
            engineControl: engine, discoverySource: discovery, systemVolume: FakeSystemVolume(),
            ptpHelperActivator: AlwaysReadyPTPHelperActivator(),
            maxRebindRecoveryAttempts: 5, rebindRecoveryRetryDelay: 1,
            aggregateControl: NoOpAggregateControl(),
            handoffWatcherFactory: { onBlockedAttempt in
                AirPlayHandoffWatcher(spawn: NoOpLogStream(), onBlockedAttempt: onBlockedAttempt)
            })
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:92", name: "Reverse-Race Speaker")
        await startSelectAndStream(backend, engine, discovery, capture, device)

        // Hold every subsequent engine op at the gate so the deselect's
        // removeOutput is still in flight (holding `converging`) when the
        // recapture fires.
        let gate = HoldPoint()
        engine.opGate = gate
        let addsBeforeToggle = engine.addedIDs.filter { $0 == device.outputID }.count
        let removesBeforeToggle = engine.removedIDs.filter { $0 == device.outputID }.count

        backend.setOutputSet([])                         // deselect: claims `converging`, its removeOutput starts
        await pollUntil { gate.entered }                 // ...and is held in flight
        backend.setOutputSet([device.id])                // re-select while still converging — only updates desiredOn
        capture.fireDeviceRateRebuild()                  // device/rate rebuild races the in-flight toggle: must bow out
        gate.open()

        // Wait for the requeued reselect's addOutput to actually land (the real
        // signal of full convergence — `Device.isSelected` is written a step
        // later, inside the same locked block, so polling the op count directly
        // avoids a spurious poll-window miss on a slow CI runner).
        await pollUntil {
            engine.addedIDs.filter { $0 == device.outputID }.count > addsBeforeToggle
        }
        // Give the post-add bookkeeping (the `applyLocal` write) a moment to run.
        await pollUntil {
            backend.devices.first { $0.id == device.id }?.isSelected == true
        }

        #expect(engine.maxConcurrentPerDevice == 1,
                       "a recapture racing an in-flight toggle must never run overlapping engine ops for the device")
        #expect(backend.devices.first { $0.id == device.id }!.isSelected,
                      "the device must end up genuinely selected/streaming, not silently left un-added")
        #expect(engine.removedIDs.filter { $0 == device.outputID }.count == removesBeforeToggle + 1,
                       "exactly one removeOutput (the deselect) — the recapture must have skipped its own recovery")
        #expect(engine.addedIDs.filter { $0 == device.outputID }.count == addsBeforeToggle + 1,
                       "exactly one addOutput (the requeued reselect) — no extra recovery-driven add")
        let deviceOps = engine.ops.filter {
            $0.hasPrefix("add:\(device.outputID.rawValue)") || $0.hasPrefix("remove:\(device.outputID.rawValue)")
        }
        #expect(deviceOps.last!.hasPrefix("add:"),
                      "the LAST engine op must be the add that leaves the device genuinely streaming")
    }

    /// Post-merge adversarial finding: a system SLEEP landing while a whole-system
    /// rebind recovery was waiting out its backoff delay stranded a still-selected
    /// speaker silent for the rest of the app's life.
    ///
    /// The attempt that schedules a backed-off retry deliberately KEEPS the device's
    /// `converging` slot ("still in progress"). Sleep clears `added`, so when the
    /// retry finally fired, its ownership re-check failed and it simply returned —
    /// releasing nothing. Every path that re-adds a device is gated on
    /// `!converging.contains(id)`, so from that moment `handleSystemDidWake`'s
    /// re-kick skipped the device, as did every later `setOutputSet`: it never got
    /// an engine session again, and no watchdog re-issues one.
    ///
    /// `handleSystemWillSleep` now abandons in-flight recovery the way `stop()` does
    /// (cancel the timers, clear the generations) and releases exactly the slots
    /// those recoveries held, so wake re-converges the device normally.
    @Test func sleepDuringRebindRecoveryBackoffStillReconvergesOnWake() async {
        let engine = SpyEngine()
        let discovery = FakeDiscovery()
        let capture = FakeCapture()
        // The backoff retry fires only when the test says, so the sleep below
        // always lands INSIDE the delay window, with the retry still pending and
        // the `converging` slot still held. A half-second wall-clock backoff did
        // not: under load the retries spent every attempt before the sleep arrived.
        let retries = ManualDelayClock()
        let backend = NativeBackend(
            engineControl: engine, discoverySource: discovery, systemVolume: FakeSystemVolume(),
            ptpHelperActivator: AlwaysReadyPTPHelperActivator(),
            maxRebindRecoveryAttempts: 5, rebindRecoveryRetryDelay: 1,
            delayClock: retries.clock,
            aggregateControl: NoOpAggregateControl(),
            handoffWatcherFactory: { onBlockedAttempt in
                AirPlayHandoffWatcher(spawn: NoOpLogStream(), onBlockedAttempt: onBlockedAttempt)
            })
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:93", name: "Sleep-Race Speaker")
        await startSelectAndStream(backend, engine, discovery, capture, device)

        // This test drives the teardown/backoff path specifically, so force the
        // FLUSH re-anchor to fail — the recovery falls through to the
        // removeOutput→addOutput fallback the backoff retry below is about.
        engine.flushFailures = [device.outputID.rawValue]
        // The receiver refuses the rebind, so recovery attempt 1 fails and schedules
        // a backed-off retry — the state the sleep has to clean up after.
        engine.addFailures = [device.outputID.rawValue]
        capture.fireDeviceRateRebuild()
        await pollUntil { backend.test_hasPendingRebindRecovery(deviceID: device.id) }
        let addsAfterFailedAttempt = engine.addedIDs.filter { $0 == device.outputID }.count

        backend.handleSystemWillSleep()
        engine.addFailures = []          // the receiver is reachable again after wake
        backend.handleSystemDidWake()

        await pollUntil {
            engine.addedIDs.filter { $0 == device.outputID }.count > addsAfterFailedAttempt
        }
        #expect(engine.addedIDs.filter { $0 == device.outputID }.count > addsAfterFailedAttempt,
                Comment(rawValue: "wake must re-add a still-selected device even though a rebind recovery was mid-backoff when the Mac slept — a `converging` slot left held by that recovery makes the wake re-kick (and every later select) skip the device "
                    + "forever, which is silence with no self-recovery"))
        await pollUntil {
            backend.devices.first { $0.id == device.id }?.isSelected == true
        }
        #expect(backend.devices.first { $0.id == device.id }!.isSelected,
                "the device must end up genuinely streaming again after wake")
    }

    /// A whole-system rebind recovery waiting out its backoff owns the speaker's
    /// `converging` slot, so a per-app topology change that drops the speaker or
    /// moves it to another stream must leave that chain's generation and timer
    /// alone: the retry fires, finishes, and releases the slot.
    /// Turns red if handleDestinationSetsChanged clears the generation or cancels the backoff timer of a rebind recovery whose slot rebindConverging records.
    @Test(arguments: [false, true])
    func aPerAppTopologyChangeLeavesAWholeSystemRebindBackoffToFinish(movesToAnotherStream: Bool) async {
        let engine = SpyEngine()
        let discovery = FakeDiscovery()
        let capture = FakeCapture()
        let retries = ManualDelayClock()
        let backend = NativeBackend(
            engineControl: engine, discoverySource: discovery, systemVolume: FakeSystemVolume(),
            ptpHelperActivator: AlwaysReadyPTPHelperActivator(),
            maxRebindRecoveryAttempts: 5, rebindRecoveryRetryDelay: 1,
            delayClock: retries.clock,
            aggregateControl: NoOpAggregateControl(),
            handoffWatcherFactory: { onBlockedAttempt in
                AirPlayHandoffWatcher(spawn: NoOpLogStream(), onBlockedAttempt: onBlockedAttempt)
            })
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:9A", name: "Contested Rebind Speaker")
        backend.captureCoordinator = capture
        await startAndDiscover(backend, engine, discovery, device)

        backend.handleDestinationSetsChanged([
            AppRouteMixer.DestinationSet(streamID: 2, bundleIDs: ["com.foo"], deviceIDs: [device.id])])
        await pollUntil { onAPerAppStream(engine, device.outputID) }
        backend.setOutputSet([device.id])
        await pollUntil { onAWholeSystemStream(engine, device.outputID) }
        await awaitConvergesSettled(backend)
        #expect(backend.stateQueue.sync { backend.added.contains(device.id) && backend.streamBindings[device.id] == 2 },
                "setup failed: the speaker must be both selected for whole-system audio and bound to per-app stream 2")

        engine.flushFailures = [device.outputID.rawValue]
        engine.addFailures = [device.outputID.rawValue]
        capture.fireDeviceRateRebuild()
        await pollUntil { backend.test_hasPendingRebindRecovery(deviceID: device.id) }
        let addsAfterFailedAttempt = engine.addedIDs.filter { $0 == device.outputID }.count

        if movesToAnotherStream {
            backend.handleDestinationSetsChanged([
                AppRouteMixer.DestinationSet(streamID: 3, bundleIDs: ["com.foo"], deviceIDs: [device.id])])
        } else {
            backend.handleDestinationSetsChanged([])
        }
        engine.addFailures = []
        retries.fireAll()

        await pollUntil { engine.addedIDs.filter { $0 == device.outputID }.count > addsAfterFailedAttempt }
        #expect(engine.addedIDs.filter { $0 == device.outputID }.count > addsAfterFailedAttempt,
                "the whole-system retry must still fire after a per-app topology change")
        await awaitBindsSettled(backend)
        await awaitConvergesSettled(backend)
        #expect(!backend.test_isConverging,
                "the recovery must release its converging slot once its retry has run")
        #expect(onAWholeSystemStream(engine, device.outputID),
                "the speaker must end up back on its whole-system stream")
    }

    /// The recapture half of the same contest: a per-app tap rebuild resets the
    /// AirPlay session of every speaker on the app's stream, and must skip a
    /// speaker whose `converging` slot a whole-system rebind backoff holds, so
    /// that retry still fires, finishes, and releases the slot.
    /// Turns red if resetAirPlaySessionForRoutedApp clears the generation or cancels the backoff timer of a rebind recovery whose slot rebindConverging records.
    @Test func aPerAppRecaptureLeavesAWholeSystemRebindBackoffToFinish() async {
        let engine = SpyEngine()
        let discovery = FakeDiscovery()
        let capture = FakeCapture()
        let retries = ManualDelayClock()
        let backend = NativeBackend(
            engineControl: engine, discoverySource: discovery, systemVolume: FakeSystemVolume(),
            ptpHelperActivator: AlwaysReadyPTPHelperActivator(),
            maxRebindRecoveryAttempts: 5, rebindRecoveryRetryDelay: 1,
            delayClock: retries.clock,
            aggregateControl: NoOpAggregateControl(),
            handoffWatcherFactory: { onBlockedAttempt in
                AirPlayHandoffWatcher(spawn: NoOpLogStream(), onBlockedAttempt: onBlockedAttempt)
            })
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:9B", name: "Recaptured Rebind Speaker")
        backend.captureCoordinator = capture
        await startAndDiscover(backend, engine, discovery, device)

        backend.routeMixer.updateRoutes([
            AppRouteMixer.RoutedApp(bundleID: "com.foo", deviceGains: [device.id: 100])])
        await pollUntil { onAPerAppStream(engine, device.outputID) }
        backend.setOutputSet([device.id])
        await pollUntil { onAWholeSystemStream(engine, device.outputID) }
        await awaitConvergesSettled(backend)
        let fooStreams = backend.routeMixer.streamIDs(for: "com.foo").map(UInt32.init)
        #expect(fooStreams.count == 1 && backend.stateQueue.sync {
            backend.added.contains(device.id) && backend.streamBindings[device.id] == fooStreams.first
        }, "setup failed: the speaker must be both selected for whole-system audio and bound to com.foo's per-app stream")

        engine.flushFailures = [device.outputID.rawValue]
        engine.addFailures = [device.outputID.rawValue]
        capture.fireDeviceRateRebuild()
        await pollUntil { backend.test_hasPendingRebindRecovery(deviceID: device.id) }
        let addsAfterFailedAttempt = engine.addedIDs.filter { $0 == device.outputID }.count

        backend.resetAirPlaySessionForRoutedApp(bundleID: "com.foo")
        engine.addFailures = []
        retries.fireAll()

        await pollUntil { engine.addedIDs.filter { $0 == device.outputID }.count > addsAfterFailedAttempt }
        #expect(engine.addedIDs.filter { $0 == device.outputID }.count > addsAfterFailedAttempt,
                "the whole-system retry must still fire after a per-app recapture")
        await awaitBindsSettled(backend)
        await awaitConvergesSettled(backend)
        #expect(!backend.test_isConverging,
                "the recovery must release its converging slot once its retry has run")
        #expect(onAWholeSystemStream(engine, device.outputID),
                "the speaker must end up back on its whole-system stream")
    }

    /// The UI half of the same finding: sleep must also retract the "recovering"
    /// badge for a rebind it just abandoned. The chain that would have emitted
    /// `recovering: false` on success is cancelled by the sleep, so without an
    /// explicit clear the popover strands a recovery spinner on a device that is
    /// not recovering and — post-wake — is converging by an entirely different
    /// path. Same discipline as the `clearSilenceOverride()`/`clearSystemAirPlayGuard()`
    /// clears already in `handleSystemWillSleep`.
    @Test func sleepClearsTheRecoveringBadgeForAnAbandonedRebind() async {
        let engine = SpyEngine()
        let discovery = FakeDiscovery()
        let capture = FakeCapture()
        // The failed attempt's backoff retry stays pending until the sleep
        // abandons it: this clock never fires it.
        let retries = ManualDelayClock()
        let backend = NativeBackend(
            engineControl: engine, discoverySource: discovery, systemVolume: FakeSystemVolume(),
            ptpHelperActivator: AlwaysReadyPTPHelperActivator(),
            maxRebindRecoveryAttempts: 5, rebindRecoveryRetryDelay: 1,
            delayClock: retries.clock,
            aggregateControl: NoOpAggregateControl(),
            handoffWatcherFactory: { onBlockedAttempt in
                AirPlayHandoffWatcher(spawn: NoOpLogStream(), onBlockedAttempt: onBlockedAttempt)
            })
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:94", name: "Sleep-Badge Speaker")
        await startSelectAndStream(backend, engine, discovery, capture, device)
        let addsBeforeRebuild = engine.addedIDs.filter { $0 == device.outputID }.count

        // Force the FLUSH re-anchor to fail so the recovery falls through to the
        // removeOutput→addOutput fallback attempt 1 below is about.
        engine.flushFailures = [device.outputID.rawValue]
        engine.addFailures = [device.outputID.rawValue]
        capture.fireDeviceRateRebuild()   // emits recovering:true, then fails attempt 1
        await pollUntil {
            engine.addedIDs.filter { $0 == device.outputID }.count > addsBeforeRebuild
        }

        // Subscribe AFTER the recovery is established but BEFORE the sleep, so the
        // only `recovering: false` this can observe is the one sleep itself emits.
        let events = await collect(from: backend) { events in
            events.contains {
                if case .streamHealth(let id, let recovering) = $0 {
                    return id == device.id && !recovering
                }
                return false
            }
        } after: { backend.handleSystemWillSleep() }

        #expect(events.contains {
          if case .streamHealth(let id, let recovering) = $0 { return id == device.id && !recovering }
          return false
      },
      Comment(rawValue: "sleep must clear the recovering badge for the rebind it abandons — the chain that "
          + "would have cleared it on success is cancelled, so nothing else ever will"))
    }

    // MARK: Per-app routing (T6)

    /// A `.device(id:)` route spins up that app's per-app capture (the resolver is
    /// asked to resolve its process set) and binds the destination device to a
    /// NON-ZERO stream id via the engine's per-app `addOutput(_:streamId:)`.
    @Test func appRouteBindsDeviceToNonZeroStream() async {
        let recorder = ResolveAttemptRecorder()
        let (backend, engine, discovery) = makeBackend(processResolver: AudioProcessResolver(enumerator: recorder))
        defer { backend.stop() }
        let device = ap2Device()
        await startAndDiscover(backend, engine, discovery, device)

        backend.updateAppRoutes([route("com.foo.player", name: "Foo", toDevice: device.id)])

        // The per-app capture spun up for the routed bundle ID (only one bundle
        // id is ever routed in this test, so any resolve attempt is it).
        await pollUntil { recorder.callCount > 0 }
        #expect(recorder.callCount > 0,
                      "the routed app's per-app capture must be started (its process set resolved)")

        // The destination device was bound to a non-zero per-app stream.
        await pollUntil { engine.streamAddCalls.contains { $0.0 == device.outputID && $0.1 >= 1 } }
        let binds = engine.streamAddCalls.filter { $0.0 == device.outputID }
        #expect(binds.count == 1, "device should be bound exactly once")
        #expect(binds.first?.1 ?? 0 >= 1,
                                    "per-app stream id must be >= 1 (0 is the legacy whole-system path)")
    }

    // MARK: T7 — scope transitions across the converging/bindTail seam
    //
    // The two tests below are the whole point of T7 (architecture review defect
    // B). `converging` serializes the whole-system path and `bindTail`
    // serializes the per-app path (stream >= 1); neither knows the other exists,
    // and the engine answers a mismatched-stream `addOutput` on an already-live
    // session with a SILENT no-op. So a device changing SCOPE used to keep
    // streaming its old stream while Swift bookkeeping recorded the new one —
    // shown as routed, audibly dead. `SpyEngine.liveStream(of:)` models that
    // no-op faithfully, so each test genuinely fails without the
    // `boundStreamId` + `rebindOutput` arbitration.

    /// WHOLE-SYSTEM -> PER-APP, same device — via the LEGITIMATE direction.
    ///
    /// SUPERSEDED SCENARIO (roadmap 008): this test originally redirected a device
    /// while it was STILL SELECTED and asserted the session moved to a per-app
    /// stream. The backend now enforces whole-system priority — that redirect is
    /// demoted and never binds at all (`redirectToASelectedDeviceNeverBindsAtAll`
    /// pins the new semantics; `demotedRouteReengagesOnDeselect` pins the
    /// restore), which is the backend enforcement of the UX rule the UI layer
    /// already encodes (clearRoutes + the redirect-menu filter). The
    /// within-transition purpose survives here in the sanctioned order: DESELECT
    /// first, then route — the engine session must genuinely end up on the
    /// per-app stream once whole-system releases the device.
    @Test func deviceMovingFromWholeSystemToPerAppAfterDeselectEndsOnThePerAppStream() async {
        let (backend, engine, discovery) = makeBackend(
            injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo.player"]))
        defer { backend.stop() }
        let device = ap2Device()
        await startAndDiscover(backend, engine, discovery, device)

        // Whole-system first: the device is streaming the system mix on its own stream.
        backend.setOutputSet([device.id])
        await pollUntil { onAWholeSystemStream(engine, device.outputID) }
        #expect(onAWholeSystemStream(engine, device.outputID),
                "precondition: the device must be live on the whole-system stream")

        // Deselect (whole-system releases the device), then redirect an app to it.
        backend.setOutputSet([])
        await pollUntil { engine.liveStream(of: device.outputID) == nil }

        backend.updateAppRoutes([route("com.foo.player", name: "Foo", toDevice: device.id)])

        await pollUntil { onAPerAppStream(engine, device.outputID) }
        let live = engine.liveStream(of: device.outputID)
        #expect(onAPerAppStream(engine, device.outputID),
                """
                after whole-system releases the device, the per-app domain must \
                genuinely own the engine session — it ended on \(live.map(String.init) ?? "nil")
                """)
    }

    /// PER-APP -> WHOLE-SYSTEM, same device: a redirect target (live on a per-app
    /// stream) that is then selected for the whole system must end up with its
    /// ENGINE session on a whole-system stream, which is where the mix is written.
    @Test func deviceMovingFromPerAppToWholeSystemRebindsTheLiveSession() async {
        let (backend, engine, discovery) = makeBackend(
            injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo.player"]))
        defer { backend.stop() }
        let device = ap2Device()
        await startAndDiscover(backend, engine, discovery, device)

        // Per-app first: the device carries one app's redirect on a stream >= 1.
        backend.updateAppRoutes([route("com.foo.player", name: "Foo", toDevice: device.id)])
        await pollUntil { onAPerAppStream(engine, device.outputID) }
        #expect(onAPerAppStream(engine, device.outputID),
                "precondition: the device must be live on a per-app stream")

        // Now select the SAME device for the whole system.
        backend.setOutputSet([device.id])

        await pollUntil { onAWholeSystemStream(engine, device.outputID) }
        #expect(onAWholeSystemStream(engine, device.outputID),
                """
                the engine session must actually MOVE onto the whole-system domain \
                — a silent addOutput no-op leaves the device on its per-app stream \
                while the whole-system mix goes elsewhere and is never heard
                """)
        #expect(engine.rebindCalls.contains { $0.0 == device.outputID && SpyEngine.isWholeSystem($0.1) },
                "the move must go through the engine's serialized rebindOutput, onto a home stream")
    }

    // MARK: Roadmap 008 — scope arbiter (whole-system priority) race tests
    //
    // Every test below names the interleaving it forces and forces it
    // deterministically via a SpyEngine hold hook, an armable PTP gate, or a
    // telemetry-observed classification — never a sleep-as-synchronization.
    // The policy under test: whole-system routing always wins a
    // contested device; the per-app domain yields LOUDLY (telemetry + queryable
    // conflict + `.routedApps` clear + audible fallback into the system mix)
    // and re-engages automatically on deselect.

    /// Test 8 (constraint-2 pin): the single-domain op traces are byte-identical
    /// to the pre-arbiter sequences — zero extra engine ops on either path.
    @Test func wholeSystemOnlyAndPerAppOnlyOpTracesAreUnchanged() async {
        // Whole-system only: select → add + connect-volume seed; deselect → remove.
        do {
            let (backend, engine, discovery) = makeBackend()
            defer { backend.stop() }
            let device = ap2Device()
            await startAndDiscover(backend, engine, discovery, device)
            let raw = device.outputID.rawValue

            backend.setOutputSet([device.id])
            await pollUntil { engine.ops.contains("volume:\(raw)") }
            backend.setOutputSet([])
            await pollUntil { engine.ops.contains("remove:\(raw)") }

            #expect(engine.ops == ["add:\(raw)", "volume:\(raw)", "remove:\(raw)"],
                    "the whole-system-only op trace must be exactly the pre-arbiter sequence")
        }
        // Per-app only: route → streamAdd; unroute → remove.
        do {
            let (backend, engine, discovery) = makeBackend(
                injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo.player"]))
            defer { backend.stop() }
            let device = ap2Device()
            await startAndDiscover(backend, engine, discovery, device)
            let raw = device.outputID.rawValue

            backend.updateAppRoutes([route("com.foo.player", name: "Foo", toDevice: device.id)])
            await pollUntil { onAPerAppStream(engine, device.outputID) }
            let stream = engine.liveStream(of: device.outputID) ?? 0
            backend.updateAppRoutes([])
            await pollUntil { engine.ops.contains("remove:\(raw)") }

            #expect(engine.ops == ["streamAdd:\(raw):\(stream)", "remove:\(raw)"],
                    "the per-app-only op trace must be exactly the pre-arbiter sequence")
        }
    }

    // MARK: Per-app PTP takeover gate (redirect-order bug, PLAN-AIRPLAY-COEXISTENCE.md)
    //
    // The T5+T4 takeover gate originally ran only in `convergeDevice`, which made
    // a redirect ORDER-DEPENDENT: redirect-first (or a redirect right after
    // launch) bound its per-app stream to a clockless receiver — session
    // accepted, audio silent — while select-then-redirect worked because the
    // select had already woken the helper. These pin the fix: every per-app bind
    // runs the same gate, a clockless bind is refused (not silently issued), and
    // a refused redirect self-heals on the next successful takeover.

    /// Redirect-FIRST (nothing selected, the launch/path-1+3 shape): the per-app
    /// bind itself must run the takeover gate — the helper activation must not
    /// depend on a prior Selected-Devices connect.
    @Test func appRouteBindRunsThePTPTakeoverGateItself() async {
        let activator = ScriptedPTPHelperActivator(willWaitForClock: false, outcome: .ready)
        let (backend, engine, discovery) = makeBackend(
            ptpHelperActivator: activator, injectedPerAppCapture: succeedingPerAppCapture())
        defer { backend.stop() }
        let device = ap2Device()
        await startAndDiscover(backend, engine, discovery, device)

        // No setOutputSet — the redirect is the FIRST routing action.
        backend.updateAppRoutes([route("com.foo.player", name: "Foo", toDevice: device.id)])

        await pollUntil { engine.streamAddCalls.contains { $0.0 == device.outputID && $0.1 >= 1 } }
        #expect(engine.streamAddCalls.contains { $0.0 == device.outputID && $0.1 >= 1 },
                "the redirect must bind without any prior Selected-Devices connect")
        #expect(activator.callCount >= 1,
                "the per-app bind must have woken/checked the PTP helper itself")
    }

    /// A clockless verdict must REFUSE the per-app bind — a receiver accepts a
    /// clockless session and plays silence, which is exactly the live bug — and
    /// walk the `.routedApps` claim back so the UI never asserts a stream that
    /// was never established.
    @Test func appRouteBindWithoutClockIsRefusedAndClaimWalkedBack() async {
        let activator = ScriptedPTPHelperActivator(
            willWaitForClock: false, outcome: .needsApproval(.requiresApproval))
        let (backend, engine, discovery) = makeBackend(
            ptpHelperActivator: activator, injectedPerAppCapture: succeedingPerAppCapture())
        defer { backend.stop() }
        let device = ap2Device()
        await startAndDiscover(backend, engine, discovery, device)

        let events = await collect(from: backend) { events in
            events.contains {
                if case .routedApps(let id, let names) = $0 { return id == device.id && names.isEmpty }
                return false
            }
        } after: {
            backend.updateAppRoutes([route("com.foo.player", name: "Foo", toDevice: device.id)])
        }

        #expect(events.contains {
            if case .routedApps(let id, let names) = $0 { return id == device.id && names.isEmpty }
            return false
        }, "the refused bind must clear the .routedApps claim")
        #expect(engine.streamAddCalls.filter { $0.0 == device.outputID }.isEmpty,
                "no per-app stream may be established while the clock is unavailable")
    }

    /// Path 3 end-to-end (redirect, THEN select): a redirect refused clockless
    /// must re-bind BY ITSELF the moment a later Selected-Devices connect wins
    /// the takeover — no route re-pick, no topology change.
    @Test func refusedAppRouteRebindsAfterClockRecovery() async {
        let activator = ScriptedPTPHelperActivator(
            willWaitForClock: false, outcome: .needsApproval(.requiresApproval))
        let (backend, engine, discovery) = makeBackend(
            ptpHelperActivator: activator, injectedPerAppCapture: succeedingPerAppCapture())
        defer { backend.stop() }
        let target = ap2Device()
        await startAndDiscover(backend, engine, discovery, target)
        let selected = ap2Device(id: "AA:BB:CC:DD:EE:02", name: "Era 100")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == selected.id } else { return false } }
        } after: { discovery.fire(.appeared(selected)) }
        await pollUntil { engine.fedIDs.contains(selected.outputID) }

        // 1. Redirect while clockless: refused (claim walked back, binding cleared).
        _ = await collect(from: backend) { events in
            events.contains {
                if case .routedApps(let id, let names) = $0 { return id == target.id && names.isEmpty }
                return false
            }
        } after: {
            backend.updateAppRoutes([route("com.foo.player", name: "Foo", toDevice: target.id)])
        }
        #expect(engine.streamAddCalls.filter { $0.0 == target.outputID }.isEmpty)

        // 2. The clock comes up and the user selects a DIFFERENT main-out device.
        activator.setOutcome(.ready)
        backend.setOutputSet([selected.id])

        // 3. The refused redirect re-binds on its own — the not-ready → ready
        //    edge replays the cached per-app topology.
        await pollUntil { engine.streamAddCalls.contains { $0.0 == target.outputID && $0.1 >= 1 } }
        #expect(engine.streamAddCalls.contains { $0.0 == target.outputID && $0.1 >= 1 },
                "the redirect must re-establish itself once the takeover succeeds, with no user action")
    }

    /// An AirPlay 1 (RAOP) device is a per-app route target: a `.device`
    /// route naming a discovered AP1 device binds a per-app stream to it
    /// exactly like any other engine-driven device. This is safe because the
    /// vendored RAOP sender keys its master sessions on
    /// `(stream_id, quality, encrypt)`
    /// (`AirPlayEngine/Sources/CAirPlayEngine/sender/raop.c:1888-1899`), so
    /// distinct stream ids never share a master session — there is no shared
    /// clock for a per-app rebind to desync.
    @Test func appRouteToAirPlay1OnlyDeviceIsBound() async {
        let (backend, engine, discovery) = makeBackend()
        defer { backend.stop() }
        let device = ap1Device()
        await startAndDiscover(backend, engine, discovery, device)

        backend.updateAppRoutes([route("com.foo.player", name: "Foo", toDevice: device.id)])

        await pollUntil { engine.streamAddCalls.contains { $0.0 == device.outputID } }
        #expect(engine.streamAddCalls.contains { $0.0 == device.outputID },
                     "an AirPlay-1 device must be bound to a per-app stream")
    }

    // MARK: Per-app routing to a saved GROUP

    /// A group route reaches EVERY eligible member — one app, two receivers,
    /// each bound to a per-app stream.
    @Test func groupRouteBindsEveryEligibleMember() async {
        let (backend, engine, discovery) = makeBackend(
            injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo.player"]))
        defer { backend.stop() }
        let kitchen = ap2Device(id: "AA:BB:CC:DD:EE:01", name: "Kitchen")
        let hall = ap2Device(id: "AA:BB:CC:DD:EE:02", name: "Hall")
        await startAndDiscoverPair(backend, engine, discovery, kitchen, hall)

        backend.updateAppRoutes(
            [groupRoute("com.foo.player", name: "Foo", toGroup: "downstairs")],
            groupTargets: ["downstairs": GroupRouteTarget(
                memberVolumes: [kitchen.id: 100, hall.id: 100])])

        await pollUntil {
            engine.streamAddCalls.contains { $0.0 == kitchen.outputID && $0.1 >= 1 }
                && engine.streamAddCalls.contains { $0.0 == hall.outputID && $0.1 >= 1 }
        }
        #expect(engine.streamAddCalls.filter { $0.0 == kitchen.outputID }.count == 1)
        #expect(engine.streamAddCalls.filter { $0.0 == hall.outputID }.count == 1)
    }

    /// Main Out claiming ONE member does not kill the route — the app keeps
    /// playing on the group's remaining speakers (partial subtraction).
    @Test func groupRouteSurvivesMainOutClaimingOneMember() async {
        let (backend, engine, discovery) = makeBackend(
            injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo.player"]))
        defer { backend.stop() }
        let kitchen = ap2Device(id: "AA:BB:CC:DD:EE:01", name: "Kitchen")
        let hall = ap2Device(id: "AA:BB:CC:DD:EE:02", name: "Hall")
        await startAndDiscoverPair(backend, engine, discovery, kitchen, hall)
        // Whole-system routing takes the kitchen: the senior claim.
        backend.setOutputSet([kitchen.id])

        backend.updateAppRoutes(
            [groupRoute("com.foo.player", name: "Foo", toGroup: "downstairs")],
            groupTargets: ["downstairs": GroupRouteTarget(
                memberVolumes: [kitchen.id: 100, hall.id: 100])])

        await pollUntil { engine.streamAddCalls.contains { $0.0 == hall.outputID && $0.1 >= 1 } }
        #expect(engine.streamAddCalls.contains { $0.0 == hall.outputID && $0.1 >= 1 },
                "the free member still carries the app")
        #expect(!engine.streamAddCalls.contains { $0.0 == kitchen.outputID && $0.1 >= 1 },
                "the claimed member is never bound to a per-app stream")
    }

    /// A group whose every member is claimed leaves nothing to stream to, so
    /// the route reads as effective-`.noRedirect` and the app goes back into
    /// the whole-system mix — same landing an unreachable single target gets.
    @Test func groupRouteWithEveryMemberClaimedBindsNothing() async {
        let (backend, engine, discovery) = makeBackend(
            injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo.player"]))
        defer { backend.stop() }
        let kitchen = ap2Device(id: "AA:BB:CC:DD:EE:01", name: "Kitchen")
        await startAndDiscover(backend, engine, discovery, kitchen)
        backend.setOutputSet([kitchen.id])

        backend.updateAppRoutes(
            [groupRoute("com.foo.player", name: "Foo", toGroup: "downstairs")],
            groupTargets: ["downstairs": GroupRouteTarget(memberVolumes: [kitchen.id: 100])])

        // A per-app bind runs on `bindTail`; the selection's own add is a converge.
        await awaitConvergesSettled(backend)
        await awaitBindsSettled(backend)
        #expect(!engine.streamAddCalls.contains { $0.0 == kitchen.outputID && $0.1 >= 1 })
    }

    /// The other half of the same live bug: Main Out RELEASING the group's
    /// speakers must re-engage the route by itself. The selection-edge replay
    /// matched `.device` routes only, so a group-routed app demoted while its
    /// speakers carried the main mix stayed demoted after they were let go —
    /// the route reads as routed in the UI and plays nowhere.
    @Test func groupRouteReEngagesWhenMainOutReleasesItsMembers() async {
        let (backend, engine, discovery) = makeBackend(
            injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo.player"]))
        defer { backend.stop() }
        let kitchen = ap2Device(id: "AA:BB:CC:DD:EE:96", name: "Kitchen")
        await startAndDiscover(backend, engine, discovery, kitchen)
        backend.setOutputSet([kitchen.id])

        backend.updateAppRoutes(
            [groupRoute("com.foo.player", name: "Foo", toGroup: "groupy")],
            groupTargets: ["groupy": GroupRouteTarget(memberVolumes: [kitchen.id: 100])])
        await pollUntil { backend.test_scopeConflict(deviceID: kitchen.id) != nil }

        // Main Out lets the speaker go. Nothing edits the route table.
        backend.setOutputSet([])

        await pollUntil { engine.streamAddCalls.contains { $0.0 == kitchen.outputID && $0.1 >= 1 } }
        #expect(engine.streamAddCalls.contains { $0.0 == kitchen.outputID && $0.1 >= 1 },
                "the released speaker must pick the group route back up with no user action")
    }

    /// Editing the group — here, dropping a member — re-runs the effective-route
    /// pass with an UNCHANGED route table and unbinds the speaker that left.
    @Test func editingTheGroupRedrivesTheRouteWithNoRouteTableChange() async {
        let (backend, engine, discovery) = makeBackend(
            injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo.player"]))
        defer { backend.stop() }
        let kitchen = ap2Device(id: "AA:BB:CC:DD:EE:01", name: "Kitchen")
        let hall = ap2Device(id: "AA:BB:CC:DD:EE:02", name: "Hall")
        await startAndDiscoverPair(backend, engine, discovery, kitchen, hall)
        let routes = [groupRoute("com.foo.player", name: "Foo", toGroup: "downstairs")]

        backend.updateAppRoutes(routes, groupTargets: ["downstairs": GroupRouteTarget(
            memberVolumes: [kitchen.id: 100, hall.id: 100])])
        await pollUntil { engine.streamAddCalls.contains { $0.0 == hall.outputID } }

        // Same routes; the GROUP lost the hall.
        backend.updateAppRoutes(routes, groupTargets: ["downstairs": GroupRouteTarget(
            memberVolumes: [kitchen.id: 100])])

        await pollUntil { engine.removedIDs.contains(hall.outputID) }
        #expect(engine.removedIDs.contains(hall.outputID),
                "a member leaving the group must release its per-app stream")
        #expect(!engine.removedIDs.contains(kitchen.outputID),
                "the remaining member keeps streaming")
        #expect(engine.streamAddCalls.filter { $0.0 == kitchen.outputID }.count == 1,
                "the surviving member must not be rebound for someone else's departure")
    }

    /// LIVE BUG (2026-08-29): a group route showed as routed in the popover —
    /// the redirect popup read "→ Groupy", both members wore the app's FEED
    /// pill — while no audio came out of either speaker. The topology tests
    /// above stop at `addOutput(_:streamId:)`; nothing pushed real captured
    /// buffers through a GROUP route the way
    /// `crossStreamNoLeakageThroughFullBackendPipeline` does for a `.device`
    /// route. This closes that: both members bound to ONE shared stream, and
    /// the app's actual audio reaching `engine.write` on it.
    @Test func groupRouteCarriesAudioToEveryMemberThroughFullPipeline() async {
        let registry = TapRegistry()
        let perAppCapture = registeringPerAppCapture(
            muteBehavior: .mutedWhenTapped, bundleIDs: ["com.foo.player"], into: registry)
        let (backend, engine, discovery) = makeBackend(injectedPerAppCapture: perAppCapture)
        defer { backend.stop() }
        let mixer = ap2Device(id: "AA:BB:CC:DD:EE:90", name: "Mixer")
        let move = ap2Device(id: "AA:BB:CC:DD:EE:91", name: "Move 2")
        await startAndDiscoverPair(backend, engine, discovery, mixer, move)

        backend.updateAppRoutes(
            [groupRoute("com.foo.player", name: "Foo", toGroup: "groupy")],
            groupTargets: ["groupy": GroupRouteTarget(
                memberVolumes: [mixer.id: 100, move.id: 100])])

        await pollUntil {
            engine.streamAddCalls.contains { $0.0 == mixer.outputID && $0.1 >= 1 }
                && engine.streamAddCalls.contains { $0.0 == move.outputID && $0.1 >= 1 }
        }
        guard let streamOnMixer = engine.streamAddCalls.first(where: { $0.0 == mixer.outputID })?.1,
              let streamOnMove = engine.streamAddCalls.first(where: { $0.0 == move.outputID })?.1
        else {
            Issue.record("both group members must be bound to a per-app stream")
            return
        }
        #expect(streamOnMixer == streamOnMove,
                "members fed the same app at the same level share ONE mixed stream")

        // The route must also START the app's capture — no tap, no buffers, and
        // the speakers stay silent however well-bound they are.
        await pollUntil {
            if case .capturing = perAppCapture.state(for: "com.foo.player") { return true }
            return false
        }
        guard let tap = registry.tap(for: "com.foo.player") else {
            Issue.record("a group route must start the routed app's per-app capture")
            return
        }

        tap.push(fingerprintedBuffer(fill: 0xAA, frames: 1000, atSecond: 1))
        await pollUntil { engine.rawWriteCalls.contains { $0.streamId == streamOnMixer } }
        #expect(engine.rawWriteCalls.contains { $0.streamId == streamOnMixer && !$0.pcm.isEmpty },
                "the routed app's audio must reach the engine on the group's stream")
    }

    /// The same live bug, one layer UP: the group targets are resolved the way
    /// the app itself resolves them (`AppRoutingController.resolveGroupTargets`
    /// over the backend's OWN fleet — `AppDelegate.pushAppRoutesToBackend`'s
    /// exact expression) rather than hand-written by the test. A saved group
    /// whose members are real discovered devices must still reach both of them.
    @Test func groupRouteResolvedFromTheRealFleetStillReachesBothMembers() async {
        let (backend, engine, discovery) = makeBackend(
            injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo.player"]))
        defer { backend.stop() }
        let mixerSpeaker = ap2Device(id: "AA:BB:CC:DD:EE:92", name: "Mixer")
        let move = ap2Device(id: "AA:BB:CC:DD:EE:93", name: "Move 2")
        await startAndDiscoverPair(backend, engine, discovery, mixerSpeaker, move)

        let saved = Group(id: "groupy", name: "Groupy",
                          memberIDs: [mixerSpeaker.id, move.id],
                          memberVolumes: [mixerSpeaker.id: 100, move.id: 100])
        let routing = AppRoutingController(
            store: AppRouteStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)), loadPersisted: false)
        routing.addRoute(bundleID: "com.foo.player", displayName: "Foo")
        routing.setDestination(.group(id: saved.id), for: "com.foo.player")

        backend.updateAppRoutes(
            routing.appRoutes, excludedBundleIDs: [],
            groupTargets: AppRoutingController.resolveGroupTargets(
                [saved], devices: backend.devices))

        await pollUntil {
            engine.streamAddCalls.contains { $0.0 == mixerSpeaker.outputID && $0.1 >= 1 }
                && engine.streamAddCalls.contains { $0.0 == move.outputID && $0.1 >= 1 }
        }
        #expect(engine.streamAddCalls.contains { $0.0 == mixerSpeaker.outputID && $0.1 >= 1 },
                "a group route resolved against the real fleet must bind every member")
        #expect(engine.streamAddCalls.contains { $0.0 == move.outputID && $0.1 >= 1 },
                "a group route resolved against the real fleet must bind every member")
    }

    /// A route reverting to `.currentDevice` tears the capture bookkeeping down and
    /// releases the device's stream binding (a `removeOutput`), and no per-app stream
    /// remains bound.
    @Test func routeRevertReleasesStreamBinding() async {
        let (backend, engine, discovery) = makeBackend()
        defer { backend.stop() }
        let device = ap2Device()
        await startAndDiscover(backend, engine, discovery, device)

        backend.updateAppRoutes([route("com.foo.player", name: "Foo", toDevice: device.id)])
        await pollUntil { engine.streamAddCalls.contains { $0.0 == device.outputID } }

        // Revert the app to local playback (no device route).
        backend.updateAppRoutes([
            AppRoute(bundleID: "com.foo.player", displayName: "Foo", destination: .currentDevice)
        ])

        // The device's per-app session was torn down (stop → nothing re-added).
        await pollUntil { engine.removedIDs.contains(device.outputID) }
        #expect(engine.removedIDs.contains(device.outputID),
                      "reverting to .currentDevice must release the device's stream binding")
        // Exactly one bind ever happened; it wasn't re-added after the release.
        #expect(engine.streamAddCalls.filter { $0.0 == device.outputID }.count == 1,
                       "no new stream bind after the revert")
    }

    /// A route reverting to `.noRedirect` (the new default/unset state) tears
    /// the capture bookkeeping down identically to reverting to `.currentDevice`
    /// — same `removeOutput`, no new stream bind.
    @Test func routeRevertToNoRedirectReleasesStreamBindingJustLikeCurrentDevice() async {
        let (backend, engine, discovery) = makeBackend()
        defer { backend.stop() }
        let device = ap2Device()
        await startAndDiscover(backend, engine, discovery, device)

        backend.updateAppRoutes([route("com.foo.player", name: "Foo", toDevice: device.id)])
        await pollUntil { engine.streamAddCalls.contains { $0.0 == device.outputID } }

        // Revert the app to local playback via the NEW default state.
        backend.updateAppRoutes([
            AppRoute(bundleID: "com.foo.player", displayName: "Foo", destination: .noRedirect)
        ])

        await pollUntil { engine.removedIDs.contains(device.outputID) }
        #expect(engine.removedIDs.contains(device.outputID),
                      "reverting to .noRedirect must release the device's stream binding")
        #expect(engine.streamAddCalls.filter { $0.0 == device.outputID }.count == 1,
                       "no new stream bind after the revert")
    }

    /// Two different apps routed to two different devices get two DISTINCT non-zero
    /// stream ids, each bound to its own device.
    @Test func twoAppsTwoDevicesDistinctStreams() async {
        let (backend, engine, discovery) = makeBackend()
        defer { backend.stop() }
        let devA = ap2Device(id: "AA:BB:CC:DD:EE:01", name: "Speaker A")
        let devB = ap2Device(id: "AA:BB:CC:DD:EE:02", name: "Speaker B")
        await startAndDiscover(backend, engine, discovery, devA)
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == devB.id } else { return false } }
        } after: { discovery.fire(.appeared(devB)) }
        await pollUntil { engine.fedIDs.contains(devB.outputID) }

        backend.updateAppRoutes([
            route("com.foo", name: "Foo", toDevice: devA.id),
            route("com.bar", name: "Bar", toDevice: devB.id),
        ])

        await pollUntil {
            engine.streamAddCalls.contains { $0.0 == devA.outputID }
                && engine.streamAddCalls.contains { $0.0 == devB.outputID }
        }
        let sA = engine.streamAddCalls.first { $0.0 == devA.outputID }?.1
        let sB = engine.streamAddCalls.first { $0.0 == devB.outputID }?.1
        #expect(sA != nil); #expect(sB != nil)
        #expect(sA ?? 0 >= 1)
        #expect(sB ?? 0 >= 1)
        #expect(sA != sB, "distinct app-sets on distinct devices must get distinct stream ids")
    }

    /// `.routedApps` fires with the destination device + the routed app's display
    /// name on a route change, and fires AGAIN with the updated app list when a
    /// second app is added to the same device.
    ///
    /// Uses `workingPerAppCapture()` (T8), not the default empty-`processResolver`
    /// setup: `.routedApps` now reflects apps that are ACTUALLY capturing, not just
    /// routed intent (T8 excludes a `.failed` bundle ID — e.g. `.processNotYetAudible`,
    /// which the default setup always hits immediately — from the mixer topology so
    /// a silent app is never claimed as streaming). This test verifies the
    /// event-firing/topology logic under the condition it's meant to hold for: the
    /// capture actually succeeds.
    @Test func routedAppsEventFiresAndUpdates() async {
        let (backend, engine, discovery) = makeBackend(injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo", "com.bar"]))
        defer { backend.stop() }
        let device = ap2Device()
        await startAndDiscover(backend, engine, discovery, device)

        // First route: one app → the device.
        let first = await collect(from: backend) { events in
            events.contains {
                if case .routedApps(let id, let names) = $0 { return id == device.id && names == ["Foo"] }
                return false
            }
        } after: { backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)]) }
        #expect(first.contains {
            if case .routedApps(let id, let names) = $0 { return id == device.id && names == ["Foo"] }
            return false
        }, "routedApps must carry the device id and the routed app's display name")

        // Add a second app to the SAME device → the map updates (sorted names).
        let second = await collect(from: backend) { events in
            events.contains {
                if case .routedApps(let id, let names) = $0 { return id == device.id && names == ["Bar", "Foo"] }
                return false
            }
        } after: {
            backend.updateAppRoutes([
                route("com.foo", name: "Foo", toDevice: device.id),
                route("com.bar", name: "Bar", toDevice: device.id),
            ])
        }
        #expect(second.contains {
            if case .routedApps(let id, let names) = $0 { return id == device.id && names == ["Bar", "Foo"] }
            return false
        }, "routedApps must re-fire with the updated, sorted app list when the mapping changes")
    }

    /// Per-app routing is ADDITIVE: an app route neither issues a legacy
    /// (stream_id 0) `addOutput` nor touches the whole-system Selected Devices set —
    /// only the per-app `addOutput(_:streamId:)` path runs.
    @Test func appRouteDoesNotTouchLegacyOutputSet() async {
        let (backend, engine, discovery) = makeBackend()
        defer { backend.stop() }
        let device = ap2Device()
        await startAndDiscover(backend, engine, discovery, device)

        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])
        await pollUntil { engine.streamAddCalls.contains { $0.0 == device.outputID } }

        // The legacy stream_id-0 path was never invoked for this device.
        #expect(!(engine.addedIDs.contains(device.outputID)),
                       "an app route must NOT go through the legacy addOutput(_:) path (that's T7's union, out of scope for T6)")
        // And the device is not reported selected (redirect targets stay out of the
        // Selected Devices set — AGENTS.md invariant).
        #expect(!(backend.devices.first { $0.id == device.id }?.isSelected ?? true),
                       "a redirect target must not be marked isSelected by the per-app path")
    }

    /// D4-best-effort's engine failure was previously swallowed with `try?` in
    /// `performBindOp`, so a per-app bind that genuinely fails at the engine left
    /// the UI's `.routedApps` claim (published purely from mixer TOPOLOGY by
    /// `handleDestinationSetsChanged`, ahead of and independent from whether the
    /// engine call underneath succeeds) standing — the teal dot + "streaming Foo"
    /// sublabel kept claiming a session that was never actually established.
    /// `handleBindFailure` now walks that claim back to empty on a failed bind,
    /// mirroring exactly the clear `handleDestinationSetsChanged` emits when a
    /// device legitimately loses its stream.
    @Test func failedBindEmitsRoutedAppsClearInsteadOfFalselyClaimingStream() async {
        let (backend, engine, discovery) = makeBackend(injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo"]))
        defer { backend.stop() }
        let device = ap2Device()
        await startAndDiscover(backend, engine, discovery, device)

        // Force the per-app engine bind to throw for this device.
        engine.addFailures = [device.outputID.rawValue]

        let events = await collect(from: backend) { events in
            events.contains {
                if case .routedApps(let id, let names) = $0 { return id == device.id && names.isEmpty }
                return false
            }
        } after: {
            backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])
        }

        #expect(events.contains {
      if case .routedApps(let id, let names) = $0 { return id == device.id && names == ["Foo"] }
      return false
  }, "topology-driven .routedApps still fires first, purely from mixer intent")
        #expect(events.contains {
      if case .routedApps(let id, let names) = $0 { return id == device.id && names.isEmpty }
      return false
  }, "a bind that fails at the engine must clear .routedApps back to empty, not leave it falsely claiming a stream")

        // Confirm the engine bind attempt actually happened (and, by construction
        // of this test's `addFailures`, failed).
        await pollUntil { engine.streamAddCalls.contains { $0.0 == device.outputID } }
    }

    /// Same fallback for the REBIND path: a membership change that reassigns a
    /// device to a new per-app stream (here, one of two sibling apps sharing a
    /// device's stream terminates — see
    /// `testAppTerminatedMidStreamRebindsDeviceToSurvivingSiblingsStream` for the
    /// happy-path version of this exact setup) can also fail at the engine. The
    /// device must fall back to an empty `.routedApps` claim rather than keep
    /// asserting the surviving app's stream.
    @Test func failedRebindEmitsRoutedAppsClearInsteadOfFalselyClaimingStream() async {
        let (backend, engine, discovery) = makeBackend(injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo", "com.bar"]))
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:92", name: "Rebind Fail Speaker")
        await startAndDiscover(backend, engine, discovery, device)

        _ = await collect(from: backend) { events in
            events.contains {
                if case .routedApps(let id, let names) = $0 { return id == device.id && names == ["Bar", "Foo"] }
                return false
            }
        } after: {
            backend.updateAppRoutes([
                route("com.foo", name: "Foo", toDevice: device.id),
                route("com.bar", name: "Bar", toDevice: device.id),
            ])
        }
        await pollUntil { engine.streamAddCalls.contains { $0.0 == device.outputID } }

        // Now force the rebind's re-add (Foo's termination reassigns the device
        // to Bar-only's fresh stream) to fail at the engine.
        engine.addFailures = [device.outputID.rawValue]

        let afterTermination = await collect(from: backend) { events in
            events.contains {
                if case .routedApps(let id, let names) = $0 { return id == device.id && names.isEmpty }
                return false
            }
        } after: { backend.handleAppTerminated(bundleID: "com.foo") }

        #expect(afterTermination.contains {
      if case .routedApps(let id, let names) = $0 { return id == device.id && names == ["Bar"] }
      return false
  }, "topology still updates to the surviving app first, purely from mixer intent")
        #expect(afterTermination.contains {
      if case .routedApps(let id, let names) = $0 { return id == device.id && names.isEmpty }
      return false
  }, "a rebind that fails at the engine must clear .routedApps back to empty, not leave it falsely claiming Bar's stream")

    }

    // MARK: T10 cross-component gap coverage
    //
    // The T6/T7 tests above prove routing TOPOLOGY (which streamId a device is
    // bound to) at the NativeBackend level, and AppRouteMixerTests/
    // MultiStreamWriteRoutingTests separately prove sample-accurate mixing and
    // C-level write isolation in ISOLATION. Nothing previously pushed real
    // captured buffers through the FULL NativeBackend chain (PerAppCaptureCoordinator
    // -> AppRouteMixer -> engine.write) or exercised the real NativeCaptureCoordinator
    // through NativeBackend.updateAppRoutes (as opposed to calling
    // NativeCaptureCoordinator.updateRouting directly, which NativeCaptureCoordinatorTests
    // already does at that single-component level).

    /// Headline invariant 1, at the FULL NativeBackend level: two apps routed to
    /// two different devices get two independent streams, and pushing distinctly
    /// FINGERPRINTED content into each app's own tap proves the content that
    /// reaches `engine.write` for one stream never contains so much as a byte of
    /// the other stream's content. Exercises the real wiring
    /// (`perAppCapture.onBuffer` -> `routeMixer.handleBuffer` -> `onMixedBuffer`
    /// -> `engine.write(pcm:streamId:pts:)`), including the real production
    /// `AppRouteMixer` (real `AVFormatConverter`, not the mixer unit tests'
    /// injected identity converter).
    @Test func crossStreamNoLeakageThroughFullBackendPipeline() async {
        let registry = TapRegistry()
        let perAppCapture = PerAppCaptureCoordinator(
            makeTap: {
                let tap = BundleTaggingTap()
                tap.onRegister = { bundleID in registry.register(bundleID, tap) }
                return tap
            },
            processResolver: singleProcessResolver(["com.a": 4242, "com.b": 4243]),
            muteBehavior: .mutedWhenTapped)
        let (backend, engine, discovery) = makeBackend(injectedPerAppCapture: perAppCapture)
        defer { backend.stop() }

        let devA = ap2Device(id: "AA:BB:CC:DD:EE:60", name: "Speaker A")
        let devB = ap2Device(id: "AA:BB:CC:DD:EE:61", name: "Speaker B")
        await startAndDiscover(backend, engine, discovery, devA)
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == devB.id } else { return false } }
        } after: { discovery.fire(.appeared(devB)) }
        await pollUntil { engine.fedIDs.contains(devB.outputID) }

        backend.updateAppRoutes([
            route("com.a", name: "A", toDevice: devA.id),
            route("com.b", name: "B", toDevice: devB.id),
        ])

        await pollUntil {
            engine.streamAddCalls.contains { $0.0 == devA.outputID }
                && engine.streamAddCalls.contains { $0.0 == devB.outputID }
        }
        let streamA = engine.streamAddCalls.first { $0.0 == devA.outputID }!.1
        let streamB = engine.streamAddCalls.first { $0.0 == devB.outputID }!.1
        #expect(streamA != streamB)

        // Wait for BOTH per-app taps to actually be capturing before pushing —
        // the mixer only learns a converter (and can accept buffers) on the
        // `.capturing` transition.
        await pollUntil {
            if case .capturing = perAppCapture.state(for: "com.a"),
               case .capturing = perAppCapture.state(for: "com.b") { return true }
            return false
        }
        guard let tapA = registry.tap(for: "com.a"), let tapB = registry.tap(for: "com.b") else {
            Issue.record("both per-app taps must have registered themselves by the time capture started")
            return
        }

        // Distinct fingerprinted content, well over the mixer's 441-frame hold
        // window so most of each buffer auto-drains without an explicit flush.
        tapA.push(fingerprintedBuffer(fill: 0xAA, frames: 1000, atSecond: 1))
        tapB.push(fingerprintedBuffer(fill: 0xBB, frames: 1000, atSecond: 1))

        await pollUntil {
            engine.rawWriteCalls.contains { $0.streamId == streamA }
                && engine.rawWriteCalls.contains { $0.streamId == streamB }
        }

        let writesToA = engine.rawWriteCalls.filter { $0.streamId == streamA }
        let writesToB = engine.rawWriteCalls.filter { $0.streamId == streamB }
        #expect(!(writesToA.isEmpty), "app A's stream must have received mixed audio")
        #expect(!(writesToB.isEmpty), "app B's stream must have received mixed audio")
        #expect(writesToA.allSatisfy { !$0.pcm.contains(0xBB) },
                      "app B's content (0xBB) must NEVER appear in app A's stream write")
        #expect(writesToB.allSatisfy { !$0.pcm.contains(0xAA) },
                      "app A's content (0xAA) must NEVER appear in app B's stream write")
    }

    /// Headline invariant 2, through the FULL `updateAppRoutes` call (not a
    /// direct `NativeCaptureCoordinator.updateRouting` call, which
    /// `NativeCaptureCoordinatorTests.testDeviceRoutedAppPIDNeverLeaksIntoSystemMix`
    /// already covers at that single-component level). Also the composite
    /// scenario the plan calls out: a "Selected Devices" whole-system capture is
    /// ALREADY ACTIVE when an app gets individually routed to its own device —
    /// both streams must coexist, and the routed app's pid must drop out of the
    /// whole-system tap's exclusion-blind spot without disturbing the
    /// whole-system stream's own device.
    @Test func updateAppRoutesExcludesRoutedAppFromSystemMixWhileSelectedDevicesActive() async {
        let resolver = singleProcessResolver(["com.routed": 111, "com.other": 222])
        let (backend, engine, discovery) = makeBackend(processResolver: resolver)
        let tap = RecordingSystemTap()
        let coordinator = NativeCaptureCoordinator(
            makeTap: { tap }, sink: NoOpSink(), makeConverter: { _ in PassthroughConverter() },
            processResolver: resolver, muteBehavior: .mutedWhenTapped)
        backend.captureCoordinator = coordinator
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let systemDevice = ap2Device(id: "AA:BB:CC:DD:EE:62", name: "Whole System Speaker")
        await startAndDiscover(backend, engine, discovery, systemDevice)

        // Selected Devices active BEFORE any per-app route: the whole-system tap
        // starts capturing with nobody excluded.
        backend.setOutputSet([systemDevice.id])
        await pollUntil { tap.createCount >= 1 }
        #expect(tap.excludedProcessObjectIDs == [], "nothing routed yet -> the system mix must include every app")

        // NOW route one app to its OWN device while Selected Devices stays active.
        let routedDevice = ap2Device(id: "AA:BB:CC:DD:EE:63", name: "Per-App Target")
        await startAndDiscover(backend, engine, discovery, routedDevice)
        backend.updateAppRoutes([route("com.routed", name: "Routed App", toDevice: routedDevice.id)])

        await pollUntil { tap.excludedProcessObjectIDs.contains(111) }
        #expect(tap.excludedProcessObjectIDs == [111],
                       "the individually-routed app's process object must be excluded from the whole-system tap — through the FULL updateAppRoutes call, not a direct coordinator call — while an unrouted app's process object stays included")

        // Both streams coexist: the per-app path bound its own dedicated stream…
        await pollUntil { engine.streamAddCalls.contains { $0.0 == routedDevice.outputID } }
        #expect(engine.streamAddCalls.contains { $0.0 == routedDevice.outputID })
        // …and the whole-system stream (stream_id 0) is still streaming to ITS
        // device throughout — the routed app's exclusion never touched it.
        #expect(engine.addedIDs.contains(systemDevice.outputID),
                      "the whole-system stream must keep streaming to its own device the whole time")
    }

    /// Plan item: 3+ apps across 2+ devices, with two devices sharing an
    /// IDENTICAL app-set (so they must be bound to the SAME non-zero stream_id —
    /// `AppRouteMixer.DestinationSet.deviceIDs` fanning out to more than one
    /// device), a third device with a distinct app-set (its own stream), and a
    /// `.noRedirect` app in the same table. `AppRouteMixerTests.
    /// testDevicesWithIdenticalMembershipShareOneStream` proves the TOPOLOGY math
    /// for shared membership in isolation; nothing previously proved
    /// `NativeBackend` actually issues `addOutput(_:streamId:)` with the SAME
    /// stream_id to BOTH devices of a shared set (`testTwoAppsTwoDevicesDistinctStreams`
    /// only covers the DISTINCT-streams shape) — this closes that.
    ///
    /// (Two devices sharing an app-set requires the same bundle ID to appear
    /// twice with two different `.device` destinations — `AppRoutingController`
    /// never produces that shape itself, since it holds one route per bundle ID,
    /// but `NativeBackend.updateAppRoutes` doesn't require or enforce that
    /// invariant on its input, so this is still a real robustness property of
    /// the seam, exercised the same way `AppRouteMixerTests` exercises it.)
    @Test func multiAppMultiDeviceSharedStreamAndNoRedirectCoexist() async {
        let (backend, engine, discovery) = makeBackend(injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo", "com.bar", "com.baz"]))
        defer { backend.stop() }

        let devA = ap2Device(id: "AA:BB:CC:DD:EE:70", name: "Kitchen")
        let devB = ap2Device(id: "AA:BB:CC:DD:EE:71", name: "Kitchen Extra")
        let devC = ap2Device(id: "AA:BB:CC:DD:EE:72", name: "Office")
        await startAndDiscover(backend, engine, discovery, devA)
        for dev in [devB, devC] {
            _ = await collect(from: backend) { events in
                events.contains { if case .deviceAdded(let d) = $0 { return d.id == dev.id } else { return false } }
            } after: { discovery.fire(.appeared(dev)) }
        }
        await pollUntil { engine.fedIDs.contains(devB.outputID) && engine.fedIDs.contains(devC.outputID) }

        // Foo + Bar -> BOTH devA and devB (identical app-set => shared stream).
        // Baz -> devC alone (distinct app-set => its own stream).
        // Zoom stays .noRedirect (the tri-state default) — must never bind or appear.
        backend.updateAppRoutes([
            route("com.foo", name: "Foo", toDevice: devA.id),
            route("com.bar", name: "Bar", toDevice: devA.id),
            route("com.foo", name: "Foo", toDevice: devB.id),
            route("com.bar", name: "Bar", toDevice: devB.id),
            route("com.baz", name: "Baz", toDevice: devC.id),
            AppRoute(bundleID: "us.zoom.xos", displayName: "Zoom", destination: .noRedirect),
        ])

        await pollUntil {
            engine.streamAddCalls.contains { $0.0 == devA.outputID }
                && engine.streamAddCalls.contains { $0.0 == devB.outputID }
                && engine.streamAddCalls.contains { $0.0 == devC.outputID }
        }
        let streamA = engine.streamAddCalls.first { $0.0 == devA.outputID }!.1
        let streamB = engine.streamAddCalls.first { $0.0 == devB.outputID }!.1
        let streamC = engine.streamAddCalls.first { $0.0 == devC.outputID }!.1
        #expect(streamA == streamB,
                       "two devices with the identical routed app-set must share ONE stream_id")
        #expect(streamA != streamC, "a distinct app-set must get a distinct stream_id")

        // Zoom (.noRedirect) never gets a stream binding of its own — the only
        // stream ids ever bound are the two above.
        let allStreams = Set(engine.streamAddCalls.map(\.1))
        #expect(allStreams == [streamA, streamC])
    }

    /// T8 lifecycle edge case, MULTI-APP scenario (the existing T8 coverage only
    /// exercises this with a single routed app): two apps share a device (one
    /// stream); one app's process quits mid-stream. The device must REBIND
    /// (stop -> re-add) to a fresh stream containing only the surviving app —
    /// not simply unbind — and `.routedApps` must drop the terminated app's name
    /// while keeping the survivor's.
    @Test func appTerminatedMidStreamRebindsDeviceToSurvivingSiblingsStream() async throws {
        let (backend, engine, discovery) = makeBackend(injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo", "com.bar"]))
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:80", name: "Shared Speaker")
        await startAndDiscover(backend, engine, discovery, device)

        _ = await collect(from: backend) { events in
            events.contains {
                if case .routedApps(let id, let names) = $0 { return id == device.id && names == ["Bar", "Foo"] }
                return false
            }
        } after: {
            backend.updateAppRoutes([
                route("com.foo", name: "Foo", toDevice: device.id),
                route("com.bar", name: "Bar", toDevice: device.id),
            ])
        }
        // `.routedApps` is emitted on stateQueue but the engine bind runs later on
        // the bindTail FIFO, so the event alone doesn't imply the addOutput landed.
        await pollUntil { engine.streamAddCalls.contains { $0.0 == device.outputID } }
        let firstStream = try #require(engine.streamAddCalls.first { $0.0 == device.outputID }).1

        // Foo's process quits mid-stream.
        let afterTermination = await collect(from: backend) { events in
            events.contains {
                if case .routedApps(let id, let names) = $0 { return id == device.id && names == ["Bar"] }
                return false
            }
        } after: { backend.handleAppTerminated(bundleID: "com.foo") }

        #expect(afterTermination.contains {
            if case .routedApps(let id, let names) = $0 { return id == device.id && names == ["Bar"] }
            return false
        }, "the terminated app must drop out of .routedApps while the surviving sibling stays")

        await pollUntil { engine.streamAddCalls.filter { $0.0 == device.outputID }.count >= 2 }
        let binds = engine.streamAddCalls.filter { $0.0 == device.outputID }
        #expect(binds.count == 2, "a membership change rebinds the device: stop, then re-add")
        #expect(binds.last?.1 != firstStream,
                          "the surviving-only app-set is a different signature and must get a fresh stream id")
        #expect(engine.removedIDs.contains(device.outputID),
                      "the old (two-app) session must be torn down before the rebind")
    }

    /// T8 lifecycle edge case, cross-device isolation: an app routed to device A
    /// quits mid-stream while a sibling app is independently routed to device B.
    /// The unrelated device's binding must be completely undisturbed.
    @Test func appTerminatedOnOneDeviceDoesNotAffectSiblingAppOnAnotherDevice() async {
        let (backend, engine, discovery) = makeBackend(injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo", "com.bar"]))
        defer { backend.stop() }
        let devA = ap2Device(id: "AA:BB:CC:DD:EE:81", name: "Speaker A")
        let devB = ap2Device(id: "AA:BB:CC:DD:EE:82", name: "Speaker B")
        await startAndDiscover(backend, engine, discovery, devA)
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == devB.id } else { return false } }
        } after: { discovery.fire(.appeared(devB)) }
        await pollUntil { engine.fedIDs.contains(devB.outputID) }

        backend.updateAppRoutes([
            route("com.foo", name: "Foo", toDevice: devA.id),
            route("com.bar", name: "Bar", toDevice: devB.id),
        ])
        await pollUntil {
            engine.streamAddCalls.contains { $0.0 == devA.outputID }
                && engine.streamAddCalls.contains { $0.0 == devB.outputID }
        }

        backend.handleAppTerminated(bundleID: "com.foo")
        await pollUntil { engine.removedIDs.contains(devA.outputID) }

        // devB's binding must be completely untouched: exactly one bind, no removal.
        #expect(engine.streamAddCalls.filter { $0.0 == devB.outputID }.count == 1,
                       "an unrelated app's termination must not perturb a sibling device's binding")
        #expect(!(engine.removedIDs.contains(devB.outputID)),
                       "device B must never be torn down by device A's app terminating")
    }

    // MARK: T4 terminate → relaunch cycle

    /// T4 bug fix: `handleAppTerminated` emits `.routedAppRunning(isRunning: false)`
    /// so the UI can show an offline indicator, and `handleAppLaunched` emits
    /// `.routedAppRunning(isRunning: true)` to clear it. End-to-end event assertion.
    @Test func terminateAndRelaunchEmitsRoutedAppRunningEvents() async {
        let (backend, engine, discovery) = makeBackend(injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo.music"]))
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:90", name: "Relaunch Speaker")
        await startAndDiscover(backend, engine, discovery, device)

        // Install a route so the app is known to the backend as `.device(id:)`.
        backend.updateAppRoutes([route("com.foo.music", name: "Music", toDevice: device.id)])
        await pollUntil { engine.streamAddCalls.contains { $0.0 == device.outputID } }

        // Step 1: app quits — expect .routedAppRunning(isRunning: false).
        let terminateEvents = await collect(from: backend) { events in
            events.contains {
                if case .routedAppRunning(let id, let running) = $0 {
                    return id == "com.foo.music" && !running
                }
                return false
            }
        } after: { backend.handleAppTerminated(bundleID: "com.foo.music") }

        #expect(terminateEvents.contains {
            if case .routedAppRunning(let id, let running) = $0 { return id == "com.foo.music" && !running }
            return false
        }, "handleAppTerminated must emit .routedAppRunning(isRunning: false)")

        // Step 2: app relaunches — expect .routedAppRunning(isRunning: true).
        let relaunchEvents = await collect(from: backend) { events in
            events.contains {
                if case .routedAppRunning(let id, let running) = $0 {
                    return id == "com.foo.music" && running
                }
                return false
            }
        } after: { backend.handleAppLaunched(bundleID: "com.foo.music") }

        #expect(relaunchEvents.contains {
            if case .routedAppRunning(let id, let running) = $0 { return id == "com.foo.music" && running }
            return false
        }, "handleAppLaunched must emit .routedAppRunning(isRunning: true)")
    }

    /// T4 bug fix: after a terminate + relaunch, the backend restarts the per-app
    /// capture tap so audio flows to the redirect target again without the user
    /// touching the route table.
    @Test func relaunchRestartsCaptureAndRebindsDevice() async {
        let (backend, engine, discovery) = makeBackend(injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.bar.player"]))
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:91", name: "Restart Speaker")
        await startAndDiscover(backend, engine, discovery, device)

        backend.updateAppRoutes([route("com.bar.player", name: "Player", toDevice: device.id)])
        // Wait for the first bind.
        await pollUntil { engine.streamAddCalls.contains { $0.0 == device.outputID } }
        let firstBindCount = engine.streamAddCalls.filter { $0.0 == device.outputID }.count

        // Terminate the app (tears down the tap and kills the stream binding).
        backend.handleAppTerminated(bundleID: "com.bar.player")
        await pollUntil { engine.removedIDs.contains(device.outputID) }

        // Relaunch: the backend must restart capture and re-bind the device.
        backend.handleAppLaunched(bundleID: "com.bar.player")
        await pollUntil {
            engine.streamAddCalls.filter { $0.0 == device.outputID }.count > firstBindCount
        }

        let totalBinds = engine.streamAddCalls.filter { $0.0 == device.outputID }.count
        #expect(totalBinds > firstBindCount,
                             "handleAppLaunched must re-bind the device after the relaunch")
    }

    /// T4 bug fix: `handleAppLaunched` is a no-op for a bundle ID that has no
    /// active `.device(id:)` route — non-routed app launches must never perturb
    /// the backend.
    @Test func relaunchOfNonRoutedAppIsNoOp() async {
        let (backend, engine, discovery) = makeBackend()
        defer { backend.stop() }
        let device = ap2Device()
        await startAndDiscover(backend, engine, discovery, device)

        // A route exists for com.foo but NOT for com.unrelated.
        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])
        // com.foo's bind is issued asynchronously (bindTail Task); wait for it to
        // settle so the baseline below is stable and not racing that bind.
        await pollUntil { engine.streamAddCalls.contains { $0.0 == device.outputID } }

        let streamCountBefore = engine.streamAddCalls.count
        // Launching an unrouted app must be silent (no stream ops, no events).
        backend.handleAppLaunched(bundleID: "com.unrelated.app")
        // Any stream op it caused would be queued on `bindTail`.
        await awaitBindsSettled(backend)
        #expect(engine.streamAddCalls.count == streamCountBefore,
                       "a launch for a non-routed bundle ID must not issue any engine ops")
    }

    /// T8 lifecycle edge case: `.processNotYetAudible` bounded retry, previously
    /// only exercised at the `PerAppCaptureCoordinator` level
    /// (`testProcessNotYetAudibleSurfacesErrorAndTearsDown`). This proves
    /// `NativeBackend`'s OWN retry scheduling (`scheduleProcessNotYetAudibleRetry`,
    /// `deadBundleIDs`) actually drives a failed capture all the way to a
    /// successful retry and rejoins the live mixer topology (the device gets
    /// bound to the app's stream) — with no further user action after the
    /// original route.
    ///
    /// Polls on side effects (`tap.attemptsMade`, `engine.streamAddCalls`)
    /// rather than an event-stream race: the FIRST `.routedApps` fire for this
    /// route is the OPTIMISTIC one `updateAppRoutes` publishes from route-table
    /// membership alone, before the capture has even attempted once — it does
    /// not by itself prove the retry mechanism ran.
    @Test func processNotYetAudibleBoundedRetryRecoversAndRejoinsMixerTopology() async {
        let tap = FlakyThenSucceedsTap(failuresBeforeSuccess: 2)
        let retries = ManualDelayClock()
        let resolver = singleProcessResolver(["com.foo": 4242])
        let perAppCapture = PerAppCaptureCoordinator(
            makeTap: { tap }, processResolver: resolver, muteBehavior: .mutedWhenTapped)
        let engine = SpyEngine()
        let discovery = FakeDiscovery()
        let backend = NativeBackend(
            engineControl: engine, discoverySource: discovery, dacpEndpoint: FakeDACPEndpoint(),
            systemVolume: FakeSystemVolume(), ptpHelperActivator: AlwaysReadyPTPHelperActivator(),
            processResolver: resolver, injectedPerAppCapture: perAppCapture,
            processNotYetAudibleRetryDelay: 1, processNotYetAudibleMaxBackoff: 4,
            delayClock: retries.clock,
            aggregateControl: NoOpAggregateControl(),
            handoffWatcherFactory: { onBlockedAttempt in
                AirPlayHandoffWatcher(spawn: NoOpLogStream(), onBlockedAttempt: onBlockedAttempt)
            })
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:83", name: "Retry Speaker")
        await startAndDiscover(backend, engine, discovery, device)

        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])

        // The scripted tap fails twice (processNotYetAudible) before succeeding —
        // the bounded retry must chase it down to a 3rd, successful attempt with
        // NO further updateAppRoutes call. Each failure schedules the next
        // attempt; this clock fires it once the failure has been handled.
        for _ in 0..<2 {
            await pollUntil { retries.pendingCount > 0 }
            retries.fireAll()
        }
        await pollUntil { tap.attemptsMade >= 3 }
        #expect(tap.attemptsMade >= 3,
                                    "2 scripted failures + at least 1 successful retry, all self-driven")

        // Once recovered, the app rejoins the live mixer topology: the device
        // gets bound to a per-app stream — which only happens for a bundle ID
        // NOT excluded as dead.
        await pollUntil { engine.streamAddCalls.contains { $0.0 == device.outputID } }
        #expect(engine.streamAddCalls.contains { $0.0 == device.outputID },
                      "after the bounded retry recovers the capture, the device must be bound to the app's stream")
    }

    /// T2 fix: `.processNotYetAudible` retries INDEFINITELY (capped-exponential
    /// backoff), no longer giving up after the old hardcoded cap of 5 attempts
    /// (`processNotYetAudibleMaxRetries` was removed). Scripts 7 scripted
    /// failures (past the old cap) then a success on the 8th, proving the
    /// backend's own retry loop chases it down with no user action.
    @Test func processNotYetAudibleRetriesPastOldCapOfFiveAttempts() async {
        let tap = FlakyThenSucceedsTap(failuresBeforeSuccess: 7)
        let retries = ManualDelayClock()
        let resolver = singleProcessResolver(["com.foo": 4242])
        let perAppCapture = PerAppCaptureCoordinator(
            makeTap: { tap }, processResolver: resolver, muteBehavior: .mutedWhenTapped)
        let engine = SpyEngine()
        let discovery = FakeDiscovery()
        let backend = NativeBackend(
            engineControl: engine, discoverySource: discovery, dacpEndpoint: FakeDACPEndpoint(),
            systemVolume: FakeSystemVolume(), ptpHelperActivator: AlwaysReadyPTPHelperActivator(),
            processResolver: resolver, injectedPerAppCapture: perAppCapture,
            processNotYetAudibleRetryDelay: 1, processNotYetAudibleMaxBackoff: 4,
            delayClock: retries.clock,
            aggregateControl: NoOpAggregateControl(),
            handoffWatcherFactory: { onBlockedAttempt in
                AirPlayHandoffWatcher(spawn: NoOpLogStream(), onBlockedAttempt: onBlockedAttempt)
            })
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:85", name: "Unbounded Retry Speaker")
        await startAndDiscover(backend, engine, discovery, device)

        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])

        // 7 scripted failures + 1 success = at least 8 attempts — strictly past
        // the OLD hardcoded cap of 5, proving the retry is no longer bounded.
        // Each failure schedules the next attempt; this clock fires it.
        for _ in 0..<7 {
            await pollUntil { retries.pendingCount > 0 }
            retries.fireAll()
        }
        await pollUntil { tap.attemptsMade >= 8 }
        #expect(tap.attemptsMade >= 8,
                                    "retries must continue past the old cap of 5 attempts")

        await pollUntil { engine.streamAddCalls.contains { $0.0 == device.outputID } }
        #expect(engine.streamAddCalls.contains { $0.0 == device.outputID },
                      "the eventual success must still rejoin the live mixer topology")
    }

    /// T2 fix: retries must STOP once the route is dropped (bundle ID removed
    /// from `routedBundleIDs`) — a de-routed app must not be probed forever.
    /// Any retry already IN FLIGHT when the route is dropped is tolerated (it
    /// was scheduled before the drop), but no FURTHER retry may be scheduled.
    @Test func processNotYetAudibleRetriesStopOnDeRoute() async {
        // Never succeeds within the test window — every attempt fails.
        let tap = FlakyThenSucceedsTap(failuresBeforeSuccess: 10_000)
        let retries = ManualDelayClock()
        let resolver = singleProcessResolver(["com.foo": 4242])
        let perAppCapture = PerAppCaptureCoordinator(
            makeTap: { tap }, processResolver: resolver, muteBehavior: .mutedWhenTapped)
        let engine = SpyEngine()
        let discovery = FakeDiscovery()
        let backend = NativeBackend(
            engineControl: engine, discoverySource: discovery, dacpEndpoint: FakeDACPEndpoint(),
            systemVolume: FakeSystemVolume(), ptpHelperActivator: AlwaysReadyPTPHelperActivator(),
            processResolver: resolver, injectedPerAppCapture: perAppCapture,
            processNotYetAudibleRetryDelay: 1, processNotYetAudibleMaxBackoff: 4,
            delayClock: retries.clock,
            aggregateControl: NoOpAggregateControl(),
            handoffWatcherFactory: { onBlockedAttempt in
                AirPlayHandoffWatcher(spawn: NoOpLogStream(), onBlockedAttempt: onBlockedAttempt)
            })
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:86", name: "De-routed Retry Speaker")
        await startAndDiscover(backend, engine, discovery, device)

        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])

        // Let a couple of retries happen first.
        await pollUntil { retries.pendingCount > 0 }
        retries.fireAll()
        await pollUntil { tap.attemptsMade >= 2 }

        // De-route: drop the route entirely. Its stops run on `captureControlQueue`.
        backend.updateAppRoutes([])
        drainQueues(backend)

        // A retry already scheduled before the drop is tolerated: let it run.
        // A retry runs its attempt, and handles that attempt's failure, on the
        // caller's thread, so any retry it schedules is pending once this returns.
        retries.fireAll()
        let afterDropSnapshot = tap.attemptsMade

        // More backoff periods pass — if retries were still scheduling, the
        // count would grow here. It must NOT.
        retries.fireAll()
        #expect(retries.pendingCount == 0, "no retry may be waiting once the route has been dropped")
        #expect(tap.attemptsMade == afterDropSnapshot,
                       "no further retry may be scheduled once the route has been dropped")
    }

    /// A `.device` → `.noRedirect` demotion must cancel the bundle's pending
    /// `.processNotYetAudible` retry, so a de-routed app's muted tap can never
    /// restart itself behind the user's back.
    ///
    /// The route row stays `stillPresent` in the table here, so the cancellation
    /// under test is R5's (keyed on the CAPTURE UNION), not the T8 cleanup's
    /// (keyed on table membership, and therefore blind to a demotion).
    ///
    /// TRAP: this looks like the place to test
    /// `handlePerAppCaptureHealthChange`'s `isOrphan` branch by letting the
    /// retry fire after the demotion and asserting it is refused. R5 makes that
    /// unreachable — no capture ever lands — and a wait for one that fails OPEN
    /// leaves every assertion after it passing vacuously. The `isOrphan` branch
    /// has no test of its own; it still guards a real production race, since
    /// R5's `cancel()` cannot stop a work item that has already begun. Roadmap
    /// 073 covers restoring it.
    @Test func deRouteCancelsThePendingRetryRatherThanLettingItResurrectTheTap() async {
        // Fails once (`.processNotYetAudible`), then succeeds — the single
        // failure is what schedules the retry. The scripted SUCCESS is what
        // makes the assertion meaningful: were the retry not cancelled it would
        // fire and take, so a still-idle coordinator cannot be luck.
        let tap = FlakyThenSucceedsTap(failuresBeforeSuccess: 1)
        let perAppCapture = PerAppCaptureCoordinator(
            makeTap: { tap }, processResolver: singleProcessResolver(["com.foo": 4242]), muteBehavior: .mutedWhenTapped)
        let engine = SpyEngine()
        let discovery = FakeDiscovery()
        // The retry fires only when the test says, so the de-route always lands
        // inside its delay. On the wall clock a loaded run fired it first.
        let retries = ManualDelayClock()
        let backend = NativeBackend(
            engineControl: engine, discoverySource: discovery, systemVolume: FakeSystemVolume(),
            ptpHelperActivator: AlwaysReadyPTPHelperActivator(),
            processResolver: singleProcessResolver(["com.foo": 4242]), injectedPerAppCapture: perAppCapture,
            delayClock: retries.clock,
            aggregateControl: NoOpAggregateControl(),
            handoffWatcherFactory: { onBlockedAttempt in
                AirPlayHandoffWatcher(spawn: NoOpLogStream(), onBlockedAttempt: onBlockedAttempt)
            })
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:8A", name: "Orphan Race Speaker")
        await startAndDiscover(backend, engine, discovery, device)

        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])

        // Let the first (scripted) failure happen and schedule its retry.
        await pollUntil { tap.attemptsMade >= 1 && backend.test_hasPendingRetry(bundleID: "com.foo") }

        // De-route WITHOUT removing "com.foo" from the table (destination ->
        // .noRedirect instead of dropping the AppRoute entirely), so the T8
        // cleanup — which keys on table membership — cannot be what cancels the
        // retry, and only R5's union-keyed cancellation can. Snapshot the per-device
        // bind count here: `updateAppRoutes` binds a device OPTIMISTICALLY from
        // route-table membership alone (see `testAppRouteBindsDeviceToNonZeroStream`),
        // so this device already has ONE bind from the very first
        // `updateAppRoutes([route(...)])` call above, well before either capture
        // attempt — the leak signal to prove is "no NEW bind after this point",
        // not "no bind ever".
        let bindCountAtDeRoute = engine.streamAddCalls.filter { $0.0 == device.outputID }.count
        backend.updateAppRoutes([
            AppRoute(bundleID: "com.foo", displayName: "Foo", destination: .noRedirect),
        ])

        // R5 cancels the pending retry the moment the bundle leaves the capture
        // union, which a `.device` -> `.noRedirect` demotion does. So the retry
        // never fires and no second attempt is ever made.
        await pollUntil { !backend.test_hasPendingRetry(bundleID: "com.foo") }
        // The retry's delay passes: a cancelled retry does nothing.
        retries.fireAll()
        #expect(tap.attemptsMade == 1,
                "R5 must cancel the pending retry at the de-route — a second attempt means a de-routed app's muted tap can restart itself")

        // Nothing ever recaptured, so the coordinator slot must settle idle.
        // (The 500 ms sleep this replaced was also what gave it time to.)
        await pollUntil {
            if case .idle = perAppCapture.state(for: "com.foo") { return true }
            return false
        }
        if case .idle = perAppCapture.state(for: "com.foo") {} else {
            Issue.record("a de-routed bundle must leave no live coordinator slot — it stayed \(perAppCapture.state(for: "com.foo"))")
        }

        // And no leaked engine binding: with no capture landing there is nothing
        // to reach `republishMixerTopology()`/`resetAirPlaySessionForRoutedApp`,
        // so the de-routed device must gain no fresh per-app stream bind.
        #expect(engine.streamAddCalls.filter { $0.0 == device.outputID }.count == bindCountAtDeRoute, "a de-routed device must gain no fresh per-app stream bind")
    }

    /// Bookkeeping-hygiene fix: `everCapturedBundleIDs` must forget a bundle
    /// whose capture stops even though the bundle stays IN the route table —
    /// a `.device` -> `.noRedirect` -> `.device` toggle (same bundle id, same
    /// route row), not just when it leaves the table entirely. Before the fix,
    /// the SECOND capture (after re-routing back to `.device`) misread as
    /// `isRecapture == true` and fired an extra `resetAirPlaySessionForRoutedApp`
    /// (an extra removeOutput/addOutput pair) on top of the one NATURAL bind
    /// the re-route's own destination-set change already produces.
    @Test func deviceToggleOffThenOnDoesNotTriggerSpuriousRecaptureReset() async {
        let perAppCapture = PerAppCaptureCoordinator(
            makeTap: { AlwaysSucceedsTap() }, processResolver: singleProcessResolver(["com.foo": 4242]), muteBehavior: .mutedWhenTapped)
        let engine = SpyEngine()
        let discovery = FakeDiscovery()
        let backend = NativeBackend(
            engineControl: engine, discoverySource: discovery, systemVolume: FakeSystemVolume(),
            ptpHelperActivator: AlwaysReadyPTPHelperActivator(),
            processResolver: singleProcessResolver(["com.foo": 4242]), injectedPerAppCapture: perAppCapture,
            aggregateControl: NoOpAggregateControl(),
            handoffWatcherFactory: { onBlockedAttempt in
                AirPlayHandoffWatcher(spawn: NoOpLogStream(), onBlockedAttempt: onBlockedAttempt)
            })
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:8C", name: "Toggle Speaker")
        await startAndDiscover(backend, engine, discovery, device)

        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])
        await pollUntil { engine.streamAddCalls.contains { $0.0 == device.outputID } }
        await pollUntil {
            if case .capturing = perAppCapture.state(for: "com.foo") { return true }
            return false
        }

        // De-route via destination change (bundle stays IN the table, unlike
        // `testOrphanedCaptureAfterDeRouteIsStoppedNotAccepted`'s de-route,
        // which mirrors the SAME style here) — the capture must actually stop.
        backend.updateAppRoutes([
            AppRoute(bundleID: "com.foo", displayName: "Foo", destination: .noRedirect),
        ])
        await pollUntil {
            if case .idle = perAppCapture.state(for: "com.foo") { return true }
            return false
        }

        // Re-route back to the same device — a brand-new (not rebuilt) capture.
        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])
        await pollUntil {
            if case .capturing = perAppCapture.state(for: "com.foo") { return true }
            return false
        }

        // A (buggy) session reset would queue its rebind on `bindTail`.
        await awaitBindsSettled(backend)

        let binds = engine.streamAddCalls.filter { $0.0 == device.outputID }
        #expect(binds.count == 2, "toggling a route off then back on is exactly two NATURAL binds (initial route + re-route) — a stale isRecapture must not fire an extra resetAirPlaySessionForRoutedApp on top, got \(binds.count)")
    }

    /// Bookkeeping-hygiene fix, `handleAppTerminated` half: a quit must forget
    /// `everCapturedBundleIDs` for the terminated bundle — same "capture
    /// genuinely stopped" contract as the route-toggle case above, reached via
    /// `handleAppTerminated` instead of `updateAppRoutes`.
    ///
    /// Asserted DIRECTLY via `test_hasEverCaptured` rather than through an
    /// engine-bind side effect (contrast the toggle test above): traced this
    /// while writing the test — `resetAirPlaySessionForRoutedApp`, the
    /// consumer of a stale entry here, is ALSO a guaranteed no-op when
    /// triggered from a relaunch's `.capturing`, for an unrelated reason —
    /// `handleAppLaunched` calls `perAppCapture.start` SYNCHRONOUSLY (it
    /// blocks the caller until `.capturing`/`.failed` resolves, including
    /// firing this handler, since neither the coordinator nor
    /// `NativeBackend`'s `onStateChange` wiring hops to another queue) and
    /// only calls its OWN `republishMixerTopology()` afterward — so
    /// `routeMixer.streamID(for:)` is still nil at the moment `.capturing`
    /// lands, regardless of `isRecapture`. That makes an engine-bind-counting
    /// version of this test pass identically whether or not the fix below is
    /// present (confirmed empirically) — a false positive. Direct state is
    /// the honest way to test this specific half of the fix; the doc comment
    /// on `everCapturedBundleIDs` at its declaration states the "cleared ...
    /// when its capture stops" contract this keeps true independent of that
    /// other function's current no-op behavior.
    /// (`testCurrentDeviceAppTerminatedStopsItsCapture`/
    /// `testCurrentDeviceAppRelaunchRestartsItsCapture` cover the SAME
    /// handler for a `.currentDevice` bundle, but only assert coordinator
    /// state, never `everCapturedBundleIDs` — a `.currentDevice` bundle also
    /// has no mixer stream at all, ever, so this exact question doesn't arise
    /// for them.)
    @Test func appTerminatedClearsEverCapturedBundleIDs() async {
        let perAppCapture = PerAppCaptureCoordinator(
            makeTap: { AlwaysSucceedsTap() }, processResolver: singleProcessResolver(["com.foo": 4242]), muteBehavior: .mutedWhenTapped)
        let engine = SpyEngine()
        let discovery = FakeDiscovery()
        let backend = NativeBackend(
            engineControl: engine, discoverySource: discovery, systemVolume: FakeSystemVolume(),
            ptpHelperActivator: AlwaysReadyPTPHelperActivator(),
            processResolver: singleProcessResolver(["com.foo": 4242]), injectedPerAppCapture: perAppCapture,
            aggregateControl: NoOpAggregateControl(),
            handoffWatcherFactory: { onBlockedAttempt in
                AirPlayHandoffWatcher(spawn: NoOpLogStream(), onBlockedAttempt: onBlockedAttempt)
            })
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:93", name: "Terminate Relaunch Speaker")
        await startAndDiscover(backend, engine, discovery, device)

        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])
        await pollUntil { engine.streamAddCalls.contains { $0.0 == device.outputID } }
        await pollUntil {
            if case .capturing = perAppCapture.state(for: "com.foo") { return true }
            return false
        }
        #expect(backend.test_hasEverCaptured(bundleID: "com.foo"), "setup failed: the first capture must record the ever-captured bit")

        backend.handleAppTerminated(bundleID: "com.foo")
        await pollUntil {
            if case .idle = perAppCapture.state(for: "com.foo") { return true }
            return false
        }

        #expect(!(backend.test_hasEverCaptured(bundleID: "com.foo")), "a quit must forget everCapturedBundleIDs for the terminated bundle, per its own doc comment (\"cleared ... when its capture stops\")")
    }

    /// T4 fix: `resetAirPlaySessionForRoutedApp`'s bounded rebind recovery
    /// (`enqueueRebindRecovery`/`performRebindRecovery`) retries a failing
    /// `addOutput` with backoff and eventually re-binds once the engine starts
    /// succeeding again — all within `maxRebindRecoveryAttempts`.
    @Test func rebindRecoveryRetriesThenSucceedsWithinBoundedAttempts() async {
        let tap = RebindTriggerTap()
        let retries = ManualDelayClock()
        let resolver = singleProcessResolver(["com.foo": 4242])
        let perAppCapture = PerAppCaptureCoordinator(
            makeTap: { tap }, processResolver: resolver, muteBehavior: .mutedWhenTapped)
        let engine = SpyEngine()
        let discovery = FakeDiscovery()
        let backend = NativeBackend(
            engineControl: engine, discoverySource: discovery, dacpEndpoint: FakeDACPEndpoint(),
            systemVolume: FakeSystemVolume(), ptpHelperActivator: AlwaysReadyPTPHelperActivator(),
            processResolver: resolver, injectedPerAppCapture: perAppCapture,
            maxRebindRecoveryAttempts: 3, rebindRecoveryRetryDelay: 1,
            delayClock: retries.clock,
            aggregateControl: NoOpAggregateControl(),
            handoffWatcherFactory: { onBlockedAttempt in
                AirPlayHandoffWatcher(spawn: NoOpLogStream(), onBlockedAttempt: onBlockedAttempt)
            })
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:87", name: "Rebind Recovery Speaker")
        await startAndDiscover(backend, engine, discovery, device)

        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])
        await pollUntil { engine.streamAddCalls.contains { $0.0 == device.outputID } }
        let firstBindCount = engine.streamAddCalls.filter { $0.0 == device.outputID }.count

        // Every addOutput for this device fails until we flip it back off —
        // simulating a receiver that's rejecting the rebind at first.
        engine.addFailures = [device.outputID.rawValue]

        // The per-app tap's device-change hook is installed on the
        // coordinator's own async start path, which is NOT the path the
        // `engine.streamAddCalls` poll above waits on. Wait for it explicitly:
        // `fireDeviceChange()` is a silent no-op until it exists (see
        // `RebindTriggerTap.isArmed`).
        await pollUntil { tap.isArmed }
        #expect(tap.isArmed, "the per-app capture must have installed its device-change hook before a recapture is fired — otherwise fireDeviceChange() does nothing and every assertion below fails against an empty collection")

        // A tap rebuild with no death in between is a "recapture" — this drives
        // resetAirPlaySessionForRoutedApp -> enqueueRebindRecovery(attempt: 1).
        tap.fireDeviceChange()

        // Attempt 1 is recorded (and fails, since addFailures is still set),
        // which leaves a backed-off retry waiting.
        await pollUntil {
            engine.streamAddCalls.filter { $0.0 == device.outputID }.count > firstBindCount
        }
        await pollUntil { backend.test_hasPendingRebindRecovery(deviceID: device.id) }

        // Let it succeed on the next attempt, then let the backoff elapse.
        engine.addFailures = []
        retries.fireAll()

        // Attempt 2 (or later, bounded by maxRebindRecoveryAttempts=3) succeeds.
        await pollUntil {
            engine.streamAddCalls.filter { $0.0 == device.outputID }.count > firstBindCount + 1
        }
        let finalCount = engine.streamAddCalls.filter { $0.0 == device.outputID }.count
        #expect(finalCount > firstBindCount + 1,
                             "rebind recovery must retry the failing addOutput and eventually re-bind")
        #expect(finalCount <= firstBindCount + 3,
                                 "recovery must stay within maxRebindRecoveryAttempts, not retry forever")
    }

    /// T4 fix: rebind recovery gives up LOUDLY (and stops retrying) once
    /// `maxRebindRecoveryAttempts` is exhausted — it must not thrash the engine
    /// with unbounded removeOutput/addOutput pairs against a receiver that's
    /// genuinely gone.
    @Test func rebindRecoveryGivesUpAfterMaxAttempts() async {
        let tap = RebindTriggerTap()
        let retries = ManualDelayClock()
        let resolver = singleProcessResolver(["com.foo": 4242])
        let perAppCapture = PerAppCaptureCoordinator(
            makeTap: { tap }, processResolver: resolver, muteBehavior: .mutedWhenTapped)
        let engine = SpyEngine()
        let discovery = FakeDiscovery()
        let backend = NativeBackend(
            engineControl: engine, discoverySource: discovery, dacpEndpoint: FakeDACPEndpoint(),
            systemVolume: FakeSystemVolume(), ptpHelperActivator: AlwaysReadyPTPHelperActivator(),
            processResolver: resolver, injectedPerAppCapture: perAppCapture,
            maxRebindRecoveryAttempts: 2, rebindRecoveryRetryDelay: 1,
            delayClock: retries.clock,
            aggregateControl: NoOpAggregateControl(),
            handoffWatcherFactory: { onBlockedAttempt in
                AirPlayHandoffWatcher(spawn: NoOpLogStream(), onBlockedAttempt: onBlockedAttempt)
            })
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:88", name: "Gone Receiver")
        await startAndDiscover(backend, engine, discovery, device)

        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])
        await pollUntil { engine.streamAddCalls.contains { $0.0 == device.outputID } }
        let firstBindCount = engine.streamAddCalls.filter { $0.0 == device.outputID }.count

        // Every addOutput for this device fails, PERMANENTLY — the receiver is
        // genuinely gone.
        engine.addFailures = [device.outputID.rawValue]

        // The per-app tap's device-change hook is installed on the
        // coordinator's own async start path, which is NOT the path the
        // `engine.streamAddCalls` poll above waits on. Wait for it explicitly:
        // `fireDeviceChange()` is a silent no-op until it exists (see
        // `RebindTriggerTap.isArmed`).
        await pollUntil { tap.isArmed }
        #expect(tap.isArmed, "the per-app capture must have installed its device-change hook before a recapture is fired — otherwise fireDeviceChange() does nothing and every assertion below fails against an empty collection")

        tap.fireDeviceChange()

        // Both bounded attempts (2) get recorded (and fail): attempt 1 leaves a
        // backed-off retry waiting, and this clock fires it.
        await pollUntil { backend.test_hasPendingRebindRecovery(deviceID: device.id) }
        retries.fireAll()
        await pollUntil {
            engine.streamAddCalls.filter { $0.0 == device.outputID }.count >= firstBindCount + 2
        }
        // Attempt 2's outcome — give up, or (wrongly) schedule a third — is
        // decided on `bindTail` once its op returns.
        await awaitBindsSettled(backend)
        let countAtCeiling = engine.streamAddCalls.filter { $0.0 == device.outputID }.count
        #expect(countAtCeiling == firstBindCount + 2,
                       "exactly maxRebindRecoveryAttempts (2) rebind attempts must be made")

        // More backoff periods pass — recovery must have given up, so no further
        // addOutput attempts for this device should appear.
        retries.fireAll()
        await awaitBindsSettled(backend)
        #expect(engine.streamAddCalls.filter { $0.0 == device.outputID }.count == countAtCeiling,
                       "recovery must give up after maxRebindRecoveryAttempts, not retry forever")
    }

    /// T8 edge case 2 (device disappears while routed), driven through the REAL
    /// cross-controller chain rather than a direct `updateAppRoutes` call: a
    /// stale doc comment in `NativeBackend.swift` (`MARK: Per-app routing edge
    /// cases (T8)`, case 2) names a test —
    /// `testDeviceUnavailableTearsDownBackendCaptureViaAppRoutingController` —
    /// that does not actually exist anywhere in the suite (only
    /// `AppRoutingController`-only-level coverage exists:
    /// `testHandleDeviceDisappearedResetsMatchingRoutesAndPersists`). This is
    /// that missing test: `AppRoutingController.handleDeviceDisappeared` must
    /// reach all the way through `onRoutesDidChange` into a REAL
    /// `NativeBackend.updateAppRoutes` and tear down the per-app stream binding
    /// — not just reset the persisted route in isolation.
    @Test func deviceUnavailableTearsDownBackendCaptureViaAppRoutingController() async throws {
        let (backend, engine, discovery) = makeBackend()
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:84", name: "Vanishing Speaker")
        await startAndDiscover(backend, engine, discovery, device)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let controller = AppRoutingController(store: AppRouteStore(directory: dir), loadPersisted: false)
        controller.onRoutesDidChange = {
            backend.updateAppRoutes(controller.appRoutes, excludedBundleIDs: [])
        }
        controller.addRoute(bundleID: "com.foo.player", displayName: "Foo")
        controller.setDestination(.device(id: device.id), for: "com.foo.player")

        await pollUntil { engine.streamAddCalls.contains { $0.0 == device.outputID } }

        // The device the route targets disappears. In production this is
        // `PopoverController.update(devices:)` calling `handleDeviceDisappeared`
        // (PLAN decision 7); here we call it directly, exactly as that boundary
        // does, to prove the layers beneath it stay in sync.
        controller.handleDeviceDisappeared(id: device.id)

        await pollUntil { engine.removedIDs.contains(device.outputID) }
        #expect(engine.removedIDs.contains(device.outputID),
                      "a device disappearing while routed must tear down its per-app stream binding, driven through the REAL AppRoutingController -> NativeBackend chain, not a direct call")
        #expect(controller.appRoutes.first { $0.bundleID == "com.foo.player" }?.destination == .noRedirect,
                       "the persisted route must fall back to .noRedirect")
    }

    // MARK: R5 — a route whose target is temporarily unreachable

    /// R5, the audibility half: a `.device` route whose target is discovered but
    /// NOT reachable (`isAvailable == false`) must be treated as if the app weren't
    /// routed at all — otherwise the app is excluded from the whole-system tap
    /// (because the route table says it has its own stream) while that stream has
    /// nowhere to go, and the app is simply silent with no visible cause. Keeping
    /// the route is only safe BECAUSE of this: the app rejoins the system mix and
    /// keeps playing wherever the Mac's current selection points.
    ///
    /// Then, with NO route-table edit at all, the device comes back and the redirect
    /// must re-engage by itself: tap restarted, bundle ID excluded again, engine
    /// stream re-bound.
    @Test func unreachableRouteTargetRejoinsSystemMixThenReEngagesOnRecovery() async throws {
        let perApp = workingPerAppCapture(bundleIDs: ["com.foo.player", "com.bar.player"])
        let (backend, engine, discovery) = makeBackend(injectedPerAppCapture: perApp)
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        defer { backend.stop() }

        let target = ap2Device(id: "AA:BB:CC:DD:EE:71", name: "Flaky Speaker")
        let bystander = ap2Device(id: "AA:BB:CC:DD:EE:72", name: "Steady Speaker")
        await startAndDiscover(backend, engine, discovery, target)
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == bystander.id } else { return false } }
        } after: { discovery.fire(.appeared(bystander)) }

        // Both apps routed, each to its own device. The route table is set ONCE here
        // and never touched again for the rest of the test — every later transition
        // has to come from reachability alone.
        let routes = [
            route("com.foo.player", name: "Foo", toDevice: target.id),
            route("com.bar.player", name: "Bar", toDevice: bystander.id),
        ]
        backend.updateAppRoutes(routes)

        await pollUntil { capture.lastExcludedBundleIDs?.contains("com.foo.player") == true }
        #expect(capture.lastExcludedBundleIDs == ["com.foo.player", "com.bar.player"],
                Comment(rawValue: "both reachable-target routes are live, so both apps are excluded from the whole-system tap (they stream to their own devices)"))
        await pollUntil { perApp.state(for: "com.foo.player") != .idle }
        #expect(perApp.state(for: "com.foo.player") != .idle, "its per-app tap is running")

        // The target goes quiet but stays discovered — a sticky-AP2 receiver powering
        // off. NOTHING calls updateAppRoutes; discovery is the only input.
        let offline = DiscoveredDevice(
            id: target.id, descriptor: target.descriptor, outputID: target.outputID,
            isAirPlay2Supported: true, isAvailable: false)
        discovery.fire(.updated(offline))

        await pollUntil { capture.lastExcludedBundleIDs?.contains("com.foo.player") == false }
        #expect(capture.lastExcludedBundleIDs == ["com.bar.player"],
                Comment(rawValue: "R5: the unreachable-target app must LEAVE the exclusion set — that omission is exactly what puts it back in the whole-system mix and keeps it audible"))
        await pollUntil { perApp.state(for: "com.foo.player") == .idle }
        #expect(perApp.state(for: "com.foo.player") == .idle,
                "its per-app tap is stopped — there is nothing for it to feed")
        #expect(perApp.state(for: "com.bar.player") != .idle,
                "the app routed to a still-reachable device is untouched")

        // Recovery, with no route-table edit: the device re-resolves as reachable.
        let addsBefore = engine.streamAddCalls.filter { $0.0 == target.outputID }.count
        discovery.fire(.updated(target))

        await pollUntil { capture.lastExcludedBundleIDs?.contains("com.foo.player") == true }
        #expect(capture.lastExcludedBundleIDs == ["com.foo.player", "com.bar.player"],
                "R5 recovery: the redirect re-engages by itself, so the app is excluded again")
        await pollUntil { perApp.state(for: "com.foo.player") != .idle }
        #expect(perApp.state(for: "com.foo.player") != .idle, "its per-app tap restarted")
        await pollUntil { engine.streamAddCalls.filter { $0.0 == target.outputID }.count > addsBefore }
        #expect(engine.streamAddCalls.filter { $0.0 == target.outputID }.count > addsBefore,
                "the device is re-bound to its per-app stream, with no route-table mutation")
    }

    /// R5 for a GROUP route — the live bug (2026-08-29). The `.device` twin
    /// above recovers because the replay guards match a `.device` destination;
    /// a group route naming the same speaker through its membership matched
    /// neither, so a member's reachability edge never re-resolved the route.
    /// The app was left excluded from the whole-system mix with its stream
    /// bound to a speaker that had gone away — routed in the UI, silent at
    /// every speaker — and no user action short of re-picking the destination
    /// brought it back.
    ///
    /// The route table is set ONCE; every later transition comes from
    /// discovery alone, exactly like the `.device` control.
    @Test func groupRouteMemberReachabilityEdgeReResolvesTheRoute() async {
        let perApp = workingPerAppCapture(bundleIDs: ["com.foo.player"])
        let (backend, engine, discovery) = makeBackend(injectedPerAppCapture: perApp)
        defer { backend.stop() }
        let flaky = ap2Device(id: "AA:BB:CC:DD:EE:94", name: "Flaky Member")
        let steady = ap2Device(id: "AA:BB:CC:DD:EE:95", name: "Steady Member")
        await startAndDiscoverPair(backend, engine, discovery, flaky, steady)

        backend.updateAppRoutes(
            [groupRoute("com.foo.player", name: "Foo", toGroup: "groupy")],
            groupTargets: ["groupy": GroupRouteTarget(
                memberVolumes: [flaky.id: 100, steady.id: 100])])
        await pollUntil {
            engine.streamAddCalls.contains { $0.0 == flaky.outputID && $0.1 >= 1 }
                && engine.streamAddCalls.contains { $0.0 == steady.outputID && $0.1 >= 1 }
        }

        // One member powers off but stays discovered (sticky AP2). Nothing calls
        // `updateAppRoutes`; discovery is the only input.
        discovery.fire(.updated(DiscoveredDevice(
            id: flaky.id, descriptor: flaky.descriptor, outputID: flaky.outputID,
            isAirPlay2Supported: true, isAvailable: false)))

        await pollUntil { engine.removedIDs.contains(flaky.outputID) }
        #expect(engine.removedIDs.contains(flaky.outputID),
                "a group member going unreachable must release its per-app stream — a bound but absent speaker is where the audio disappeared")
        #expect(!engine.removedIDs.contains(steady.outputID),
                "the reachable member keeps carrying the app")

        // Recovery, with no route-table edit.
        let addsBefore = engine.streamAddCalls.filter { $0.0 == flaky.outputID }.count
        discovery.fire(.updated(flaky))

        await pollUntil { engine.streamAddCalls.filter { $0.0 == flaky.outputID }.count > addsBefore }
        #expect(engine.streamAddCalls.filter { $0.0 == flaky.outputID }.count > addsBefore,
                "the member coming back must re-engage the group route by itself, with no route-table mutation")
    }

    /// R5, the launch case that falls out of the same rule: persisted routes are
    /// pushed into the backend before discovery has resolved anything, so their
    /// targets are UNKNOWN — which counts as unreachable. The app must not be
    /// excluded from the system mix during that window (it would be silent), and the
    /// redirect must engage the moment its device appears.
    @Test func routeTargetNotYetDiscoveredDoesNotExcludeUntilItAppears() async throws {
        let perApp = workingPerAppCapture(bundleIDs: ["com.foo.player"])
        let (backend, engine, discovery) = makeBackend(injectedPerAppCapture: perApp)
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        defer { backend.stop() }

        let device = ap2Device(id: "AA:BB:CC:DD:EE:73", name: "Late Speaker")
        backend.start()
        await waitUntilStarted(engine)

        backend.updateAppRoutes([route("com.foo.player", name: "Foo", toDevice: device.id)])

        await pollUntil { capture.lastExcludedBundleIDs != nil }
        #expect(capture.lastExcludedBundleIDs == [],
                Comment(rawValue: "a route whose target hasn't been discovered yet must not exclude its app — there is no stream for it to be excluded in favour of"))
        #expect(perApp.state(for: "com.foo.player") == .idle, "and no per-app tap yet")

        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        await pollUntil { capture.lastExcludedBundleIDs?.contains("com.foo.player") == true }
        #expect(capture.lastExcludedBundleIDs == ["com.foo.player"],
                "the redirect engages on discovery alone, with no route-table edit")
        await pollUntil { engine.streamAddCalls.contains { $0.0 == device.outputID } }
        #expect(engine.streamAddCalls.contains { $0.0 == device.outputID },
                "and the device is bound to its per-app stream")
    }

    // MARK: Local playback (Bug T2 — .currentDevice as an independent local stream)

    /// Routing an app to `.currentDevice` (Bug T2) must (1) exclude it from the
    /// whole-system AirPlay tap — so it doesn't ALSO play in the AirPlay mix — and
    /// (2) start its per-app capture and hand it to the local playback engine as
    /// its own independent stream. Driven through the FULL `updateAppRoutes` call
    /// against the REAL `NativeCaptureCoordinator` (exclusion observed end to end)
    /// with a scripted per-app tap + a local-playback spy.
    @Test func currentDeviceRouteExcludesAppFromSystemMixAndStartsLocalStream() async {
        // Per-app tap that always reaches `.capturing` (no real Core Audio).
        let perAppCapture = PerAppCaptureCoordinator(
            makeTap: { AlwaysSucceedsTap() },
            processResolver: singleProcessResolver(["com.local": 4242]),
            muteBehavior: .mutedWhenTapped)
        let (backend, engine, discovery) = makeBackend(injectedPerAppCapture: perAppCapture)

        // Real whole-system coordinator over a recording tap, so its exclusion set
        // is observable end to end (as opposed to a direct updateRouting call).
        let systemTap = RecordingSystemTap()
        let coordinator = NativeCaptureCoordinator(
            makeTap: { systemTap }, sink: NoOpSink(), makeConverter: { _ in PassthroughConverter() },
            processResolver: singleProcessResolver(["com.local": 111]), muteBehavior: .mutedWhenTapped)
        backend.captureCoordinator = coordinator
        let localPlayback = SpyLocalPlayback()
        backend.localPlaybackEngine = localPlayback
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        // Bring up the whole-system capture (a Selected Device) so the tap is
        // running and its exclusion set is observable on the recording tap.
        let systemDevice = ap2Device(id: "AA:BB:CC:DD:EE:70", name: "Whole System Speaker")
        await startAndDiscover(backend, engine, discovery, systemDevice)
        backend.setOutputSet([systemDevice.id])
        await pollUntil { systemTap.createCount >= 1 }
        // The whole-system add runs on its own task and must land before the local route, so the last assertion can only turn red when the local route tears it down.
        await pollUntil { engine.addedIDs.contains(systemDevice.outputID) }
        #expect(systemTap.excludedProcessObjectIDs == [], "nothing local yet -> the system mix must include every app")

        // Route an app to .currentDevice (deliberately "play here, on the Mac").
        backend.updateAppRoutes([
            AppRoute(bundleID: "com.local", displayName: "Local App", destination: .currentDevice),
        ])

        // 1) EXCLUDED from the whole-system AirPlay tap (so it plays locally, not
        //    ALSO in the AirPlay mix).
        await pollUntil { systemTap.excludedProcessObjectIDs.contains(111) }
        #expect(systemTap.excludedProcessObjectIDs.contains(111),
                      "a .currentDevice app's process object must be excluded from the whole-system tap")

        // 2) Its per-app capture started …
        await pollUntil {
            if case .capturing = perAppCapture.state(for: "com.local") { return true }
            return false
        }
        // … and it was handed to the local playback engine as its own stream.
        await pollUntil { localPlayback.addedApps.contains { $0.bundleID == "com.local" } }
        #expect(localPlayback.addedApps.contains { $0.bundleID == "com.local" },
                      "a .currentDevice app must be added to the local playback engine (its own stream)")
        #expect(localPlayback.didStart,
                      "the local playback engine must be started for the first .currentDevice app")
        // The whole-system stream keeps streaming to its own device throughout.
        #expect(netAdded(engine, systemDevice.outputID),
                      "the whole-system stream must be unaffected by the local route")
    }

    /// A volume change for a `.currentDevice` app reaches the local playback engine
    /// (Bug T2). The player is first ADDED at the route's own volume when its tap
    /// starts capturing; a later `setLocalPlaybackVolume` (the popover slider's
    /// low-latency path) maps the 0–100 int onto the engine's 0.0…1.0 contract.
    @Test func setLocalPlaybackVolumeReachesLocalEngine() async {
        let perAppCapture = PerAppCaptureCoordinator(
            makeTap: { AlwaysSucceedsTap() },
            processResolver: singleProcessResolver(["com.local": 4242]),
            muteBehavior: .mutedWhenTapped)
        let (backend, engine, _) = makeBackend(injectedPerAppCapture: perAppCapture)
        let localPlayback = SpyLocalPlayback()
        backend.localPlaybackEngine = localPlayback
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        backend.updateAppRoutes([
            AppRoute(bundleID: "com.local", displayName: "Local App", destination: .currentDevice, volume: 80),
        ])

        // Added at the route's own volume (80% -> 0.8) once its tap is capturing.
        await pollUntil { localPlayback.addedApps.contains { $0.bundleID == "com.local" } }
        #expect(abs((localPlayback.addedVolume(for: "com.local") ?? -1) - 0.8) <= 0.001,
                       "the local player must be added at the route's volume (80% -> 0.8)")

        // A later slider-driven change reaches the engine as a 0.0…1.0 set.
        backend.setLocalPlaybackVolume(volume: 40, bundleID: "com.local")
        #expect(
            localPlayback.volumeSets.contains { $0.bundleID == "com.local" && abs($0.volume - 0.4) < 0.001 },
            "setLocalPlaybackVolume(40) must reach the local engine as 0.4 for com.local")
    }

    /// Turns red if the Mac row's level stops reaching the engine that plays
    /// "This Mac" apps, or if it keeps applying while the Mac row is driving
    /// Main (no non-local output selected), where it must stay at unity.
    @Test func macRowLevelScalesLocalPlaybackOnlyBesideARealOutput() async {
        let (backend, engine, _) = makeBackend()
        let localPlayback = SpyLocalPlayback()
        backend.localPlaybackEngine = localPlayback
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        backend.setVolume(40, for: NativeBackend.localDeviceID)
        await pollUntil { !localPlayback.outputGains.isEmpty }
        #expect(localPlayback.outputGains.last == 1, "with nothing else selected the Mac row drives Main")

        let other = backend.devices.first { !$0.isLocalDevice }?.id ?? "dev-1"
        backend.setOutputSet([other])
        backend.setVolume(40, for: NativeBackend.localDeviceID)
        await pollUntil { localPlayback.outputGains.last.map { abs($0 - 0.4) < 0.001 } ?? false }
        #expect(abs((localPlayback.outputGains.last ?? -1) - 0.4) < 0.001)

        // The host's membership answer wins over the discovered set: a group
        // whose only speaker is off still has the Mac row driving its own level.
        backend.localRowDrivesMainQuery = { false }
        backend.setOutputSet([])
        backend.setVolume(25, for: NativeBackend.localDeviceID)
        await pollUntil { localPlayback.outputGains.last.map { abs($0 - 0.25) < 0.001 } ?? false }
        #expect(abs((localPlayback.outputGains.last ?? -1) - 0.25) < 0.001)
    }

    /// Turns red if starting a "This Mac" app stops re-pushing the Mac row's
    /// level: an engine swapped in after the last slider move would then play
    /// the app at unity instead of the level the row shows.
    @Test func aLocalAppStartingRepushesTheMacLevelToASwappedInEngine() async {
        let perAppCapture = PerAppCaptureCoordinator(
            makeTap: { AlwaysSucceedsTap() },
            processResolver: singleProcessResolver(["com.local": 4242]),
            muteBehavior: .mutedWhenTapped)
        let (backend, engine, _) = makeBackend(injectedPerAppCapture: perAppCapture)
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)
        let original = SpyLocalPlayback()
        backend.localPlaybackEngine = original
        backend.setOutputSet(["dev-1"])
        backend.setVolume(30, for: NativeBackend.localDeviceID)
        // Let the slider's own push land on the original engine first, so only
        // the start-time re-push can reach the swapped-in one.
        await pollUntil { original.outputGains.contains { abs($0 - 0.3) < 0.001 } }

        let localPlayback = SpyLocalPlayback()
        backend.localPlaybackEngine = localPlayback
        backend.updateAppRoutes([
            AppRoute(bundleID: "com.local", displayName: "Local App", destination: .currentDevice),
        ])
        await pollUntil { localPlayback.addedApps.contains { $0.bundleID == "com.local" } }
        #expect(localPlayback.outputGains.contains { abs($0 - 0.3) < 0.001 })
    }

    // MARK: Bug 2 — `.currentDevice` apps must clean up capture on quit/relaunch
    //
    // `AppRoutingController.resetDeviceRoute` deliberately leaves a `.currentDevice`
    // ("play on this Mac") route untouched on quit (its own doc comment +
    // `AppRoutingControllerTests` prove that's correct and intentional — a local
    // pick should survive the app's own quit/relaunch, unlike an AirPlay redirect).
    // Because the persisted route never changes, `updateAppRoutes` is never
    // re-invoked, so — before this fix — nothing ever called `perAppCapture.stop`
    // for the bundle: its per-app Core Audio tap stayed registered in coreaudiod
    // against a dead pid forever. `handleAppTerminated`/`handleAppLaunched` already
    // existed for exactly this cleanup, but their guard was `.device`-route-only
    // (`routedBundleIDs.contains` alone), so a `.currentDevice` bundle was silently
    // ignored by both. The fix extends the guard to
    // `routedBundleIDs.contains || localBundleIDs.contains`.

    /// Bug 2 fix, quit half: a `.currentDevice` app's process quitting must stop
    /// its per-app capture tap.
    @Test func currentDeviceAppTerminatedStopsItsCapture() async {
        let perAppCapture = workingPerAppCapture(bundleIDs: ["com.local"])
        let (backend, engine, _) = makeBackend(injectedPerAppCapture: perAppCapture)
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        backend.updateAppRoutes([
            AppRoute(bundleID: "com.local", displayName: "Local App", destination: .currentDevice),
        ])

        await pollUntil {
            if case .capturing = perAppCapture.state(for: "com.local") { return true }
            return false
        }
        if case .capturing = perAppCapture.state(for: "com.local") {} else {
            Issue.record("setup failed: capture never reached .capturing before handleAppTerminated")
            return
        }

        backend.handleAppTerminated(bundleID: "com.local")

        await pollUntil {
            if case .idle = perAppCapture.state(for: "com.local") { return true }
            return false
        }
        if case .idle = perAppCapture.state(for: "com.local") {} else {
            Issue.record("a `.currentDevice` app's quit must stop its per-app capture tap — it stayed \(perAppCapture.state(for: "com.local"))")
        }
    }

    /// Bug 2 fix, relaunch half: after `handleAppTerminated` stops a
    /// `.currentDevice` app's capture, `handleAppLaunched` must restart it — the
    /// same guard extension fixes both directions (the old guard made
    /// `handleAppLaunched` silently ignore a `.currentDevice` bundle too, so a
    /// relaunched "play on this Mac" app never got its audio back without the
    /// user re-touching the route).
    @Test func currentDeviceAppRelaunchRestartsItsCapture() async {
        let perAppCapture = workingPerAppCapture(bundleIDs: ["com.local"])
        let (backend, engine, _) = makeBackend(injectedPerAppCapture: perAppCapture)
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        backend.updateAppRoutes([
            AppRoute(bundleID: "com.local", displayName: "Local App", destination: .currentDevice),
        ])
        await pollUntil {
            if case .capturing = perAppCapture.state(for: "com.local") { return true }
            return false
        }

        backend.handleAppTerminated(bundleID: "com.local")
        await pollUntil {
            if case .idle = perAppCapture.state(for: "com.local") { return true }
            return false
        }

        backend.handleAppLaunched(bundleID: "com.local")

        await pollUntil {
            if case .capturing = perAppCapture.state(for: "com.local") { return true }
            return false
        }
        if case .capturing = perAppCapture.state(for: "com.local") {} else {
            Issue.record("a relaunched `.currentDevice` app must have its per-app capture tap restarted — it stayed \(perAppCapture.state(for: "com.local"))")
        }
    }

    // MARK: - Leveled apps (per-app volume on a No Redirect route)
    //
    // An app left un-redirected but pulled BELOW 100 is "leveled": it gets the
    // same `.mutedWhenTapped` per-app tap a `.currentDevice` app gets, leaves the
    // whole-system tap, and its audio re-enters the program through
    // `LeveledAppInjector` (while the whole-system capture runs) or the local
    // playback engine (while it doesn't). At exactly 100 none of that happens.

    /// Volume < 100 on a No Redirect route starts the per-app tap and takes the
    /// app out of the whole-system tap; returning to 100 undoes both, restoring
    /// the byte-identical untouched path.
    @Test func leveledNoRedirectRouteTapsAndExcludesUntilVolumeReturnsTo100() async {
        let perAppCapture = workingPerAppCapture(bundleIDs: ["com.level"])
        let (backend, engine, _) = makeBackend(injectedPerAppCapture: perAppCapture)
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        // Volume 100: untouched — no tap, no exclusion.
        backend.updateAppRoutes([
            AppRoute(bundleID: "com.level", displayName: "Level", destination: .noRedirect),
        ])
        await pollUntil { capture.routingUpdates.count >= 1 }
        #expect(capture.lastExcludedBundleIDs?.contains("com.level") == false,
                "an un-redirected app at full volume must stay in the whole-system mix")
        #expect(perAppCapture.state(for: "com.level") == .idle,
                "and must not be tapped at all")

        // Below 100: tapped and excluded.
        backend.updateAppRoutes([
            AppRoute(bundleID: "com.level", displayName: "Level",
                     destination: .noRedirect, volume: 60),
        ])
        await pollUntil {
            if case .capturing = perAppCapture.state(for: "com.level") { return true }
            return false
        }
        await pollUntil { capture.lastExcludedBundleIDs?.contains("com.level") == true }
        #expect(capture.lastExcludedBundleIDs?.contains("com.level") == true,
                "a leveled app must leave the whole-system tap — its audio comes back scaled")

        // A DRAG across the boundary must not thrash: bouncing 60 -> 100 -> 60
        // faster than the settle window leaves the tap up throughout, so no Core
        // Audio object is destroyed and no exclusion change rebuilds the
        // whole-system tap. Live 2026-08-29: without the settle window, one
        // back-and-forth drag produced eight teardown/rebuild cycles in 1.1 s
        // and the audio audibly fell back to the Mac each time.
        for volume in [100, 60, 100, 60] {
            backend.updateAppRoutes([
                AppRoute(bundleID: "com.level", displayName: "Level",
                         destination: .noRedirect, volume: volume),
            ])
        }
        if case .capturing = perAppCapture.state(for: "com.level") {} else {
            Issue.record("a drag across 100 must never drop the app's tap")
        }
        #expect(capture.lastExcludedBundleIDs?.contains("com.level") == true,
                "and the app stays out of the whole-system tap for the whole drag")

        // Back to 100 and LEFT there: the intercept STAYS engaged, at unity gain.
        // Disengaging would destroy the app's tap and rebuild the whole-system
        // tap, and while that tap is down the Mac's own speakers are unmuted —
        // the app is briefly heard on the Mac before the speaker takes over
        // again (live 2026-08-29). Staying put removes the transition entirely.
        let routingUpdatesBefore = capture.routingUpdates.count
        backend.updateAppRoutes([
            AppRoute(bundleID: "com.level", displayName: "Level", destination: .noRedirect),
        ])
        await pollUntil { capture.routingUpdates.count > routingUpdatesBefore }
        if case .capturing = perAppCapture.state(for: "com.level") {} else {
            Issue.record("a once-leveled app keeps its tap at 100 rather than rebuilding")
        }
        #expect(capture.lastExcludedBundleIDs?.contains("com.level") == true,
                "and stays out of the whole-system tap — the injector carries it at unity")

        // The memory is the previous set, so it self-clears with the route: drop
        // the app from the table and re-add it at 100.
        backend.updateAppRoutes([])
        await pollUntil { perAppCapture.state(for: "com.level") == .idle }
        backend.updateAppRoutes([
            AppRoute(bundleID: "com.level", displayName: "Level", destination: .noRedirect),
        ])
        await pollUntil { capture.lastExcludedBundleIDs?.contains("com.level") == false }
        #expect(perAppCapture.state(for: "com.level") == .idle,
                "a route that left the table forgets it was ever leveled")
        #expect(capture.lastExcludedBundleIDs?.contains("com.level") == false,
                "so a fresh No Redirect route at 100 is untouched again")
    }

    /// A leveled app is metered by the injector / local engine, so it must NOT
    /// also get a dedicated `.unmuted` metering-only tap. A plain sibling at
    /// volume 100 proves metering is otherwise working.
    @Test func aLeveledAppGetsNoMeteringOnlyTap() async {
        let metering = workingPerAppCapture(bundleIDs: ["com.level", "com.plain"])
        let (backend, engine, _) = makeBackend(
            injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.level"]),
            injectedMeteringCapture: metering)
        backend.captureCoordinator = FakeCapture()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        backend.setMeteringActive(true)
        backend.updateAppRoutes([
            AppRoute(bundleID: "com.level", displayName: "Level",
                     destination: .noRedirect, volume: 60),
            AppRoute(bundleID: "com.plain", displayName: "Plain", destination: .noRedirect),
        ])

        await pollUntil {
            if case .capturing = metering.state(for: "com.plain") { return true }
            return false
        }
        #expect(metering.state(for: "com.level") == .idle,
                "the leveled app's level comes from its own routing capture, not a second tap")
    }

    /// R5 / roadmap 008: a `.device` route DEMOTED to `.noRedirect` (target
    /// unreachable) must rejoin the system mix at FULL volume — a demotion is not
    /// a user choice to level, so it must never engage the intercept.
    @Test func aDemotedDeviceRouteBelow100DoesNotLevel() async {
        let perAppCapture = workingPerAppCapture(bundleIDs: ["com.demoted"])
        let (backend, engine, _) = makeBackend(injectedPerAppCapture: perAppCapture)
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        // "ghost" was never discovered, so the route is demoted for the duration.
        backend.updateAppRoutes([
            AppRoute(bundleID: "com.demoted", displayName: "Demoted",
                     destination: .device(id: "ghost"), volume: 60),
        ])
        await pollUntil { capture.routingUpdates.count >= 1 }
        await pollUntil {
            capture.lastExcludedBundleIDs?.contains("com.demoted") == false
                && perAppCapture.state(for: "com.demoted") == .idle
        }

        #expect(capture.lastExcludedBundleIDs?.contains("com.demoted") == false,
                "a demoted route plays in the whole-system mix, unattenuated")
        #expect(perAppCapture.state(for: "com.demoted") == .idle,
                "and is not tapped")
    }

    /// PRIVACY: an app on the excluded-apps denylist is never captured, whatever
    /// volume its row happens to hold — the denylist outranks the slider.
    @Test func anExcludedAppNeverLevels() async {
        let perAppCapture = workingPerAppCapture(bundleIDs: ["com.secret"])
        let (backend, engine, _) = makeBackend(injectedPerAppCapture: perAppCapture)
        backend.captureCoordinator = FakeCapture()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        backend.updateAppRoutes(
            [AppRoute(bundleID: "com.secret", displayName: "Secret",
                      destination: .noRedirect, volume: 30)],
            excludedBundleIDs: ["com.secret"])
        drainQueues(backend)   // a per-app tap starts on `captureControlQueue`

        #expect(perAppCapture.state(for: "com.secret") == .idle,
                "an excluded app must never be tapped for levelling")
    }

    /// While NOTHING is streaming there is no whole-system program to sum into,
    /// so a leveled app renders on the Mac through the local playback engine —
    /// the same pipeline a `.currentDevice` app uses.
    @Test func aLeveledAppRendersLocallyWhileTheWholeSystemCaptureIsOff() async {
        let perAppCapture = workingPerAppCapture(bundleIDs: ["com.level"])
        let (backend, engine, _) = makeBackend(injectedPerAppCapture: perAppCapture)
        backend.captureCoordinator = FakeCapture()
        let localPlayback = SpyLocalPlayback()
        backend.localPlaybackEngine = localPlayback
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        backend.updateAppRoutes([
            AppRoute(bundleID: "com.level", displayName: "Level",
                     destination: .noRedirect, volume: 40),
        ])

        await pollUntil { localPlayback.addedApps.contains { $0.bundleID == "com.level" } }
        #expect(abs((localPlayback.addedVolume(for: "com.level") ?? -1) - 0.4) <= 0.001,
                "the local player renders it at the row's own volume")
    }

    /// The `captureRunning` edge hands a leveled app between its two renderers:
    /// selecting an AirPlay device pulls its local player (its audio now rides the
    /// whole-system program through the injector), and deselecting gives it back.
    @Test func theCaptureGateEdgeMovesALeveledAppBetweenItsTwoRenderers() async {
        let perAppCapture = workingPerAppCapture(bundleIDs: ["com.level"])
        let (backend, engine, discovery) = makeBackend(injectedPerAppCapture: perAppCapture)
        backend.captureCoordinator = FakeCapture()
        let localPlayback = SpyLocalPlayback()
        backend.localPlaybackEngine = localPlayback
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        backend.updateAppRoutes([
            AppRoute(bundleID: "com.level", displayName: "Level",
                     destination: .noRedirect, volume: 40),
        ])
        await pollUntil { localPlayback.addedApps.contains { $0.bundleID == "com.level" } }

        // Streaming starts: the local player goes, the injector takes over.
        let device = ap2Device(id: "AA:BB:CC:DD:EE:71", name: "Leveled Speaker")
        await connectAP2(backend, engine, discovery, device)
        await pollUntil { localPlayback.removedApps.contains("com.level") }
        #expect(localPlayback.removedApps.contains("com.level"),
                "a leveled app must not ALSO render locally while the mix carries it")

        // Streaming stops: it comes back to the local engine.
        let addsBefore = localPlayback.addedApps.filter { $0.bundleID == "com.level" }.count
        backend.setOutputSet([])
        await pollUntil {
            localPlayback.addedApps.filter { $0.bundleID == "com.level" }.count > addsBefore
        }
        #expect(localPlayback.addedApps.filter { $0.bundleID == "com.level" }.count > addsBefore,
                "with nothing streaming the app has nowhere else to play")
    }

    // MARK: - Metering: three real level sources (T3)

    /// T3: a device that is ONLY a per-app redirect target (never a Selected
    /// Device, so `isSelected == false`) still gets a `.level` — driven by the RMS
    /// of the per-app stream bound to it. Pre-T3 the sole `.level` source was the
    /// whole-system tap fanned to selected devices, so a redirect-only device's
    /// meter was permanently dead; now `onMixedBuffer` → `emitStreamLevel` feeds it.
    @Test func redirectOnlyDeviceReceivesLevelFromItsStream() async {
        let registry = TapRegistry()
        let perAppCapture = registeringPerAppCapture(muteBehavior: .mutedWhenTapped, bundleIDs: ["com.foo"], into: registry)
        let (backend, engine, discovery) = makeBackend(injectedPerAppCapture: perAppCapture)
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:81", name: "Redirect Only")
        await startAndDiscover(backend, engine, discovery, device)

        backend.setMeteringActive(true)
        let (sink, task) = subscribeLevels(backend); defer { task.cancel() }

        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])
        await pollUntil { engine.streamAddCalls.contains { $0.0 == device.outputID } }
        await pollUntil {
            if case .capturing = perAppCapture.state(for: "com.foo") { return true }; return false
        }
        guard let tap = registry.tap(for: "com.foo") else {
            Issue.record("the routed app's per-app tap must have registered")
            return
        }

        // Precondition: the redirect target is NOT a Selected Device.
        #expect(backend.devices.first { $0.id == device.id }?.isSelected == false,
                       "a redirect target must not be in the output set (AGENTS.md)")

        tap.push(fingerprintedBuffer(fill: 0xAA, frames: 1000, atSecond: 1))

        await pollUntil { (sink.lastDeviceLevel(device.id) ?? 0) > 0 }
        #expect(sink.lastDeviceLevel(device.id) ?? 0 > 0,
                             "a redirect-only device must receive a .level from its per-app stream")
    }

    // MARK: - Per-app-only target connection state
    //
    // A speaker fed only by a per-app route is not a Selected Device, but its
    // row draws the ring and dot from `connectionState`, so the per-app bind
    // path reports that state while whole-system routing does not claim it.

    private func connectionState(_ backend: NativeBackend, _ id: String) -> ConnectionState? {
        backend.devices.first { $0.id == id }?.connectionState
    }

    /// Turns red if a per-app bind stops reporting `.connecting` while the op is in flight and `.connected` after it returns, or starts writing selection.
    @Test func perAppOnlyBindReportsConnectingThenConnected() async {
        let (backend, engine, discovery) = makeBackend(
            injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo"]))
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:C1", name: "Per-App Only")
        await startAndDiscover(backend, engine, discovery, device)

        let addHold = HoldPoint()
        engine.onAddOutputHold = { id, _ in
            if id == device.outputID { await addHold.hold() }
        }
        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])
        await pollUntil { addHold.entered }
        #expect(connectionState(backend, device.id) == .connecting,
                "the leg is starting: the row breathes before the bind returns")

        addHold.open()
        await pollUntil { self.connectionState(backend, device.id) == .connected }
        #expect(connectionState(backend, device.id) == .connected)
        #expect(backend.devices.first { $0.id == device.id }?.isSelected == false,
                "a per-app target never joins the output set")
        #expect(backend.stateQueue.sync { backend.added.isEmpty },
                "a per-app session is not a whole-system session")
    }

    /// Turns red if `applyEngineState`'s good-transition arm reads `desiredOn[id] == nil` as desired on and marks a per-app-only session selected and added.
    @Test func aStreamingReportForAPerAppSessionNeverSelectsADeviceWithNoWholeSystemIntent() async {
        let (backend, engine, discovery) = makeBackend(
            injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo"]))
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:C8", name: "Never Selected")
        await startAndDiscover(backend, engine, discovery, device)
        let marker = await discoverMarker(backend, discovery)

        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])
        await pollUntil { self.connectionState(backend, device.id) == .connected }
        engine.pushState(device.outputID, .streaming)
        // State reports are applied in order, so once the marker's has been,
        // the streaming report has been too.
        await awaitStateReportsApplied(backend, engine, marker: marker)

        #expect(backend.devices.first { $0.id == device.id }?.isSelected == false,
                "no whole-system intent: a streaming report must not select the device")
        #expect(backend.stateQueue.sync { backend.added.isEmpty },
                "a per-app session is not a whole-system session")
        #expect(connectionState(backend, device.id) == .connected)
        #expect(backend.stateQueue.sync { backend.desiredOn[device.id] == nil })
    }

    /// The defect this turns red: a speaker only an app is routed to read off, or was left without its level pushed again, after the engine restarted its session on AirPlay 2.
    @Test func engineRestartOfAPerAppOnlySpeakerReadsConnectedAgain() async {
        let (backend, engine, discovery) = makeBackend(
            injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo"]))
        defer { backend.stop() }
        let routed = ap2Device(id: "AA:BB:CC:DD:EE:D7", name: "Routed")
        let idle = ap2Device(id: "AA:BB:CC:DD:EE:D8", name: "Idle")
        await startAndDiscoverPair(backend, engine, discovery, routed, idle)

        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: routed.id)])
        await pollUntil { self.connectionState(backend, routed.id) == .connected }
        await pollUntil { backend.stateQueue.sync { !backend.volumeInFlight.contains(routed.outputID) } }
        func routedVolumeCalls() -> Int { engine.volumeCalls.filter { $0.0 == routed.outputID }.count }
        let before = routedVolumeCalls()

        // The ordinary bind's own streaming echo pushes no level: none issued
        // (still in flight) and none landed.
        backend.applyEngineState(outputID: routed.outputID, state: .streaming)
        #expect(!backend.stateQueue.sync { backend.volumeInFlight.contains(routed.outputID) })
        #expect(routedVolumeCalls() == before)

        // The engine's own restart: a stop, then the session streaming again.
        backend.applyEngineState(outputID: routed.outputID, state: .stopped)
        #expect(connectionState(backend, routed.id) == .off)
        backend.applyEngineState(outputID: routed.outputID, state: .streaming)
        #expect(connectionState(backend, routed.id) == .connected)
        let expected = backend.stateQueue.sync {
            backend.engineVolume(forID: routed.id, uiVolume: backend.known[routed.id]!.volume)
        }
        #expect(await waitForVolumePush(engine, routed.outputID, expected),
                "the re-made session must get its level pushed again")
        await pollUntil { backend.stateQueue.sync { !backend.volumeInFlight.contains(routed.outputID) } }
        #expect(routedVolumeCalls() == before + 1)

        // No app route and no whole-system intent: the same pair leaves it off.
        backend.applyEngineState(outputID: idle.outputID, state: .stopped)
        backend.applyEngineState(outputID: idle.outputID, state: .streaming)
        #expect(connectionState(backend, idle.id) == .off)
    }

    /// The defect this turns red: a speaker turned off while the engine was restarting its session on AirPlay 2 kept a live session, because the app no longer counted it as playing and never asked the engine to stop.
    @Test func deselectDuringTheEnginesOwnRestartStillStopsTheSession() async {
        let (backend, engine, discovery) = makeBackend()
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:D9", name: "Race Test")
        await startSelectAndStream(backend, engine, discovery, FakeCapture(), device)
        await pollUntil { backend.stateQueue.sync { backend.added.contains(device.id) } }
        await awaitConvergesSettled(backend)

        // The engine's own restart reports `.stopped` first, which drops the
        // speaker from `added` while the engine starts it again.
        backend.applyEngineState(outputID: device.outputID, state: .stopped)
        func removes() -> Int { engine.removedIDs.filter { $0 == device.outputID }.count }
        let before = removes()

        backend.setOutputSet([])
        await pollUntil { removes() == before + 1 }
        await awaitConvergesSettled(backend)
        #expect(removes() == before + 1, "the deselect must reach the engine exactly once")
    }

    /// The defect this turns red: an ordinary deselect sent the engine two stops.
    @Test func plainDeselectStopsTheSessionOnce() async {
        let (backend, engine, discovery) = makeBackend()
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:DA", name: "Plain")
        await startSelectAndStream(backend, engine, discovery, FakeCapture(), device)
        await pollUntil { backend.stateQueue.sync { backend.added.contains(device.id) } }
        await awaitConvergesSettled(backend)

        backend.setOutputSet([])
        await pollUntil { engine.removedIDs.contains(device.outputID) }
        await awaitConvergesSettled(backend)
        #expect(engine.removedIDs.filter { $0 == device.outputID }.count == 1)
        #expect(!backend.stateQueue.sync { backend.deselectStopOwed.contains(device.id) })
    }

    /// The defect this turns red: a whole-system deselect stopped the session of a speaker an app is routed to.
    @Test func deselectOfASpeakerAnAppIsRoutedToSendsNoEngineStop() async {
        let (backend, engine, discovery) = makeBackend(
            injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo"]))
        defer { backend.stop() }
        let routed = ap2Device(id: "AA:BB:CC:DD:EE:DB", name: "Routed")
        await startAndDiscover(backend, engine, discovery, routed)
        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: routed.id)])
        await pollUntil { self.connectionState(backend, routed.id) == .connected }
        await awaitConvergesSettled(backend)
        let before = engine.removedIDs.filter { $0 == routed.outputID }.count

        // An owed stop on a speaker that is not in `added` but has an app's session.
        backend.stateQueue.sync {
            backend.desiredOn[routed.id] = false
            backend.deselectStopOwed.insert(routed.id)
            backend.converging.insert(routed.id)
        }
        await backend.convergeDevice(id: routed.id, outputID: routed.outputID)
        await awaitConvergesSettled(backend)

        #expect(engine.removedIDs.filter { $0 == routed.outputID }.count == before)
        #expect(!backend.stateQueue.sync { backend.deselectStopOwed.contains(routed.id) })
        #expect(connectionState(backend, routed.id) == .connected)
    }

    /// The defect this turns red: a deselect that landed while another routine held the speaker's converge slot never got its owed stop, because releasing the slot requeued only on a wanted-versus-playing mismatch.
    @Test func owedStopIsIssuedWhenTheConvergeSlotIsReleased() async {
        let (backend, engine, discovery) = makeBackend()
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:DC", name: "Slot Held")
        await startAndDiscover(backend, engine, discovery, device)
        await awaitConvergesSettled(backend)
        let before = engine.removedIDs.filter { $0 == device.outputID }.count

        // The deselect landed while another routine held the slot; it now lets go.
        let action = backend.stateQueue.sync {
            backend.desiredOn[device.id] = false
            backend.deselectStopOwed.insert(device.id)
            backend.converging.insert(device.id)
            return backend.releaseConvergingAndRequeueIfNeeded(id: device.id)
        }
        #expect(action.requeue == device.outputID)

        await backend.convergeDevice(id: device.id, outputID: device.outputID)
        await awaitConvergesSettled(backend)
        #expect(engine.removedIDs.filter { $0 == device.outputID }.count == before + 1)
        #expect(!backend.stateQueue.sync { backend.deselectStopOwed.contains(device.id) })
    }

    /// Turns red if a thrown per-app bind stops reporting `.failed(.unknown)`.
    @Test func perAppOnlyBindThatThrowsReportsFailed() async {
        let (backend, engine, discovery) = makeBackend(
            injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo"]))
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:C2", name: "Refusing Receiver")
        await startAndDiscover(backend, engine, discovery, device)
        engine.addFailures = [device.outputID.rawValue]

        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])
        await pollUntil {
            if case .failed = self.connectionState(backend, device.id) { return true }; return false
        }
        guard case .failed(let failure) = connectionState(backend, device.id) else {
            Issue.record("a failed per-app bind must leave the row failed"); return
        }
        #expect(failure.cause == .unknown)
    }

    /// Turns red if `isRouteTargetReachableLocked` stops reading a speaker that waits for a password as unreachable (the app stays out of the system mix, bound to a refused session), or if `droppedByOwnFailureLocked` stops keeping that `.awaitingPassword` through the unbind (the `.off` re-arms the route and it binds again).
    @Test func perAppRouteToAPasswordSpeakerAwaitingAPasswordRejoinsTheSystemMix() async {
        let perApp = workingPerAppCapture(bundleIDs: ["com.foo"])
        let (backend, engine, discovery) = makeBackend(injectedPerAppCapture: perApp)
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:C9", name: "Locked Speaker", access: .password)
        await startAndDiscover(backend, engine, discovery, device)
        engine.addFailures = [device.outputID.rawValue]
        engine.addFailureError = .passwordRequired
        engine.onMirroredAddFailure = { _ in
            await pollUntil { self.connectionState(backend, device.id) == .awaitingPassword }
        }
        let binds = { engine.streamAddCalls.filter { $0.0 == device.outputID }.count }

        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])
        await pollUntil { binds() == 1 }
        await pollUntil {
            perApp.state(for: "com.foo") == .idle
                && backend.stateQueue.sync { backend.streamBindings[device.id] == nil }
        }
        // A second bind would be queued on `bindTail` behind the failed one.
        await pollUntil { engine.opsInFlight(for: device.outputID) == 0 }
        await awaitBindsSettled(backend)

        #expect(perApp.state(for: "com.foo") == .idle,
                "its per-app tap stops, so the app rejoins the whole-system mix while the speaker waits for a password")
        #expect(backend.devices.first { $0.id == device.id }?.isAvailable == true,
                "the row stays available so it offers Enter password")
        #expect(connectionState(backend, device.id) == .awaitingPassword,
                "the unbind keeps the password demand instead of writing .off")
        #expect(binds() == 1, "no second bind into the same refusal")

        engine.addFailures = []
        backend.stateQueue.sync { backend.setConnectionState(.connected, for: device.id) }
        await pollUntil { binds() == 2 }
        await pollUntil { perApp.state(for: "com.foo") != .idle }
        #expect(binds() == 2, "the .connected edge re-binds the route")
        #expect(perApp.state(for: "com.foo") != .idle,
                "the replayed route restarts the app's own tap")
    }

    /// Turns red if `retryOutput` ignores a per-app-only speaker waiting for a
    /// password (the typed password never reaches the engine and the sheet
    /// stays on Connecting), feeds it after the bind instead of before, or adds
    /// the speaker to the whole-system set.
    @Test func perAppOnlyPasswordSpeakerRebindsAfterItsPasswordIsSubmitted() async {
        let perApp = workingPerAppCapture(bundleIDs: ["com.foo"])
        let (backend, engine, discovery) = makeBackend(injectedPerAppCapture: perApp)
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:C9", name: "Locked Speaker", access: .password)
        await startAndDiscover(backend, engine, discovery, device)
        engine.addFailures = [device.outputID.rawValue]
        engine.addFailureError = .passwordRequired
        engine.onMirroredAddFailure = { _ in
            await pollUntil { self.connectionState(backend, device.id) == .awaitingPassword }
        }
        let binds = { engine.streamAddCalls.filter { $0.0 == device.outputID }.count }

        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])
        await pollUntil { binds() == 1 }
        await pollUntil {
            perApp.state(for: "com.foo") == .idle
                && backend.stateQueue.sync { backend.streamBindings[device.id] == nil }
        }
        // A second bind would be queued on `bindTail` behind the failed one.
        await pollUntil { engine.opsInFlight(for: device.outputID) == 0 }
        await awaitBindsSettled(backend)
        #expect(binds() == 1, "no second bind into the same refusal")

        engine.addFailures = []
        await submitAndWait(backend, "secret", for: device.id)
        backend.retryOutput(device.id)
        await pollUntil { binds() == 2 }
        #expect(engine.fedDescriptorList.last?.password == "secret")
        await pollUntil { self.connectionState(backend, device.id) == .connected }
        #expect(backend.devices.first { $0.id == device.id }?.isSelected == false)
        #expect(backend.stateQueue.sync { !backend.expectedSelected.contains(device.id) })
    }

    /// Turns red if `retryOutput`'s per-app password arm stops restoring
    /// `isAvailable` with its `.off` write: a refused typed password
    /// leaves the row unavailable, eligibility never flips, and the retyped
    /// password is never bound.
    @Test func perAppOnlyPasswordSpeakerRebindsAfterARefusedPasswordIsRetyped() async {
        let perApp = workingPerAppCapture(bundleIDs: ["com.foo"])
        let (backend, engine, discovery) = makeBackend(injectedPerAppCapture: perApp)
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:C9", name: "Locked Speaker", access: .password)
        await startAndDiscover(backend, engine, discovery, device)
        engine.addFailures = [device.outputID.rawValue]
        engine.addFailureError = .passwordRequired
        engine.onMirroredAddFailure = { _ in
            await pollUntil {
                self.connectionState(backend, device.id) == .awaitingPassword
                    || self.failureCause(backend, device.id) == .authRequired
            }
        }
        let binds = { engine.streamAddCalls.filter { $0.0 == device.outputID }.count }
        let isAvailable = { backend.devices.first { $0.id == device.id }?.isAvailable }
        // The binding drops as soon as the pushed failure is applied, while the
        // scripted add is still in flight; waiting on the binding alone let the
        // test retype and retry inside one poll gap of `onMirroredAddFailure`,
        // which then never saw the failure and held the add for 120 s.
        let unbound = {
            engine.opsInFlight(for: device.outputID) == 0
                && backend.stateQueue.sync { backend.streamBindings[device.id] == nil }
        }

        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])
        await pollUntil { binds() == 1 }
        await pollUntil { perApp.state(for: "com.foo") == .idle && unbound() }

        await submitAndWait(backend, "wrong", for: device.id)
        backend.retryOutput(device.id)
        await pollUntil { binds() == 2 }
        await pollUntil { isAvailable() == false && unbound() }
        #expect(failureCause(backend, device.id) == .authRequired)
        #expect(isAvailable() == false, "a refused typed password leaves the row unavailable")

        engine.addFailures = []
        await submitAndWait(backend, "right", for: device.id)
        backend.retryOutput(device.id)
        await pollUntil { binds() == 3 }
        #expect(binds() == 3, "the retyped password binds the route again")
        #expect(engine.fedDescriptorList.last?.password == "right")
        await pollUntil { self.connectionState(backend, device.id) == .connected }
        #expect(connectionState(backend, device.id) == .connected)
    }

    /// Turns red if `updateAppRoutes` stops writing `.off` for a password-waiting speaker the user's route table no longer names (the row keeps showing Enter password with nothing routed to it).
    @Test func removingTheRouteToAPasswordWaitingSpeakerTurnsItsRowOff() async {
        let perApp = workingPerAppCapture(bundleIDs: ["com.foo"])
        let (backend, engine, discovery) = makeBackend(injectedPerAppCapture: perApp)
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:C9", name: "Locked Speaker", access: .password)
        await startAndDiscover(backend, engine, discovery, device)
        engine.addFailures = [device.outputID.rawValue]
        engine.addFailureError = .passwordRequired
        engine.onMirroredAddFailure = { _ in
            await pollUntil { self.connectionState(backend, device.id) == .awaitingPassword }
        }
        let binds = { engine.streamAddCalls.filter { $0.0 == device.outputID }.count }

        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])
        await pollUntil { binds() == 1 }
        await pollUntil {
            perApp.state(for: "com.foo") == .idle
                && backend.stateQueue.sync { backend.streamBindings[device.id] == nil }
        }
        // A second bind would be queued on `bindTail` behind the failed one.
        await pollUntil { engine.opsInFlight(for: device.outputID) == 0 }
        await awaitBindsSettled(backend)
        #expect(binds() == 1)
        #expect(connectionState(backend, device.id) == .awaitingPassword)
        #expect(backend.devices.first { $0.id == device.id }?.isAvailable == true)

        backend.updateAppRoutes([])
        await pollUntil { self.connectionState(backend, device.id) == .off }
        await awaitBindsSettled(backend)

        #expect(connectionState(backend, device.id) == .off)
        #expect(binds() == 1, "removing the route binds nothing")
        #expect(perApp.state(for: "com.foo") == .idle)
    }

    /// Turns red if a per-app bind refused for want of a clock stops reporting `.failed(.timingUnavailable)`, or if removing that route leaves the row `.failed` instead of `.off`.
    @Test func perAppOnlyBindRefusedByThePTPGateReportsTimingUnavailable() async {
        let activator = ScriptedPTPHelperActivator(
            willWaitForClock: false, outcome: .needsApproval(.requiresApproval))
        let (backend, engine, discovery) = makeBackend(
            ptpHelperActivator: activator,
            injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo"]))
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:C3", name: "Clockless")
        await startAndDiscover(backend, engine, discovery, device)

        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])
        await pollUntil {
            if case .failed = self.connectionState(backend, device.id) { return true }; return false
        }
        guard case .failed(let failure) = connectionState(backend, device.id) else {
            Issue.record("a clockless per-app bind must leave the row failed"); return
        }
        #expect(failure.cause == .timingUnavailable)

        // The refusal dropped the device's stream slot; the route's removal must still reach it.
        backend.updateAppRoutes([])
        await pollUntil { self.connectionState(backend, device.id) == .off }
        #expect(connectionState(backend, device.id) == .off,
                "a removed route must clear the refused bind's failed ring")
    }

    /// Turns red if a bind that outlives its route writes `.connecting` or `.connected` back.
    @Test func aBindThatOutlivesItsRouteLeavesTheRowOff() async {
        let (backend, engine, discovery) = makeBackend(
            injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo"]))
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:C8", name: "Outlived")
        await startAndDiscover(backend, engine, discovery, device)

        let addHold = HoldPoint()
        engine.onAddOutputHold = { id, _ in
            if id == device.outputID { await addHold.hold() }
        }
        defer { addHold.open() }
        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])
        await pollUntil { addHold.entered }
        backend.updateAppRoutes([])
        await pollUntil { self.connectionState(backend, device.id) == .off }

        addHold.open()
        // The queued unbind runs after the bind returns, so its remove marks
        // the moment any write from the bind's tail has already landed.
        await pollUntil { engine.removed.contains(device.outputID) }
        #expect(connectionState(backend, device.id) == .off,
                "the route is gone: the late bind return must not light the row")
    }

    /// Turns red if removing the route stops returning a per-app-only target to `.off`, including from `.failed`.
    @Test func removingThePerAppRouteReportsOffEvenFromFailed() async {
        let (backend, engine, discovery) = makeBackend(
            injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo"]))
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:C4", name: "Route Removed")
        await startAndDiscover(backend, engine, discovery, device)

        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])
        await pollUntil { self.connectionState(backend, device.id) == .connected }
        backend.updateAppRoutes([])
        await pollUntil { self.connectionState(backend, device.id) == .off }
        #expect(connectionState(backend, device.id) == .off)

        engine.addFailures = [device.outputID.rawValue]
        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])
        await pollUntil {
            if case .failed = self.connectionState(backend, device.id) { return true }; return false
        }
        backend.updateAppRoutes([])
        await pollUntil { self.connectionState(backend, device.id) == .off }
        #expect(connectionState(backend, device.id) == .off,
                "a removed route leaves nothing to fail: the failure story ends with it")
    }

    /// Turns red if the per-app path writes connection state for a device whole-system routing has claimed.
    @Test func selectingARoutedDeviceLeavesItsStateToTheWholeSystemPath() async {
        let (backend, engine, discovery) = makeBackend(
            injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo"]))
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:C5", name: "Contested")
        await startAndDiscover(backend, engine, discovery, device)
        let (routedApps, sub) = subscribeRoutedApps(backend, deviceID: device.id)
        defer { sub.cancel() }

        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])
        await pollUntil { self.connectionState(backend, device.id) == .connected }

        backend.setOutputSet([device.id])
        await pollUntil { onAWholeSystemStream(engine, device.outputID) }
        await pollUntil { routedApps.last?.isEmpty == true }
        await pollUntil { self.connectionState(backend, device.id) == .connected }
        // The demoted route's unbind runs on `bindTail`.
        await awaitBindsSettled(backend)
        #expect(connectionState(backend, device.id) == .connected,
                "the demoted route's unbind must not turn a whole-system speaker off")
        #expect(backend.devices.first { $0.id == device.id }?.isSelected == true)
    }

    /// Turns red if a route dropped by the speaker's own failure writes `.off` over the engine's `.failed`.
    @Test func perAppSessionFailingOutOfBandReportsFailed() async {
        let (backend, engine, discovery) = makeBackend(
            injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo", "com.bar"]))
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:C6", name: "Dropped")
        await startAndDiscover(backend, engine, discovery, device)

        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])
        await pollUntil { self.connectionState(backend, device.id) == .connected }
        engine.pushState(device.outputID, .failed)
        await pollUntil { engine.removed.contains(device.outputID) }
        let dropped = ConnectionState.failed(
            ConnectionFailure(cause: .droppedMidStream, detail: "engine state: failed"))
        let row = backend.devices.first { $0.id == device.id }
        #expect(row?.connectionState == dropped,
                "the route the failure dropped must not write `.off` over the engine's cause")
        #expect(row?.isAvailable == false)
        #expect(row?.isSelected == false)
        #expect(backend.stateQueue.sync { backend.routedAppNames[device.id] ?? [] }.isEmpty,
                "a dropped route leaves no routed apps on the row")

        // The user removing the route later still leaves `.failed`: the speaker is unavailable.
        backend.updateAppRoutes([])
        await awaitBindsSettled(backend)
        #expect(connectionState(backend, device.id) == dropped,
                "removing a route the speaker's failure already dropped must keep the failure")

        // A session that never connected reads `.unknown`.
        let fresh = ap2Device(id: "AA:BB:CC:DD:EE:C7", name: "Never Connected")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == fresh.id } else { return false } }
        } after: { discovery.fire(.appeared(fresh)) }
        await pollUntil { engine.fedIDs.contains(fresh.outputID) }
        let addHold = HoldPoint()
        engine.onAddOutputHold = { id, _ in
            if id == fresh.outputID { await addHold.hold() }
        }
        defer { addHold.open() }
        backend.updateAppRoutes([route("com.bar", name: "Bar", toDevice: fresh.id)])
        await pollUntil { addHold.entered }
        engine.pushState(fresh.outputID, .failed)
        await pollUntil {
            if case .failed = self.connectionState(backend, fresh.id) { return true }; return false
        }
        guard case .failed(let neverUp) = connectionState(backend, fresh.id) else {
            Issue.record("an engine failure on a starting per-app session must fail the row"); return
        }
        #expect(neverUp.cause == .unknown)
    }

    /// A group route names a SET of speakers. The device meter's source
    /// contribution fans out from the app's PRE-volume level; if that fan-out
    /// matches `.device` routes only, a group-routed app plays out of every
    /// member while no member's bar moves. Trap: the app's own `.appLevel` row
    /// still works, so the fault shows only on the members.
    /// `redirectOnlyDeviceReceivesLevelFromItsStream` above is the
    /// single-device control.
    @Test func groupRouteFeedsTheMeterOfEveryMember() async {
        let registry = TapRegistry()
        let perAppCapture = registeringPerAppCapture(
            muteBehavior: .mutedWhenTapped, bundleIDs: ["com.foo.player"], into: registry)
        let (backend, engine, discovery) = makeBackend(injectedPerAppCapture: perAppCapture)
        defer { backend.stop() }
        let mixer = ap2Device(id: "AA:BB:CC:DD:EE:94", name: "Mixer")
        let move = ap2Device(id: "AA:BB:CC:DD:EE:95", name: "Move 2")
        await startAndDiscoverPair(backend, engine, discovery, mixer, move)

        backend.setMeteringActive(true)
        let (sink, task) = subscribeLevels(backend); defer { task.cancel() }

        backend.updateAppRoutes(
            [groupRoute("com.foo.player", name: "Foo", toGroup: "groupy")],
            groupTargets: ["groupy": GroupRouteTarget(
                memberVolumes: [mixer.id: 100, move.id: 100])])

        await pollUntil {
            engine.streamAddCalls.contains { $0.0 == mixer.outputID }
                && engine.streamAddCalls.contains { $0.0 == move.outputID }
        }
        await pollUntil {
            if case .capturing = perAppCapture.state(for: "com.foo.player") { return true }
            return false
        }
        guard let tap = registry.tap(for: "com.foo.player") else {
            Issue.record("a group route must start the routed app's per-app capture")
            return
        }

        tap.push(fingerprintedBuffer(fill: 0xAA, frames: 1000, atSecond: 1))

        // Asserted so a failure separates "no audio flowed" from "the fan-out
        // missed".
        await pollUntil { sink.hasAppLevel("com.foo.player") }
        #expect(sink.hasAppLevel("com.foo.player"),
                "a group-routed app must still report its own .appLevel")

        await pollUntil {
            (sink.lastDeviceLevel(mixer.id) ?? 0) > 0 && (sink.lastDeviceLevel(move.id) ?? 0) > 0
        }
        #expect((sink.lastDeviceLevel(mixer.id) ?? 0) > 0,
                "every member of a routed group must receive a .level from the app feeding it")
        #expect((sink.lastDeviceLevel(move.id) ?? 0) > 0,
                "the group's SECOND member must be metered too — not just the first")
    }

    /// T3: a device's `.level` is the MAX of its whole-system and app-stream
    /// contributions.
    ///
    /// SUPERSEDED SHAPE (roadmap 008): this test originally made ONE device both
    /// a Selected Device and a live redirect target and pushed both sources at
    /// once — a state the scope arbiter now structurally prevents (the route is
    /// demoted while the device is selected; see
    /// `redirectToASelectedDeviceNeverBindsAtAll`). Each side of the MAX is
    /// proven in the state that can now actually carry it: the stream drives the
    /// meter while the device is a redirect-only target, and selecting the
    /// device (which demotes the route and tears its stream) hands the meter to
    /// the system side — with the demoted stream contributing nothing.
    @Test func deviceFedBySystemAndStreamReportsMax() async {
        let registry = TapRegistry()
        let perAppCapture = registeringPerAppCapture(muteBehavior: .mutedWhenTapped, bundleIDs: ["com.foo"], into: registry)
        let (backend, engine, discovery) = makeBackend(injectedPerAppCapture: perAppCapture)
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        defer { backend.stop() }

        let device = ap2Device(id: "AA:BB:CC:DD:EE:82", name: "Both Sources")
        await startAndDiscover(backend, engine, discovery, device)

        backend.setMeteringActive(true)

        // Redirect-only target first: the stream contribution drives the meter.
        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])
        await pollUntil { engine.streamAddCalls.contains { $0.0 == device.outputID } }
        let stream = engine.streamAddCalls.first { $0.0 == device.outputID }?.1 ?? 0
        await pollUntil {
            if case .capturing = perAppCapture.state(for: "com.foo") { return true }; return false
        }
        guard let tap = registry.tap(for: "com.foo") else {
            Issue.record("the routed app's per-app tap must have registered")
            return
        }

        let (sink, task) = subscribeLevels(backend); defer { task.cancel() }

        // Stream side: 0xAA ≈ 0.667 — MAX(no system contribution, stream).
        tap.push(fingerprintedBuffer(fill: 0xAA, frames: 1000, atSecond: 1))
        await pollUntil { engine.rawWriteCalls.contains { $0.streamId == stream } }
        await pollUntil {
            let l = sink.lastDeviceLevel(device.id) ?? 0
            return l > 0.4 && l < 0.9
        }
        let streamDriven = sink.lastDeviceLevel(device.id) ?? 0
        #expect(streamDriven > 0.4 && streamDriven < 0.9,
                "a redirect-only device's stream (~0.667) must drive its level — MAX(0, stream)")

        // Select the device: the arbiter demotes the route (its stream is torn
        // down), and the system contribution now owns the meter.
        backend.setOutputSet([device.id])
        await pollUntil { backend.devices.first { $0.id == device.id }?.isSelected == true }
        await pollUntil { capture.meteringActive }
        await pollUntil { backend.test_scopeConflict(deviceID: device.id) != nil }

        capture.fireLevelIfActive(0.95)
        await pollUntil { (sink.lastDeviceLevel(device.id) ?? 0) > 0.9 }
        #expect(sink.lastDeviceLevel(device.id) ?? 0 > 0.9,
                "once selected, the system contribution (0.95) must drive the level — the demoted stream contributes nothing")
    }

    /// T3: unbinding a device's per-app stream (a destination-set change) emits a
    /// FINAL combined `.level` for it — dropping to its system contribution, here 0
    /// because it's unselected — so a torn-down stream can't leave a stuck meter.
    @Test func unbindingStreamZeroesDeviceLevel() async {
        let registry = TapRegistry()
        let perAppCapture = registeringPerAppCapture(muteBehavior: .mutedWhenTapped, bundleIDs: ["com.foo"], into: registry)
        let (backend, engine, discovery) = makeBackend(injectedPerAppCapture: perAppCapture)
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:83", name: "Unbind Target")
        await startAndDiscover(backend, engine, discovery, device)

        backend.setMeteringActive(true)
        let (sink, task) = subscribeLevels(backend); defer { task.cancel() }

        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])
        await pollUntil { engine.streamAddCalls.contains { $0.0 == device.outputID } }
        await pollUntil {
            if case .capturing = perAppCapture.state(for: "com.foo") { return true }; return false
        }
        guard let tap = registry.tap(for: "com.foo") else {
            Issue.record("the routed app's per-app tap must have registered")
            return
        }
        tap.push(fingerprintedBuffer(fill: 0xAA, frames: 1000, atSecond: 1))
        await pollUntil { (sink.lastDeviceLevel(device.id) ?? 0) > 0 }

        // Fully de-route the app: the device unbinds its stream.
        backend.updateAppRoutes([])
        await pollUntil { engine.removedIDs.contains(device.outputID) }

        // The device's meter must settle back to 0 (no stream, not selected).
        await pollUntil { sink.lastDeviceLevel(device.id) == 0 }
        #expect(sink.lastDeviceLevel(device.id) == 0,
                       "a torn-down stream must emit a final .level of 0, not leave a stuck bar")
    }

    /// T3: `.appLevel` for a `.noRedirect` LISTED app comes from a dedicated
    /// metering-only tap that is started ONLY while metering is active. Nothing is
    /// captured (and no `.appLevel` fires) while metering is off; turning it on
    /// starts the tap and the app's raw RMS flows as `.appLevel`.
    @Test func noRedirectAppLevelOnlyWhileMeteringActive() async {
        let registry = TapRegistry()
        let metering = registeringPerAppCapture(muteBehavior: .unmuted, bundleIDs: ["com.plain"], into: registry)
        let (backend, engine, discovery) = makeBackend(injectedMeteringCapture: metering)
        defer { backend.stop() }
        backend.start(); await waitUntilStarted(engine)
        _ = discovery

        let (sink, task) = subscribeLevels(backend); defer { task.cancel() }

        // Listed but metering INACTIVE: no metering-only tap, no .appLevel.
        backend.updateAppRoutes([AppRoute(bundleID: "com.plain", displayName: "Plain")])
        drainQueues(backend)   // a metering tap starts on `captureControlQueue`
        if case .idle = metering.state(for: "com.plain") {} else {
            Issue.record("no metering-only tap may start while metering is inactive")
        }
        #expect(registry.tap(for: "com.plain") == nil, "no tap should exist for com.plain yet")
        #expect(!(sink.hasAppLevel("com.plain")), "no .appLevel may fire while metering is inactive")

        // Turn metering on: its metering-only tap starts and reaches capturing.
        backend.setMeteringActive(true)
        await pollUntil {
            if case .capturing = metering.state(for: "com.plain") { return true }; return false
        }
        guard let tap = registry.tap(for: "com.plain") else {
            Issue.record("the metering-only tap must register once metering is active")
            return
        }
        tap.push(float32Buffer(amplitude: 0.5, frames: 512, atSecond: 1))

        await pollUntil { sink.hasAppLevel("com.plain") }
        #expect(sink.lastAppLevel("com.plain") ?? 0 > 0,
                             "a .noRedirect listed app must emit .appLevel from its metering-only tap")
    }

    /// The listen-only tap that meters the Mac runs only while levels are wanted
    /// and the sending capture is off, and stops across sleep. Turns red if the
    /// listen tap starts while capture runs, survives capture start, sleep or
    /// levels stopping, or never starts when the popover opens with the Mac alone.
    @Test func localMeterTapRunsOnlyWhileLevelsFlowAndCaptureIsOff() async {
        let (backend, engine, discovery) = makeBackend()
        let capture = FakeCapture()
        let listen = FakeCapture()
        backend.captureCoordinator = capture
        backend.localMeterCapture = listen
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:81", name: "Meter Speaker")
        await startAndDiscover(backend, engine, discovery, device)
        #expect(listen.ops.isEmpty, "levels are not wanted yet, so the listen tap must not start")

        backend.setMeteringActive(true)
        await pollUntil { listen.isCapturing }
        #expect(listen.ops == ["start"])

        backend.setOutputSet([device.id])
        await pollUntil { capture.isCapturing && !listen.isCapturing }
        #expect(listen.ops == ["start", "stop"], "the sending capture took over, so the listen tap must stop")

        backend.setOutputSet([])
        await pollUntil { listen.isCapturing }

        backend.handleSystemWillSleep()
        await pollUntil { !listen.isCapturing }
        backend.handleSystemDidWake()
        await pollUntil { listen.isCapturing }

        backend.setMeteringActive(false)
        await pollUntil { !listen.isCapturing }
        #expect(listen.ops == ["start", "stop", "start", "stop", "start", "stop"])
    }

    /// With the Mac playing alone, its bar reads the listen-only tap's level and
    /// drops to 0 when the sending capture takes over. Turns red if `isMeterable`
    /// stops counting the listen tap, its `onLevel` is no longer wired to
    /// `noteSystemRMS`, or the bar is not re-emitted to 0 when the tap stops.
    @Test func localDeviceLevelComesFromTheListenOnlyTapWhileTheMacPlaysAlone() async {
        let (backend, engine, discovery) = makeBackend()
        let capture = FakeCapture()
        let listen = FakeCapture()
        backend.captureCoordinator = capture
        backend.localMeterCapture = listen
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:82", name: "Meter Speaker")
        await startAndDiscover(backend, engine, discovery, device)

        backend.setMeteringActive(true)
        await pollUntil { listen.isCapturing && listen.meteringActive }
        let (levels, task) = subscribeLevels(backend); defer { task.cancel() }
        await pollUntil {
            listen.fireLevelIfActive(0.6)
            return (levels.lastDeviceLevel(NativeBackend.localDeviceID) ?? 0) > 0
        }
        #expect(abs((levels.lastDeviceLevel(NativeBackend.localDeviceID) ?? 0) - 0.6) <= 0.001,
                "the Mac playing alone must show the listen-only tap's level")

        backend.setOutputSet([device.id])
        await pollUntil { !listen.isCapturing }
        await pollUntil { levels.lastDeviceLevel(NativeBackend.localDeviceID) == 0 }
    }

    /// The listen-only tap leaves out the same routed-away and user-excluded apps
    /// the sending capture does. Turns red if `updateAppRoutes` stops handing the
    /// listen tap the routed-away apps or the user's excluded apps.
    @Test func localMeterTapExcludesRoutedAndExcludedAppsLikeTheMainCapture() async {
        let (backend, engine, discovery) = makeBackend()
        let capture = FakeCapture()
        let listen = FakeCapture()
        backend.captureCoordinator = capture
        backend.localMeterCapture = listen
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:83", name: "Meter Speaker")
        await startAndDiscover(backend, engine, discovery, device)

        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)],
                                excludedBundleIDs: ["com.secret"])
        await pollUntil { listen.lastExcludedBundleIDs == ["com.foo", "com.secret"] }
        #expect(listen.lastExcludedBundleIDs == ["com.foo", "com.secret"])
        #expect(capture.lastExcludedBundleIDs == ["com.foo", "com.secret"])
    }

    /// D3, app half: `.appLevel` rides the SAME leading/trailing-edge sampler the
    /// per-device `.level` does, keyed by bundle id. A tap delivering buffers far
    /// above the ~25 Hz display cadence must not fan out one event per buffer,
    /// and the burst's LOUDEST final buffer must still land via the trailing
    /// flush — the app row's version of "the meter never freezes on a stale
    /// pre-quiet value".
    @Test func appLevelEmissionIsCoalescedToDisplayCadence() async {
        let registry = TapRegistry()
        let metering = registeringPerAppCapture(muteBehavior: .unmuted, bundleIDs: ["com.burst"], into: registry)
        // The coalescer's "now" and its trailing flush run on this clock, so the
        // burst below spans exactly the time it says it does.
        let levelClock = ManualDelayClock()
        let (backend, engine, discovery) = makeBackend(
            injectedMeteringCapture: metering,
            levelDelayClock: levelClock.queueHoppingClock, levelUptimeNanos: levelClock.uptimeNanos)
        defer { backend.stop() }
        backend.start(); await waitUntilStarted(engine)
        _ = discovery

        backend.updateAppRoutes([AppRoute(bundleID: "com.burst", displayName: "Burst")])
        backend.setMeteringActive(true)
        await pollUntil {
            if case .capturing = metering.state(for: "com.burst") { return true }; return false
        }
        guard let tap = registry.tap(for: "com.burst") else {
            Issue.record("the metering-only tap must register once metering is active")
            return
        }

        // A dedicated recorder: the shared `collect` helper filters meter events out.
        let (recorder, collector) = recordEvents(backend)

        // 40 buffers over 100 ms of the test clock, the last one distinctly
        // louder than the rest. After each, `stateQueue.sync` lets the level it
        // queued run, then lets a trailing flush that just came due run.
        let steps = 40
        let step = 0.0025
        for i in 0..<steps {
            let amplitude: Float = i == steps - 1 ? 0.9 : 0.3
            tap.push(float32Buffer(amplitude: amplitude, frames: 512, atSecond: i + 1))
            backend.stateQueue.sync {}
            levelClock.advance(by: step)
            backend.stateQueue.sync {}
        }

        // Room for the trailing flush (up to one 40 ms interval after the last
        // coalesced leading edge) to deliver the loudest buffer.
        levelClock.advance(by: 0.04)
        backend.stateQueue.sync {}
        await recorder.flush(backend)
        collector.cancel()
        let elapsed = UInt64(((Double(steps) * step + 0.04) * 1_000_000_000).rounded())

        let levels = recorder.events.compactMap { event -> Float? in
            if case .appLevel(let bundleID, let rms) = event, bundleID == "com.burst" { return rms }
            return nil
        }
        #expect(levels.count > 0, "the app row must still receive events")
        // One event per 40 ms slot of the burst, plus slack for its edges. The
        // point is coalescing to the cadence, not to a fixed count.
        let allowed = Int(elapsed / 40_000_000) + 3
        #expect(levels.count <= allowed,
                "`.appLevel` must be coalesced to ~25 Hz, not fanned out per tap buffer: got \(levels.count) events for \(steps) buffers over \(elapsed / 1_000_000) ms (allowed \(allowed))")
        let last = levels.last ?? 0
        let earlier = levels.dropLast().max() ?? 0
        #expect(last > earlier,
                "the burst's loudest FINAL buffer must land via the trailing flush: last \(last) vs earlier max \(earlier)")
    }

    /// T3 PRIVACY: a user-EXCLUDED app is NEVER metered — no metering-only tap is
    /// started and no `.appLevel` fires for it — even while it is a listed
    /// `.noRedirect` app and metering is active. A non-excluded sibling proves
    /// metering is otherwise working, and excluding an app that WAS being metered
    /// stops its tap immediately.
    @Test func excludedAppIsNeverMetered() async {
        let registry = TapRegistry()
        let metering = registeringPerAppCapture(muteBehavior: .unmuted, bundleIDs: ["com.ok"], into: registry)
        let (backend, engine, discovery) = makeBackend(injectedMeteringCapture: metering)
        defer { backend.stop() }
        backend.start(); await waitUntilStarted(engine)
        _ = discovery

        let (sink, task) = subscribeLevels(backend); defer { task.cancel() }

        backend.setMeteringActive(true)
        backend.updateAppRoutes(
            [AppRoute(bundleID: "com.ok", displayName: "OK"),
             AppRoute(bundleID: "com.secret", displayName: "Secret")],
            excludedBundleIDs: ["com.secret"])

        // The non-excluded app IS metered …
        await pollUntil {
            if case .capturing = metering.state(for: "com.ok") { return true }; return false
        }
        // … the excluded app is NEVER even started.
        if case .idle = metering.state(for: "com.secret") {} else {
            Issue.record("an excluded app must never have a metering-only tap started")
        }
        #expect(registry.tap(for: "com.secret") == nil, "no tap may be created for an excluded app")

        // Push into the non-excluded app; assert its .appLevel fires and the
        // excluded app's never does.
        registry.tap(for: "com.ok")?.push(float32Buffer(amplitude: 0.5, frames: 512, atSecond: 1))
        await pollUntil { sink.hasAppLevel("com.ok") }
        #expect(!(sink.hasAppLevel("com.secret")),
                       "PRIVACY: an excluded app must never emit .appLevel")

        // Excluding the app that WAS being metered stops its tap immediately.
        backend.updateAppRoutes(
            [AppRoute(bundleID: "com.ok", displayName: "OK"),
             AppRoute(bundleID: "com.secret", displayName: "Secret")],
            excludedBundleIDs: ["com.ok", "com.secret"])
        await pollUntil {
            if case .idle = metering.state(for: "com.ok") { return true }; return false
        }
    }

    /// T3: turning metering OFF stops every metering-only tap (teardown discipline
    /// — a closed popover has nobody to render the app meter for).
    @Test func meteringOnlyTapsStopWhenMeteringDeactivated() async {
        let registry = TapRegistry()
        let metering = registeringPerAppCapture(muteBehavior: .unmuted, bundleIDs: ["com.plain"], into: registry)
        let (backend, engine, discovery) = makeBackend(injectedMeteringCapture: metering)
        defer { backend.stop() }
        backend.start(); await waitUntilStarted(engine)
        _ = discovery

        backend.setMeteringActive(true)
        backend.updateAppRoutes([AppRoute(bundleID: "com.plain", displayName: "Plain")])
        await pollUntil {
            if case .capturing = metering.state(for: "com.plain") { return true }; return false
        }

        backend.setMeteringActive(false)
        await pollUntil {
            if case .idle = metering.state(for: "com.plain") { return true }; return false
        }
        if case .idle = metering.state(for: "com.plain") {} else {
            Issue.record("metering-only taps must stop when metering is deactivated")
        }
    }

    // MARK: - Metering: the LOCAL device (synced-local mixed-selection fix)
    //
    // Pre-existing gap fix (docs/plans/PLAN-SYNCED-LOCAL-DROPOUT-FIX.md
    // follow-up, live by-ear report): the local device's meter never received
    // ANY `.level`, even while genuinely playing the synced mix, because
    // `emitCombinedLevel` gated the whole-system contribution on
    // `Device.isSelected` — a flag the local device structurally never sets
    // (see "MARK: Current (local) output device (BUG B)"). `isMeterable` now
    // substitutes `syncedLocalSinkApplied` for the local device only.

    /// The core fix: with Mac + 1 AirPlay device selected (synced-local sink
    /// enabled) and metering active, the SAME whole-system-tap RMS that feeds
    /// the AirPlay device's meter must ALSO reach the local device's meter —
    /// through the identical `.level` event mechanism, not a separate path.
    @Test func localDeviceReceivesLevelWhenSyncedLocalSinkEnabled() async {
        let settle = ManualDelayClock()
        let (backend, engine, discovery, capture, sink, _) = makeSyncedLocalBackend(
            macSelectedByDefault: true, delayClock: settle.queueHoppingClock)
        defer { backend.stop() }

        let device = ap2Device(id: "AA:BB:CC:DD:EE:90", name: "Synced Local Partner")
        await startAndDiscover(backend, engine, discovery, device)

        // Precondition: the local device exists but must NOT be metered yet —
        // the sink hasn't enabled (no AirPlay device selected yet).
        #expect(backend.devices.contains { $0.isLocalDevice })

        backend.setOutputSet([device.id])   // Mac + 1 AirPlay -> synced-local sink enables
        settle.fireAll()                    // the settle window elapses
        await pollUntil { sink.calls.contains("start") }
        await pollUntil { backend.devices.first { $0.id == device.id }?.isSelected == true }

        backend.setMeteringActive(true)
        await pollUntil { capture.meteringActive }
        let (levels, task) = subscribeLevels(backend); defer { task.cancel() }

        // Keep delivering, as the real tap does every few milliseconds:
        // `noteSystemRMS` drops a sample that meets the periodic drain holding
        // its lock, and a single sample lost that race under load.
        await pollUntil {
            capture.fireLevelIfActive(0.6)
            return (levels.lastDeviceLevel(NativeBackend.localDeviceID) ?? 0) > 0
        }
        #expect(abs((levels.lastDeviceLevel(NativeBackend.localDeviceID) ?? 0) - 0.6) <= 0.001,
                       "the local device must receive the SAME whole-system-tap RMS driving the AirPlay device's meter")
        #expect(abs((levels.lastDeviceLevel(device.id) ?? 0) - 0.6) <= 0.001,
                       "sanity: the AirPlay device sharing the mix reports the identical source level")
    }

    /// A device that is ONLY the local Mac (no AirPlay device selected at all,
    /// so the synced-local sink never enables) must NOT be metered from the
    /// SENDING whole-system tap — with no `localMeterCapture` injected, only
    /// the listen-only tap may meter the Mac alone. Guards against a fix that
    /// accidentally makes the local device meterable unconditionally.
    @Test func localDeviceAloneNeverReceivesSystemLevel() async {
        let settle = ManualDelayClock()
        let levelClock = ManualDelayClock()
        let (backend, engine, discovery, capture, sink, _) = makeSyncedLocalBackend(
            macSelectedByDefault: true, delayClock: settle.queueHoppingClock,
            levelDelayClock: levelClock.queueHoppingClock)
        defer { backend.stop() }
        backend.start(); await waitUntilStarted(engine)
        _ = discovery
        await pollUntil { backend.devices.contains { $0.isLocalDevice } }

        backend.setOutputSet([])   // Mac-only: synced-local sink must stay OFF
        settle.fireAll()           // any settle window elapses
        drainQueues(backend)       // a settle runs on `stateQueue`, then starts the sink on `captureControlQueue`
        #expect(sink.calls.isEmpty, "Mac alone must never enable the synced-local sink")

        backend.setMeteringActive(true)
        await pollUntil { capture.meteringActive }   // or the sample below never reaches the backend
        let (recorder, task) = recordEvents(backend)
        defer { task.cancel() }

        capture.fireLevelIfActive(0.6)   // the real tap wouldn't even be running here
        // Run the meter's drain by hand once the gate flip has armed it, then
        // flush: a level the drain emitted for the Mac is recorded.
        backend.stateQueue.sync {}
        levelClock.fireAll()
        await recorder.flush(backend)
        #expect(!recorder.events.contains {
            if case .level(let id, _) = $0 { return id == NativeBackend.localDeviceID }
            return false
        }, "the local device must not be metered while the synced-local sink is disabled")
    }

    /// Symmetric to the fix above: disabling the synced-local sink (the Mac
    /// leaving the mix while the AirPlay side is unchanged) must push a final
    /// zero `.level` for the local device — mirroring
    /// `testUnbindingStreamZeroesDeviceLevel`'s "a torn-down stream can't leave
    /// a stuck bar" discipline — so the row's meter can't freeze at its last
    /// nonzero reading once the Mac stops actually receiving the synced mix.
    @Test func localDeviceLevelClearsWhenSyncedLocalSinkDisables() async {
        let settle = ManualDelayClock()
        let (backend, engine, discovery, capture, sink, macSelected) = makeSyncedLocalBackend(
            macSelectedByDefault: true, delayClock: settle.queueHoppingClock)
        defer { backend.stop() }

        let device = ap2Device(id: "AA:BB:CC:DD:EE:91", name: "Synced Local Partner 2")
        await startAndDiscover(backend, engine, discovery, device)

        backend.setOutputSet([device.id])
        settle.fireAll()   // the settle window elapses
        await pollUntil { sink.calls.contains("start") }
        backend.setMeteringActive(true)
        await pollUntil { capture.meteringActive }

        let (levels, task) = subscribeLevels(backend); defer { task.cancel() }

        capture.fireLevelIfActive(0.6)
        await pollUntil { (levels.lastDeviceLevel(NativeBackend.localDeviceID) ?? 0) > 0 }

        // The user deselects the Mac; the AirPlay side of the selection is unchanged.
        macSelected.set(false)
        backend.setOutputSet([device.id])
        settle.fireAll()   // the settle window elapses
        await pollUntil { sink.calls.contains("stop") }

        await pollUntil { levels.lastDeviceLevel(NativeBackend.localDeviceID) == 0 }
        #expect(levels.lastDeviceLevel(NativeBackend.localDeviceID) == 0,
                       "disabling the synced-local sink must emit a final .level of 0, not leave a stuck bar")
    }

    // MARK: Rapid Mac-toggle dropout regression (T3 / H-1 / H-6)
    //
    // The coalescing half of the fix is covered in
    // `NativeBackendSyncedLocalSelectionTests`. The cases below need the reset
    // (`resetAirPlaySessionForWholeSystem`) to be observable, and that method only
    // acts on devices in `added`, which this file's `SpyEngine`/`FakeDiscovery`/
    // `connectAP2` can reach. A whole-system reset flushes each streaming device
    // exactly once (`wholeSystemDeviceRateRebuildFlushesInsteadOfTearingDown`),
    // so the reset signal here is one `SpyEngine.flushOutput` call for the device.

    /// THE SHARPEST correctness constraint in the fix: a NORMAL SINGLE Mac toggle
    /// (Mac joins Selected Devices alongside an already-connected AirPlay device)
    /// must both apply the synced-local-sink transition and take ZERO resets. A
    /// prior fix already removed a redundant RTP re-establish on every ordinary
    /// connect (`dev/notes/synced-local-mixed-selection-dropout-fix.md` §7); this
    /// guards against reintroducing it. The reset has two arming paths (coalesced
    /// decisions, and real transitions inside the horizon) and a single toggle
    /// must satisfy neither.
    @Test func singleSyncedLocalToggleAppliesTransitionWithZeroResets() async {
        let settle = ManualDelayClock()
        let (backend, engine, discovery, _, sink, macSelected) =
            makeSyncedLocalBackend(macSelectedByDefault: false, delayClock: settle.queueHoppingClock)
        defer { backend.stop() }

        let device = ap2Device(id: "AA:BB:CC:DD:EE:92", name: "Single Toggle Speaker")
        await connectAP2(backend, engine, discovery, device)   // gets the device into `added`

        // ONE toggle decision: the Mac joins alongside the already-connected device.
        macSelected.set(true)
        backend.setOutputSet([device.id])
        settle.fireAll()   // the settle window elapses
        await pollUntil { sink.calls == ["start", "startObserving"] }

        // A reset runs in the settle's own `captureControlQueue` block, right
        // after the sink starts, and holds the device's converge slot until its
        // flush lands.
        await awaitConvergesSettled(backend)
        #expect(engine.flushedIDs.filter { $0 == device.outputID }.count == 0,
                "a normal single toggle must NEVER re-establish the AirPlay session: that is a latency regression a prior fix already removed once")
        #expect(engine.removedIDs.filter { $0 == device.outputID }.isEmpty,
                "a normal single toggle must not tear the session down either")
    }

    /// A churny settle (two or more coalesced toggle decisions absorbed into one
    /// trailing-edge window) that lands on a genuinely NEW applied state must
    /// fire the transition PLUS exactly ONE reset, proven against a real device
    /// in `added`. This is the cadence-dependent arming path (clicks faster than
    /// the window); its cadence-independent twin is
    /// `slowCadenceToggleStormArmsExactlyOneReset` below. The settle runs on a
    /// manual clock, so the three flips land in ONE window by construction.
    @Test func churnyToggleBurstLandingOnNewStateFiresTransitionPlusExactlyOneReset() async {
        let settle = ManualDelayClock()
        let (backend, engine, discovery, _, sink, macSelected) =
            makeSyncedLocalBackend(macSelectedByDefault: false, delayClock: settle.queueHoppingClock)
        defer { backend.stop() }

        let device = ap2Device(id: "AA:BB:CC:DD:EE:93", name: "Churn Speaker")
        await connectAP2(backend, engine, discovery, device)

        // A rapid 3-decision burst inside one settle window, landing on a state
        // (enabled) DIFFERENT from the currently-applied one (disabled):
        //   off -> on -> off -> on   (3 coalesced decisions, net change)
        macSelected.set(true);  backend.setOutputSet([device.id])
        macSelected.set(false); backend.setOutputSet([device.id])
        macSelected.set(true);  backend.setOutputSet([device.id])
        settle.fireAll()   // the one settle window the burst landed in elapses

        await pollUntil { sink.calls == ["start", "startObserving"] }
        await pollUntil { engine.flushedIDs.filter { $0 == device.outputID }.count >= 1 }
        // A repeated reset would hold the device's converge slot until its flush.
        await awaitConvergesSettled(backend)
        #expect(engine.flushedIDs.filter { $0 == device.outputID }.count == 1,
                "genuine churn landing on a new state must re-establish the session EXACTLY ONCE, never zero and never more than once")
    }

    /// The cadence-independent half of the churn guard, and the regression test
    /// for the hole the review found (H-1): a click cadence SLOWER than the settle
    /// window but faster than deliberate use. Every click lands in its own window,
    /// so the coalesce counter reads exactly 1 every time and a `coalesced >= 2`
    /// guard alone is unreachable. Two Mac toggles, each with its own settle,
    /// one second apart on the test clock: neither coalesces, both land inside
    /// the 2 s horizon, so the SECOND real transition must arm exactly one re-sync.
    @Test func slowCadenceToggleStormArmsExactlyOneReset() async {
        // The settles and the transition stamps both run on the test's own clock,
        // so a stalled runner can neither merge the two clicks into one settle nor
        // widen the gap between them past the horizon (run 37459907744 put more
        // than 2 s of wall time there). The 2 s value has its own test,
        // `syncedLocalTransitionHorizonProductionDefaultIsUnchanged`.
        let clock = ManualDelayClock()
        let (backend, engine, discovery, _, sink, macSelected) = makeSyncedLocalBackend(
            macSelectedByDefault: false, delayClock: clock.queueHoppingClock, uptimeClock: clock.uptime)
        defer { backend.stop() }

        let device = ap2Device(id: "AA:BB:CC:DD:EE:94", name: "Slow Cadence Speaker")
        await connectAP2(backend, engine, discovery, device)

        // Click 1: the Mac joins. One transition, nothing else in the horizon, so
        // the single-toggle invariant still holds: NO reset yet.
        macSelected.set(true); backend.setOutputSet([device.id])
        clock.advance(by: 1)   // its settle window elapses
        await pollUntil { sink.calls == ["start", "startObserving"] }
        await awaitConvergesSettled(backend)
        #expect(engine.flushedIDs.filter { $0 == device.outputID }.count == 0,
                "the FIRST toggle of a storm is indistinguishable from a normal single toggle and must still take zero resets")

        // One second later: past the first settle, so this gets its OWN settle
        // with coalesced == 1, the exact cadence that used to disarm the fix.
        macSelected.set(false); backend.setOutputSet([device.id])
        clock.advance(by: 1)   // its settle window elapses

        await pollUntil { engine.flushedIDs.filter { $0 == device.outputID }.count >= 1 }
        await awaitConvergesSettled(backend)
        #expect(engine.flushedIDs.filter { $0 == device.outputID }.count == 1,
                "two real transitions inside the horizon must re-establish the session EXACTLY ONCE: zero means the cadence-independent arming is gone")
    }

    /// The other side of the horizon: two DELIBERATE, unhurried toggles (select
    /// the Mac, listen, change your mind) are ordinary use and must pay NOTHING.
    /// The horizon is the only thing separating them from the storm above, so
    /// it gets its own case: the same two transitions, spaced further apart than
    /// the production 2 s horizon — 5 s of test-clock time, a 2.5x ratio.
    @Test func twoUnhurriedTogglesOutsideTheHorizonArmNoReset() async {
        let clock = ManualDelayClock()
        let (backend, engine, discovery, _, sink, macSelected) = makeSyncedLocalBackend(
            macSelectedByDefault: false, delayClock: clock.queueHoppingClock, uptimeClock: clock.uptime)
        defer { backend.stop() }

        let device = ap2Device(id: "AA:BB:CC:DD:EE:95", name: "Unhurried Speaker")
        await connectAP2(backend, engine, discovery, device)

        macSelected.set(true); backend.setOutputSet([device.id])
        clock.advance(by: 1)   // its settle window elapses: transition 1 at t = 1
        await pollUntil { sink.calls == ["start", "startObserving"] }

        clock.advance(by: 4)
        macSelected.set(false); backend.setOutputSet([device.id])
        clock.advance(by: 1)   // its settle window elapses: transition 2 at t = 6
        await pollUntil { sink.calls.count >= 4 }
        #expect(sink.calls == ["start", "startObserving", "stop", "stopObserving"],
                "precondition: both toggles must really have applied, otherwise the zero-reset assertion below is vacuous")

        // A wrongly-armed reset holds the device's converge slot until its flush.
        await awaitConvergesSettled(backend)
        #expect(engine.flushedIDs.filter { $0 == device.outputID }.count == 0,
                "two transitions further apart than the horizon are deliberate use, not churn: arming a re-sync there is the latency bug all over again")
    }

    /// The seam that lets tests shrink the synced-local settle window must NEVER
    /// silently change what PRODUCTION waits. The pin goes through a path that
    /// omits the argument, so it reads the designated init's real default, never
    /// a helper literal (H-2).
    @Test func syncedLocalSettleWindowProductionDefaultIsUnchanged() {
        let backend = NativeBackend(
            engineControl: SpyEngine(), discoverySource: FakeDiscovery(), dacpEndpoint: FakeDACPEndpoint(),
            systemVolume: FakeSystemVolume(), aggregateControl: NoOpAggregateControl())
        defer { backend.stop() }
        #expect(abs(backend.test_syncedLocalSettleWindow - 0.5) < 0.0001)
    }

    /// The horizon's twin of the pin above: the cadence-independent arming is
    /// only as good as the horizon production actually runs with, and the same
    /// omit-the-argument discipline keeps this non-vacuous.
    @Test func syncedLocalTransitionHorizonProductionDefaultIsUnchanged() {
        let backend = NativeBackend(
            engineControl: SpyEngine(), discoverySource: FakeDiscovery(), dacpEndpoint: FakeDACPEndpoint(),
            systemVolume: FakeSystemVolume(), aggregateControl: NoOpAggregateControl())
        defer { backend.stop() }
        #expect(abs(backend.test_syncedLocalTransitionHorizon - 2.0) < 0.0001)
    }

    /// H-6: the local row's meter must track the APPLIED synced-local state, not
    /// the DESIRED one. Keying off the desired flag made the meter LEAD physical
    /// audio by a whole settle window in both directions: the bar cleared while
    /// the Mac was still audibly playing, and moved while it was still silent.
    ///
    /// Driven in the gap the debounce opens: the settle runs on a manual clock,
    /// the Mac is deselected, and a level sample is fired BEFORE the settle
    /// runs. The sink is provably still started at that instant, so the sample
    /// must still reach the local row; only once the transition actually lands
    /// does the bar clear.
    @Test func localDeviceMeterFollowsAppliedNotDesiredSyncedLocalState() async {
        let settle = ManualDelayClock()
        let (backend, engine, discovery, capture, sink, macSelected) =
            makeSyncedLocalBackend(macSelectedByDefault: true, delayClock: settle.queueHoppingClock)
        defer { backend.stop() }

        let device = ap2Device(id: "AA:BB:CC:DD:EE:96", name: "Applied-State Partner")
        await startAndDiscover(backend, engine, discovery, device)

        backend.setOutputSet([device.id])
        settle.fireAll()   // the settle window elapses
        await pollUntil { sink.calls.contains("start") }
        backend.setMeteringActive(true)
        await pollUntil { capture.meteringActive }

        let (levels, task) = subscribeLevels(backend); defer { task.cancel() }

        capture.fireLevelIfActive(0.6)
        await pollUntil { (levels.lastDeviceLevel(NativeBackend.localDeviceID) ?? 0) > 0 }

        // The user deselects the Mac. The sink keeps running for the whole settle
        // window: the Mac is STILL audibly playing the synced mix right here.
        macSelected.set(false)
        backend.setOutputSet([device.id])
        #expect(!sink.calls.contains("stop"),
                "precondition: the transition must NOT have run yet, or this case proves nothing")

        capture.fireLevelIfActive(0.4)
        await pollUntil { levels.lastDeviceLevel(NativeBackend.localDeviceID) == 0.4 }
        #expect(abs((levels.lastDeviceLevel(NativeBackend.localDeviceID) ?? 0) - 0.4) < 0.001,
                "the meter must keep moving while the Mac is still physically playing: clearing on the DESIRED flag is a meter that leads the audio")

        // And once the transition really lands, the bar clears: the eager clear
        // moved with the flag it keys off, rather than being lost.
        settle.fireAll()   // the settle window elapses
        await pollUntil { sink.calls.contains("stop") }
        await pollUntil { levels.lastDeviceLevel(NativeBackend.localDeviceID) == 0 }
        #expect(levels.lastDeviceLevel(NativeBackend.localDeviceID) == 0,
                "the applied transition must still push the final zero: moving the emit must not drop it")
    }

    // MARK: Remote-control stream (speaker transport keys + the speaker's own volume)

    /// The speaker changing its OWN volume moves that one device's slider: a
    /// `RemoteEvent.volume(level: 0.5)` becomes a `deviceUpdated` with volume 50
    /// for that id (0.0…1.0 → 0…100).
    @Test func speakerVolumeMovesThatDeviceSlider() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        // Discover the device first so the id↔OutputID mapping exists.
        let device = ap2Device()
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        // 0.8 → 80, deliberately different from a discovered device's default 50
        // (mapDiscovered) so the change actually emits rather than being de-duped.
        let events = await collect(from: backend) { events in
            events.contains { if case .deviceUpdated(let d) = $0 { return d.id == device.id && d.volume == 80 } else { return false } }
        } after: { engine.pushRemoteEvent(.volume(device.outputID, level: 0.8)) }

        let updated = events.compactMap { event -> Device? in
            if case .deviceUpdated(let d) = event, d.id == device.id { return d } else { return nil }
        }
        #expect(updated.last?.volume == 80, "the speaker's knob should move its slider to 80")
    }

    /// A volume report for an OutputID the backend never mapped is dropped — it
    /// must not fabricate a device or crash. We prove it by confirming a LATER
    /// event for a real device still flows (the stream wasn't wedged) and no
    /// deviceUpdated arrived for the bogus id.
    @Test func speakerVolumeForUnknownOutputIsIgnored() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device()
        let bogus = OutputID(rawValue: 0xDEADBEEF)
        let events = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: {
            engine.pushRemoteEvent(.volume(bogus, level: 0.9)) // dropped
            discovery.fire(.appeared(device))                  // still flows
        }

        #expect(!(
            events.contains { if case .deviceUpdated = $0 { return true } else { return false } }),
            "an unknown-output volume must not produce any deviceUpdated"
        )
    }

    /// Each transport key pressed on the speaker surfaces the matching
    /// device-agnostic `remoteTransport` backend event (play/pause/next/previous).
    @Test func speakerTransportKeysEmitRemoteTransport() async {
        let (backend, engine, _) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        @Sendable func sawTransport(_ events: [BackendEvent], _ command: RemoteTransportCommand) -> Bool {
            events.contains { if case .remoteTransport(let c) = $0 { return c == command } else { return false } }
        }

        let events = await collect(from: backend) { events in
            sawTransport(events, .playPause) && sawTransport(events, .next) && sawTransport(events, .previous)
        } after: {
            engine.pushRemoteEvent(.transport(.playPause))
            engine.pushRemoteEvent(.transport(.next))
            engine.pushRemoteEvent(.transport(.previous))
        }

        #expect(sawTransport(events, .playPause))
        #expect(sawTransport(events, .next))
        #expect(sawTransport(events, .previous))
    }

    // MARK: DACP volume routing (a volume change made ON THE SPEAKER)

    /// A DACP volume report whose Active-Remote token matches a device's id (low
    /// 32 bits) moves that device's slider.
    @Test func dacpVolumeMovesMatchingDeviceSlider() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device()
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        // Active-Remote is the low 32 bits of the device id (airplay.c). 0.8 → 80,
        // deliberately != the discovered default of 50 so the change actually emits.
        let token = UInt32(truncatingIfNeeded: device.outputID.rawValue)
        await awaitFed(backend, device)
        let events = await collect(from: backend) { events in
            events.contains { if case .deviceUpdated(let d) = $0 { return d.id == device.id && d.volume == 80 } else { return false } }
        } after: { backend.applyDacpVolume(remoteHost: device.descriptor.address, activeRemote: token, level: 0.8) }

        let updated = events.compactMap { event -> Device? in
            if case .deviceUpdated(let d) = event, d.id == device.id { return d } else { return nil }
        }
        #expect(updated.last?.volume == 80, "a DACP volume for this speaker's token moves its slider")
    }

    /// A DACP volume for a token that matches no known device is dropped (no
    /// deviceUpdated), while a real device still flows — the stream isn't wedged.
    @Test func dacpVolumeForUnknownTokenIsIgnored() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device()
        let events = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: {
            backend.applyDacpVolume(remoteHost: device.descriptor.address, activeRemote: 0xDEADBEEF, level: 0.9) // no such token
            discovery.fire(.appeared(device))
        }
        #expect(!(
            events.contains { if case .deviceUpdated = $0 { return true } else { return false } }),
            "an unknown DACP token must not move any slider"
        )
    }

    /// Closing the loop: a speaker-requested volume must be written BACK out to
    /// the engine (→ SET_PARAMETER to the receiver), not just move our slider.
    /// The sender owns AirPlay volume — without the write-back the speaker's own
    /// baseline never advances, which is exactly the first-live-test bug (a full
    /// swipe moved a few points and every new swipe re-based on the stale level).
    @Test func dacpVolumeIsPushedBackToTheEngine() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device()
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        let token = UInt32(truncatingIfNeeded: device.outputID.rawValue)
        await awaitFed(backend, device)
        backend.applyDacpVolume(remoteHost: device.descriptor.address, activeRemote: token, level: 0.8)

        let pushed = await waitForVolumePush(engine, device.outputID, 0.8)
        #expect(pushed, "a speaker-requested volume must be pushed back to the engine so the speaker actually changes level")
    }

    /// A receiver reflecting our own write back (a value equal to what the slider
    /// already holds) must NOT trigger another push — that would ping-pong
    /// forever. The same-value guard in `setSpeakerVolume` breaks the cycle.
    @Test func dacpVolumeEchoOfCurrentValueDoesNotRePush() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device()
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        let token = UInt32(truncatingIfNeeded: device.outputID.rawValue)
        await awaitFed(backend, device)
        backend.applyDacpVolume(remoteHost: device.descriptor.address, activeRemote: token, level: 0.8)
        #expect(await waitForVolumePush(engine, device.outputID, 0.8),
                "precondition: the first push reached the engine")
        // The first push must have finished, so a wrong second one shows up as
        // a fresh `volumeInFlight` mark.
        await pollUntil { backend.stateQueue.sync { !backend.volumeInFlight.contains(device.outputID) } }
        let countAfterFirst = engine.volumeCalls.count

        // The "echo": same level again. The read of the in-flight mark runs
        // after the apply's `stateQueue` block, and a wrong push either still
        // holds the mark or has already recorded its engine call.
        backend.applyDacpVolume(remoteHost: device.descriptor.address, activeRemote: token, level: 0.8)
        let rePushInFlight = backend.stateQueue.sync { backend.volumeInFlight.contains(device.outputID) }
        #expect(!rePushInFlight, "an echo of the current value must not push again (feedback loop)")
        #expect(engine.volumeCalls.count == countAfterFirst,
                       "an echo of the current value must not push again (feedback loop)")
    }

    /// Relative `volumeup`/`volumedown` verbs step from the level the app
    /// CURRENTLY holds, so consecutive presses accumulate instead of re-basing:
    /// 50 → 52 → 54 → 52 with the ±2-point step.
    @Test func dacpVolumeStepsAccumulate() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device()
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        let token = UInt32(truncatingIfNeeded: device.outputID.rawValue)
        await awaitFed(backend, device)
        let host = device.descriptor.address
        let step = NativeBackend.speakerVolumeStep
        let deviceID = device.id
        let volumesOf: @Sendable ([BackendEvent]) -> [Int] = { events in
            events.compactMap { event -> Int? in
                if case .deviceUpdated(let d) = event, d.id == deviceID { return d.volume } else { return nil }
            }
        }
        let events = await collect(from: backend) { events in
            volumesOf(events).count >= 3
        } after: {
            backend.applyDacpVolumeStep(remoteHost: host, activeRemote: token, direction: 1)
            backend.applyDacpVolumeStep(remoteHost: host, activeRemote: token, direction: 1)
            backend.applyDacpVolumeStep(remoteHost: host, activeRemote: token, direction: -1)
        }

        let volumes = volumesOf(events)
        #expect(volumes == [50 + step, 50 + 2 * step, 50 + step],
                       "steps must accumulate from the current level, up then back down")
    }

    /// A DACP report only counts when it comes from the speaker's own address:
    /// the listener is open to the whole LAN and the token is 32 bits of a MAC.
    /// Turns red if `applyDacpVolume` / `applyDacpVolumeStep` stop comparing the
    /// sender's address with the fed descriptor's `address`.
    @Test func dacpReportFromAnotherHostMovesNothing() async {
        let (backend, engine, discovery) = makeBackend()
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let device = ap2Device()
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }
        await awaitFed(backend, device)

        let token = UInt32(truncatingIfNeeded: device.outputID.rawValue)
        let volumeOf: () -> Int? = { backend.devices.first { $0.id == device.id }?.volume }
        let before = volumeOf()
        let callsBefore = engine.volumeCalls.count

        backend.applyDacpVolume(remoteHost: "192.168.1.99", activeRemote: token, level: 0.8)
        backend.applyDacpVolume(remoteHost: nil, activeRemote: token, level: 0.8)
        backend.applyDacpVolumeStep(remoteHost: "192.168.1.99", activeRemote: token, direction: 1)
        backend.stateQueue.sync {}   // the three calls above have run
        #expect(volumeOf() == before, "a report from a host that is not the speaker must not move its slider")
        #expect(engine.volumeCalls.count == callsBefore, "and must not push anything to the engine")

        backend.applyDacpVolume(remoteHost: device.descriptor.address, activeRemote: token, level: 0.8)
        await pollUntil { volumeOf() == 80 }
        #expect(volumeOf() == 80, "the same report from the speaker's own address moves it")
    }

    /// Both routing chokepoints must fire `onRoutingAction` — this is what makes
    /// the permission re-check reach EVERY user action that moves audio, including
    /// a group activated through `GroupController.applyRouting`'s group branch
    /// (which reaches `setOutputSet`, not any per-device UI path).
    @Test func routingActionHookFiresFromBothChokepoints() async {
        let (backend, engine, discovery) = makeBackend()
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:72", name: "Hook Speaker")
        await startAndDiscover(backend, engine, discovery, device)

        let counter = HookCounter()
        backend.onRoutingAction = { counter.bump() }

        backend.setOutputSet([device.id])
        #expect(counter.count == 1, "setOutputSet is a routing action")

        backend.updateAppRoutes([
            AppRoute(bundleID: "com.foo", displayName: "Foo", destination: .noRedirect, volume: 100),
        ])
        #expect(counter.count == 2, "updateAppRoutes is a routing action")
    }

    // MARK: Silence watchdog (R11), system-AirPlay note (W3-T3), keep-intent (R12), exclusion refresh (R14)

    /// R12: a still-desired `.failed` device self-heals with NO user action when
    /// discovery reports a genuine COME-BACK edge. Under the 2026-08-06 storm
    /// fix the edge is required: a same-descriptor re-resolve (a
    /// dead-but-still-announcing receiver) deliberately stays parked (see
    /// `sameDescriptorReResolveDoesNotRetryParkedDevice`); here the receiver
    /// genuinely dropped OFFLINE and came back, which nils then re-arms the
    /// descriptor memo — that edge clears the park and re-converges.
    @Test func failedDeviceReconvergesOnRediscoveryWithoutUserAction() async {
        let (backend, engine, discovery) = makeBackend()
        let device = ap2Device(id: "AA:BB:CC:DD:EE:33", name: "SelfHealer")
        engine.addFailures = [device.outputID.rawValue]
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        backend.setOutputSet([device.id])
        await pollUntil {
            if case .failed = backend.devices.first(where: { $0.id == device.id })?.connectionState { return true }
            return false
        }
        #expect(backend.test_expectedSelected == [device.id],
                "R12: intent (expectedSelected) is untouched by the failure")

        // The receiver goes OFFLINE (sticky-AP2 downgrade: advert gone) and then
        // comes back, and the engine stops NACKing — simulate ONLY discovery, no
        // `setOutputSet` re-call (the popover under R12 never makes one on
        // `.failed`).
        engine.addFailures = []
        let offline = DiscoveredDevice(id: device.id, descriptor: device.descriptor,
                                       outputID: device.outputID,
                                       isAirPlay2Supported: true, isAvailable: false)
        discovery.fire(.updated(offline))
        discovery.fire(.updated(device))

        await pollUntil {
            backend.devices.first { $0.id == device.id }?.connectionState == .connected
        }
        let d = backend.devices.first { $0.id == device.id }
        #expect(d?.connectionState == .connected,
                "an offline→online rediscovery edge alone re-converged the still-desired device")
        #expect(d?.isSelected == true)
    }

    /// R12/W2-T3, the explicit "Try again" path (as opposed to the rediscovery
    /// path above): `GroupController.retryConnection(for:)` calls
    /// `retryOutput(id)` — the id was never removed from the set, and a
    /// same-membership `setOutputSet` re-issue is deliberately NOT a retry any
    /// more (storm fix, 2026-08-06; see
    /// `membershipNeutralSetOutputSetDoesNotRetryParkedDevice`), so the
    /// dedicated entry point is what must reconnect the `.failed` device.
    @Test func retryOutputReconnectsFailedDeviceWithUnchangedMembership() async {
        let (backend, engine, discovery) = makeBackend()
        let device = ap2Device(id: "AA:BB:CC:DD:EE:34", name: "TryAgainer")
        engine.addFailures = [device.outputID.rawValue]
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        backend.setOutputSet([device.id])
        await pollUntil {
            if case .failed = backend.devices.first(where: { $0.id == device.id })?.connectionState { return true }
            return false
        }

        // The receiver recovers, but nothing re-discovers it — only an explicit
        // "Try again" (the id is still in the desired set, membership unchanged).
        engine.addFailures = []
        backend.retryOutput(device.id)

        await pollUntil {
            backend.devices.first { $0.id == device.id }?.connectionState == .connected
        }
        let d = backend.devices.first { $0.id == device.id }
        #expect(d?.connectionState == .connected,
                "retryOutput must reconnect a .failed device without a membership edge")
        #expect(d?.isSelected == true)
    }

    /// toggle-off → off: deselecting a connected device must clear the dot back to
    /// `.off` (NativeBackend has no sticky-failed-survives-deselect behavior — its
    /// failure park is unconditionally cleared on any toggle, so the connection dot
    /// mirrors that and does not stay amber after the user turns the device off).

    // MARK: Generalized silence watchdog (Wave 2 W2-T2, closes R11)
    //
    // These drive the fallback deterministically through an injected manual
    // scheduler (`ManualWatchdogScheduler`) — the "T seconds elapsed" step is a
    // single `fireAll()` call, never a real `sleep` on the countdown. The scenarios
    // are the four the plan calls out: (a) all desired devices unavailable →
    // un-gate + banner + intent kept; (b) reconnect → re-gate + banner clears + no
    // intent change; (c) only SOME unavailable → never fires; (d) reconnect before
    // T → the armed countdown cancels and never fires.

    /// (a) A streaming device goes offline (dead-group / R11 case): after the
    /// countdown elapses, capture UN-GATES (the Mac becomes audible), the fallback
    /// banner is announced, and the selection intent is untouched.
    @Test func silenceWatchdogUnGatesWhenAllDesiredGoOffline() async {
        let scheduler = ManualWatchdogScheduler()
        let (backend, engine, discovery) = makeBackend(watchdogScheduler: scheduler)
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:70", name: "R11 Speaker")
        await connectAP2(backend, engine, discovery, device)
        await pollUntil { capture.isCapturing }
        backend.setWakeAudioRestoreDelay(600)   // any positive value; the manual scheduler ignores the magnitude

        // The speaker fails/powers off — an out-of-band engine `.failed`. Intent
        // (desiredOn / expectedSelected) is preserved by design, so the gate still
        // WANTS to stream but nothing is connected → the countdown arms.
        engine.pushState(device.outputID, .failed)
        await pollUntil { scheduler.hasPending }
        #expect(capture.isCapturing,
                "before the countdown fires, capture stays gated (the silent-Mac bug window)")

        // T seconds elapse (subscribe first so the banner event is observed).
        let events = await collect(from: backend) {
            $0.contains { if case .localFallbackActive(true) = $0 { return true } else { return false } }
        } after: { scheduler.fireAll() }
        #expect(events.contains { if case .localFallbackActive(true) = $0 { return true } else { return false } },
                "the fallback must announce the banner")

        await pollUntil { !capture.isCapturing }
        #expect(!capture.isCapturing, "watchdog must un-gate capture so the Mac becomes audible (R11)")
        #expect(backend.test_silenceFallbackActive)
        #expect(backend.test_expectedSelected.contains(device.id),
                "the fallback must NOT clear the user's selection intent")
    }

    /// (b) After the fallback is active, a desired device reconnecting RE-GATES
    /// capture (audio moves back to the device, the Mac re-mutes), clears the
    /// banner, and never touches the intent.
    @Test func silenceWatchdogReEngagesOnReconnect() async {
        let scheduler = ManualWatchdogScheduler()
        let (backend, engine, discovery) = makeBackend(watchdogScheduler: scheduler)
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:71", name: "Resume Speaker")
        await connectAP2(backend, engine, discovery, device)
        await pollUntil { capture.isCapturing }
        backend.setWakeAudioRestoreDelay(600)

        // Strand, then fire → fallback active (capture off, Mac audible).
        engine.pushState(device.outputID, .failed)
        await pollUntil { scheduler.hasPending }
        scheduler.fireAll()
        await pollUntil { backend.test_silenceFallbackActive && !capture.isCapturing }
        #expect(backend.test_expectedSelected.contains(device.id))

        // The speaker comes back — an out-of-band `.connected`. The gate re-engages,
        // and the clear event is announced (subscribe first so it's observed).
        let events = await collect(from: backend) {
            $0.contains { if case .localFallbackActive(false) = $0 { return true } else { return false } }
        } after: { engine.pushState(device.outputID, .connected) }
        #expect(events.contains { if case .localFallbackActive(false) = $0 { return true } else { return false } },
                "a reconnect must announce the banner clearing")

        await pollUntil { capture.isCapturing }
        #expect(!backend.test_silenceFallbackActive, "a reconnect must clear the fallback")
        #expect(capture.isCapturing, "a reconnect must re-gate capture (Mac re-muted, streaming to the device)")
        #expect(backend.test_expectedSelected.contains(device.id),
                "intent must be unchanged throughout the fall-back / resume cycle")
    }

    /// (c) With only SOME desired devices unavailable (one still connected), the
    /// watchdog must NOT fire — it keys on "ZERO connected", not "any unavailable".
    @Test func silenceWatchdogDoesNotFireWhenSomeStillConnected() async {
        let scheduler = ManualWatchdogScheduler()
        let (backend, engine, discovery) = makeBackend(watchdogScheduler: scheduler)
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)
        backend.setWakeAudioRestoreDelay(600)

        let good = ap2Device(id: "AA:BB:CC:DD:EE:72", name: "Good Speaker")
        let bad = ap2Device(id: "AA:BB:CC:DD:EE:73", name: "Bad Speaker")
        for d in [good, bad] {
            _ = await collect(from: backend) { events in
                events.contains { if case .deviceAdded(let x) = $0 { return x.id == d.id } else { return false } }
            } after: { discovery.fire(.appeared(d)) }
        }
        engine.addFailures = [bad.outputID.rawValue]   // `bad` never reaches .connected

        backend.setOutputSet([good.id, bad.id])
        await pollUntil { backend.devices.first { $0.id == good.id }?.connectionState == .connected }
        await pollUntil {
            if case .failed = backend.devices.first(where: { $0.id == bad.id })?.connectionState { return true }
            return false
        }

        // One member is connected → not stranded. Any transient countdown from the
        // initial (both-connecting) moment must be disarmed, and firing whatever is
        // pending must NOT trip the fallback (the fire re-checks the condition).
        scheduler.fireAll()
        drainQueues(backend)   // a fired watchdog hops onto `stateQueue`, then un-gates the tap
        #expect(!backend.test_silenceFallbackActive,
                "a partly-connected selection is still audible — the watchdog must not fall back")
        #expect(!backend.test_silenceWatchdogArmed,
                "with a device connected, no countdown should be armed")
        #expect(capture.isCapturing, "capture stays gated — the connected member is streaming")
    }

    /// (d) A reconnect BEFORE the countdown elapses cancels the armed watchdog, so
    /// it never fires and the Mac never falls back.
    @Test func silenceWatchdogCancelsOnReconnectBeforeTimeout() async {
        let scheduler = ManualWatchdogScheduler()
        let (backend, engine, discovery) = makeBackend(watchdogScheduler: scheduler)
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:74", name: "Flap Speaker")
        await connectAP2(backend, engine, discovery, device)
        await pollUntil { capture.isCapturing }
        backend.setWakeAudioRestoreDelay(600)

        // Strand → the countdown arms (but we do NOT fire it yet).
        engine.pushState(device.outputID, .failed)
        await pollUntil { scheduler.hasPending }
        #expect(backend.test_silenceWatchdogArmed)

        // The device recovers before the countdown elapses → the armed timer cancels.
        engine.pushState(device.outputID, .connected)
        await pollUntil { !backend.test_silenceWatchdogArmed }
        #expect(!scheduler.hasPending, "a reconnect before T must cancel the armed countdown")

        // Even if the (cancelled) timer somehow still fired, the re-check keeps it inert.
        scheduler.fireAll()
        drainQueues(backend)   // a fired watchdog hops onto `stateQueue`, then un-gates the tap
        #expect(!backend.test_silenceFallbackActive, "the watchdog must never fire once cancelled")
        #expect(capture.isCapturing, "capture stayed gated the whole time — no fallback")
    }

    // MARK: Fix B — the fallback banner never strands ON (invariant 4)

    /// The exact stranding sequence that used to leave the "playing on this Mac"
    /// banner ON forever: watchdog fires (banner true) → SLEEP clears the override
    /// WITHOUT emitting → WAKE → the desired device reconnects → reconcile's
    /// else-branch runs but the override is already false, so its `false` emit is
    /// skipped. With the clear centralized through `clearSilenceOverride()`, the
    /// `.localFallbackActive(false)` is emitted on the genuine true→false edge (at
    /// sleep), so the banner is retracted and never strands ON.
    @Test func fallbackBannerClearsAcrossSleepWakeReconnectCycle() async {
        let scheduler = ManualWatchdogScheduler()
        let (backend, engine, discovery) = makeBackend(watchdogScheduler: scheduler)
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:92", name: "Banner Speaker")
        await connectAP2(backend, engine, discovery, device)
        await pollUntil { capture.isCapturing }
        backend.setWakeAudioRestoreDelay(600)

        // Strand + fire → fallback active (banner true).
        engine.pushState(device.outputID, .failed)
        await pollUntil { scheduler.hasPending }
        scheduler.fireAll()
        await pollUntil { backend.test_silenceFallbackActive }

        // Subscribe, then run the FULL sleep → wake → reconnect cycle. A banner-clear
        // (`false`) must be emitted somewhere in it, and the fallback must end cleared.
        let events = await collect(from: backend) {
            $0.contains { if case .localFallbackActive(false) = $0 { return true } else { return false } }
        } after: {
            backend.handleSystemWillSleep()
            backend.handleSystemDidWake()
            engine.pushState(device.outputID, .connected)
        }
        #expect(events.contains { if case .localFallbackActive(false) = $0 { return true } else { return false } },
                "the banner-clear must be emitted on the true→false edge — the banner must never strand ON")
        await pollUntil { !backend.test_silenceFallbackActive }
        #expect(!backend.test_silenceFallbackActive, "the fallback must end cleared, not stuck on")
    }

    /// Fix B idempotency: a sleep/wake cycle with the override NEVER active must emit
    /// NO `.localFallbackActive` at all — `clearSilenceOverride()` never fires a
    /// spurious `false` that would flap the banner off when it was never on.
    @Test func noSpuriousFallbackClearWhenOverrideWasNeverActive() async {
        let (backend, engine, discovery) = makeBackend()
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:93", name: "No-Spurious Speaker")
        await connectAP2(backend, engine, discovery, device)   // connected; fallback never activated
        await pollUntil { capture.isCapturing }

        // Manually record any fallback events across a sleep/wake cycle (no
        // expectation, so a legitimately empty result doesn't fail on timeout).
        let (recorder, task) = recordEvents(backend)
        defer { task.cancel() }
        backend.handleSystemWillSleep()
        backend.handleSystemDidWake()
        // Sleep and wake each clear the override in their own `stateQueue` block.
        await recorder.flush(backend)
        let fallbackEvents = recorder.events.filter {
            if case .localFallbackActive = $0 { return true } else { return false }
        }
        #expect(fallbackEvents.isEmpty,
                "no fallback event may be emitted when the override was never active (\(fallbackEvents.count) seen)")
    }

    // MARK: Fix C — dead-group fallback has its OWN always-on short delay

    /// The dead-group / stranded fallback during NORMAL operation arms on the
    /// dedicated always-on `silenceFallbackDelay` — NOT the user's wake-restore
    /// preference — so a "Never" wake-restore setting can never reopen R11's
    /// indefinite silence. The fallback still fires and un-gates.
    @Test func silenceFallbackArmsOnAlwaysOnDelayEvenWhenWakeRestoreNever() async {
        let scheduler = ManualWatchdogScheduler()
        let (backend, engine, discovery) = makeBackend(watchdogScheduler: scheduler, silenceFallbackDelay: 7)
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:94", name: "Dead Group Speaker")
        await connectAP2(backend, engine, discovery, device)
        await pollUntil { capture.isCapturing }
        backend.setWakeAudioRestoreDelay(nil)   // "Never" — must NOT disable the dead-group fallback

        // The group dies during NORMAL operation (an out-of-band `.failed`, not a
        // sleep/wake) → the countdown arms on the always-on delay, not the wake pref.
        engine.pushState(device.outputID, .failed)
        await pollUntil { scheduler.hasPending }
        #expect(scheduler.lastDelay == 7,
                "a normal-operation dead group arms on the ALWAYS-ON silence delay, not the (Never) wake pref")

        // ...and it still fires: "Never" can't disable the dead-group fallback (R11).
        let events = await collect(from: backend) {
            $0.contains { if case .localFallbackActive(true) = $0 { return true } else { return false } }
        } after: { scheduler.fireAll() }
        #expect(events.contains { if case .localFallbackActive(true) = $0 { return true } else { return false } },
                "'Never' on wake-restore must NOT disable the dead-group silence fallback (R11)")
        await pollUntil { backend.test_silenceFallbackActive && !capture.isCapturing }
    }

    /// No regression: the wake-from-sleep restore path keeps using the user's
    /// `wakeAudioRestoreDelay` preference (a separate, possibly-longer grace after a
    /// sleep), distinct from the always-on dead-group delay.
    @Test func wakeRestoreHonorsWakePreferenceNotAlwaysOnDelay() async {
        let scheduler = ManualWatchdogScheduler()
        let (backend, engine, discovery) = makeBackend(watchdogScheduler: scheduler, silenceFallbackDelay: 7)
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:95", name: "Wake Pref Speaker")
        await connectAP2(backend, engine, discovery, device)
        await pollUntil { capture.isCapturing }
        backend.setWakeAudioRestoreDelay(123)   // a distinct wake preference
        engine.addFailures = [device.outputID.rawValue]   // post-wake, nothing reconnects → arms

        backend.handleSystemWillSleep()
        await pollUntil { !capture.isCapturing }
        backend.handleSystemDidWake()

        // The post-wake arm uses the WAKE preference (123), not the always-on 7.
        await pollUntil { scheduler.hasPending }
        #expect(scheduler.lastDelay == 123,
                "the post-wake restore path must keep honoring wakeAudioRestoreDelay (no regression)")
    }

    // MARK: System-AirPlay guard (Wave 3 W3-T3, PLAN-RELIABILITY.md)
    //
    // "If the user sets an AirPlay device as the *system* default output while we
    // stream, surface a note (double-path audio / echo risk)." These drive the
    // guard deterministically through the injected `systemDefaultOutputIsAirPlayClass`
    // provider — no real Core Audio transport-type query in the loop.

    /// (a) The system default output IS AirPlay-class and we ARE streaming
    /// (whole-system capture running): the note fires.
    @Test func systemAirPlayGuardFiresWhenSystemDefaultIsAirPlayWhileStreaming() async {
        let (backend, engine, discovery) = makeBackend(systemDefaultOutputIsAirPlayClass: { true })
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:A0", name: "Guard Speaker A")

        // Subscribe BEFORE connecting: the guard's edge-triggered emit fires
        // synchronously inside `setOutputSet` (as soon as the capture gate wants
        // on), which can land before `connectAP2`'s own polls return — a
        // subscription started afterward could miss it (`makeEventStream()` only
        // replays `.deviceAdded`, not historical events).
        let (recorder, task) = recordEvents(backend)
        defer { task.cancel() }

        await connectAP2(backend, engine, discovery, device)
        await pollUntil { capture.isCapturing }
        await recorder.flush(backend)

        let noteEvents = recorder.events.filter {
            if case .systemDefaultIsAirPlayActive = $0 { return true } else { return false }
        }
        #expect(noteEvents.contains { if case .systemDefaultIsAirPlayActive(true) = $0 { return true } else { return false } },
                "the double-path note must fire once streaming starts with an AirPlay-class system default")
        #expect(backend.test_systemAirPlayGuardActive)
    }

    /// (b) The system default output is NOT AirPlay-class (built-in/BT) while we
    /// ARE streaming: no note.
    @Test func systemAirPlayGuardDoesNotFireWhenSystemDefaultIsNotAirPlay() async {
        let (backend, engine, discovery) = makeBackend(systemDefaultOutputIsAirPlayClass: { false })
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:A1", name: "Guard Speaker B")
        await connectAP2(backend, engine, discovery, device)
        await pollUntil { capture.isCapturing }

        // Record from here; the flush delivers any (wrongly-firing) note event
        // emitted so far.
        let (recorder, task) = recordEvents(backend)
        defer { task.cancel() }
        await recorder.flush(backend)
        let noteEvents = recorder.events.filter {
            if case .systemDefaultIsAirPlayActive = $0 { return true } else { return false }
        }
        #expect(noteEvents.isEmpty,
                "no note may fire while the system default is not AirPlay-class (\(noteEvents.count) seen)")
        #expect(!backend.test_systemAirPlayGuardActive)
    }

    /// (c1) The note clears when STREAMING STOPS, even though the system default
    /// is still AirPlay-class — there's nothing left to double up.
    @Test func systemAirPlayGuardClearsWhenStreamingStops() async {
        let (backend, engine, discovery) = makeBackend(systemDefaultOutputIsAirPlayClass: { true })
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:A2", name: "Guard Speaker C")
        await connectAP2(backend, engine, discovery, device)
        await pollUntil { backend.test_systemAirPlayGuardActive }
        #expect(capture.isCapturing)

        // Deselect everything → streaming stops → the gate un-runs capture.
        let events = await collect(from: backend) {
            $0.contains { if case .systemDefaultIsAirPlayActive(false) = $0 { return true } else { return false } }
        } after: { backend.setOutputSet([]) }
        #expect(events.contains { if case .systemDefaultIsAirPlayActive(false) = $0 { return true } else { return false } },
                "the note must clear the instant streaming stops")
        await pollUntil { !capture.isCapturing }
        #expect(!backend.test_systemAirPlayGuardActive)
    }

    /// (c2) The note clears when the system default output CHANGES AWAY from
    /// AirPlay-class, even though streaming continues uninterrupted.
    @Test func systemAirPlayGuardClearsWhenDefaultOutputChangesAwayFromAirPlay() async {
        let isAirPlay = LockedBool(true)
        let systemVolume = FakeSystemVolume()
        let (backend, engine, discovery) = makeBackend(
            systemVolume: systemVolume,
            systemDefaultOutputIsAirPlayClass: { isAirPlay.get() })
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:A3", name: "Guard Speaker D")
        await connectAP2(backend, engine, discovery, device)
        await pollUntil { backend.test_systemAirPlayGuardActive }
        #expect(capture.isCapturing)

        // The system default output switches to something non-AirPlay (BT
        // headphones, built-in speakers, …) — simulated via the same
        // `defaultDeviceChanged` signal a real Sound-menu switch fires.
        isAirPlay.set(false)
        let events = await collect(from: backend) {
            $0.contains { if case .systemDefaultIsAirPlayActive(false) = $0 { return true } else { return false } }
        } after: {
            systemVolume.fireExternalChange(volume: nil, muted: nil, defaultDeviceChanged: true)
        }
        #expect(events.contains { if case .systemDefaultIsAirPlayActive(false) = $0 { return true } else { return false } },
                "the note must clear when the default output changes away from AirPlay-class")
        #expect(!backend.test_systemAirPlayGuardActive)
        // Streaming itself is untouched — this is a UI note, not an audio-path change.
        #expect(capture.isCapturing, "the guard note must never itself alter the capture gate")
        #expect(backend.devices.first { $0.id == device.id }?.isSelected == true)
    }

    /// Fix W3-T3 (adversarial finding W3-T3): the double-path note must be CLEARED on
    /// sleep, exactly as `handleSystemWillSleep` already clears the silence-override
    /// banner. Sleep drives `captureRunning` false but hits neither
    /// `reconcileSystemAirPlayGuard`'s else-branch nor `stop()`, so without the added
    /// `clearSystemAirPlayGuard()` the note strands ON while nothing streams. Verified
    /// end-to-end via the narrow strand sequence: note active → sleep → wake with the
    /// selection gone (`reconcileCaptureGate` early-returns, capture stays off).
    @Test func systemAirPlayGuardClearedOnSleep() async {
        let (backend, engine, discovery) = makeBackend(systemDefaultOutputIsAirPlayClass: { true })
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:A4", name: "Guard Sleep Speaker")
        await connectAP2(backend, engine, discovery, device)
        await pollUntil { backend.test_systemAirPlayGuardActive }   // note active while streaming
        #expect(capture.isCapturing)

        // Sleep must emit the note-clear on the true→false edge (mirroring
        // `clearSilenceOverride()`), else `captureRunning` goes false while the note
        // strands ON — a UI-truth lie.
        let events = await collect(from: backend) {
            $0.contains { if case .systemDefaultIsAirPlayActive(false) = $0 { return true } else { return false } }
        } after: { backend.handleSystemWillSleep() }
        #expect(events.contains { if case .systemDefaultIsAirPlayActive(false) = $0 { return true } else { return false } },
                "sleep must emit the double-path note-clear")
        #expect(!backend.test_systemAirPlayGuardActive,
                "the double-path note must not strand ON across sleep")

        // The strand sequence's tail: wake with the selection gone. `reconcileCaptureGate`
        // early-returns (nothing to stream), so the note must simply STAY cleared.
        backend.setOutputSet([])
        backend.handleSystemDidWake()
        drainQueues(backend)   // wake re-evaluates the note on `stateQueue`
        #expect(!backend.test_systemAirPlayGuardActive,
                "the note stays cleared after a wake with the selection gone (no re-strand)")
    }

    /// Fix W3-T3 idempotency guard: sleep must NOT emit a spurious note-clear when the
    /// note was never active — the added `clearSystemAirPlayGuard()` only emits on a
    /// genuine true→false edge. Here the system default is NOT AirPlay-class, so the
    /// note never fires and sleep must stay silent on that channel.
    @Test func sleepEmitsNoGuardClearWhenNoteWasNeverActive() async {
        let (backend, engine, discovery) = makeBackend(systemDefaultOutputIsAirPlayClass: { false })
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:A5", name: "No-Note Sleep Speaker")
        await connectAP2(backend, engine, discovery, device)
        await pollUntil { capture.isCapturing }
        #expect(!backend.test_systemAirPlayGuardActive)

        let (recorder, task) = recordEvents(backend)
        defer { task.cancel() }
        backend.handleSystemWillSleep()
        await pollUntil { engine.removedIDs.contains(device.outputID) }
        // Sleep clears the note in its own `stateQueue` block; the flush has
        // recorded any spurious emit.
        await recorder.flush(backend)
        let noteEvents = recorder.events.filter {
            if case .systemDefaultIsAirPlayActive = $0 { return true } else { return false }
        }
        #expect(noteEvents.isEmpty,
                "sleep must not emit a spurious note-clear when the note was never active (\(noteEvents.count) seen)")
    }

    // MARK: Takeover status strip (T6, PLAN-AIRPLAY-COEXISTENCE.md)
    //
    // `convergeDevice` races macOS off the PTP timing ports via T5's switch-away
    // + T4's bounded `ptpHelperActivator.activate(timeout:)` wait. These pin down
    // that the strip's four states are emitted from that same sequence, in the
    // ORDER the plan calls for: state 1/2 never show a transient wait, state 3
    // only shows when a bounded wait genuinely starts, and it auto-clears.

    /// State 1 (`.needsApproval`): `willWaitForClock == false` short-circuits
    /// `activate` instantly (proven hermetically at the seam level in
    /// `PTPHelperActivationTests`), so `convergeDevice` must resolve directly to
    /// `.needsApproval` and NEVER emit the transient `.takingOver` state —
    /// that's the "no waiting" guarantee at the integration level, not just the
    /// activator's own timing.
    @Test func takeoverStatusNeedsApprovalNeverShowsTakingOver() async {
        let activator = ScriptedPTPHelperActivator(willWaitForClock: false, outcome: .needsApproval(.requiresApproval))
        let (backend, engine, discovery) = makeBackend(ptpHelperActivator: activator)
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:B0", name: "Needs Approval Speaker")
        await startAndDiscover(backend, engine, discovery, device)

        let events = await collect(from: backend, until: { events in
            takeoverEvents(in: events).contains { $0 == .needsApproval(.requiresApproval) }
        }, after: { backend.setOutputSet([device.id]) })

        let statuses = takeoverEvents(in: events)
        #expect(statuses == [.needsApproval(.requiresApproval)],
                "state 1 must resolve directly, with no other takeover event before or after it")
        #expect(backend.devices.first { $0.id == device.id }?.connectionState
                == .failed(ConnectionFailure(cause: .timingUnavailable)),
                "the row-level failure (T4) still fires alongside the strip's explanation")
    }

    /// State 2 (`.helperMissing`): a `.notFound` status maps to the strip's
    /// "missing from the bundle" vocabulary, not the raw `.needsApproval` case —
    /// its remedy differs (reinstall, not open Login Items), same "no waiting"
    /// discipline as state 1.
    @Test func takeoverStatusHelperMissingResolvesDirectly() async {
        let activator = ScriptedPTPHelperActivator(willWaitForClock: false, outcome: .needsApproval(.notFound))
        let (backend, engine, discovery) = makeBackend(ptpHelperActivator: activator)
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:B1", name: "Missing Helper Speaker")
        await startAndDiscover(backend, engine, discovery, device)

        let events = await collect(from: backend, until: { events in
            takeoverEvents(in: events).contains { $0 == .helperMissing }
        }, after: { backend.setOutputSet([device.id]) })

        #expect(takeoverEvents(in: events) == [.helperMissing],
                "a `.notFound` status must resolve to `.helperMissing`, and nothing else")
    }

    /// State 3 → ready: `willWaitForClock == true` means the strip shows
    /// "taking over" WHILE the bounded wait is in flight, then auto-clears
    /// (`nil`) the instant the outcome resolves `.ready` — mirroring
    /// `reconcileSystemAirPlayGuard`'s edge-triggered discipline so the strip
    /// can never strand on a stale spinner.
    @Test func takeoverStatusTakingOverClearsOnReady() async {
        let activator = ScriptedPTPHelperActivator(willWaitForClock: true, outcome: .ready)
        let (backend, engine, discovery) = makeBackend(ptpHelperActivator: activator)
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:B2", name: "Taking Over Speaker")
        await startAndDiscover(backend, engine, discovery, device)

        let events = await collect(from: backend, until: { events in
            takeoverEvents(in: events).contains { $0 == nil }
        }, after: { backend.setOutputSet([device.id]) })

        #expect(takeoverEvents(in: events) == [.takingOver, nil],
                "the strip must show 'taking over' then auto-clear once the clock is ready")
        // The strip clears the INSTANT the clock is known ready — deliberately
        // before `addOutput` itself resolves (T6 is about the ports, not the
        // rest of the connect) — so `isSelected` flips true slightly LATER;
        // poll rather than asserting immediately after `collect` returns.
        await pollUntil { backend.devices.first { $0.id == device.id }?.isSelected == true }
        #expect(backend.devices.first { $0.id == device.id }?.isSelected == true,
                "the connect itself must still succeed once the clock is ready")
    }

    /// State 3 → 4: the same transient "taking over" state precedes the
    /// timeout backstop when the wait genuinely runs out with the helper
    /// `.enabled`.
    @Test func takeoverStatusTakingOverThenTimesOut() async {
        let activator = ScriptedPTPHelperActivator(willWaitForClock: true, outcome: .timingPortsUnavailable)
        let (backend, engine, discovery) = makeBackend(ptpHelperActivator: activator)
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:B3", name: "Timed Out Speaker")
        await startAndDiscover(backend, engine, discovery, device)

        let events = await collect(from: backend, until: { events in
            takeoverEvents(in: events).contains { $0 == .timedOut }
        }, after: { backend.setOutputSet([device.id]) })

        #expect(takeoverEvents(in: events) == [.takingOver, .timedOut],
                "the strip must show 'taking over' before settling on the timeout backstop")
        #expect(backend.devices.first { $0.id == device.id }?.connectionState
                == .failed(ConnectionFailure(cause: .timingUnavailable)))
    }

    /// Banner-flash fix (2026-08-06): with the production debounce in force, a
    /// clock wait that resolves BEFORE `takeoverStripDelay` elapses must never
    /// mount the transient `.takingOver` strip at all — no blue flash, no
    /// double panel re-fit — even though `willWaitForClock` was true. (The
    /// ordering tests above pass `takeoverStripDelay: 0` to keep the old
    /// synchronous emit for a wait that IS observed.)
    @Test func fastClockWaitNeverFlashesTakingOverStrip() async {
        let activator = ScriptedPTPHelperActivator(willWaitForClock: true, outcome: .ready)
        let (backend, engine, discovery) = makeBackend(
            ptpHelperActivator: activator, takeoverStripDelay: 5)
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:B6", name: "Fast Takeover Speaker")
        await startAndDiscover(backend, engine, discovery, device)

        let events = await collect(from: backend, until: { events in
            events.contains {
                if case .deviceUpdated(let d) = $0 { return d.id == device.id && d.connectionState == .connected }
                else { return false }
            }
        }, after: { backend.setOutputSet([device.id]) })

        #expect(takeoverEvents(in: events).isEmpty,
                "a wait that resolves inside the debounce window must mount no takeover strip")
    }

    /// Edge-triggered discipline (mirrors `reconcileSystemAirPlayGuard`): a
    /// SECOND connect attempt that resolves to the exact same takeover status
    /// must NOT re-emit it — only a genuine change fires.
    @Test func takeoverStatusDoesNotReemitAnUnchangedState() async {
        let activator = ScriptedPTPHelperActivator(willWaitForClock: false, outcome: .needsApproval(.requiresApproval))
        let (backend, engine, discovery) = makeBackend(ptpHelperActivator: activator)
        defer { backend.stop() }
        let deviceA = ap2Device(id: "AA:BB:CC:DD:EE:B4", name: "Repeat Speaker A")
        let deviceB = ap2Device(id: "AA:BB:CC:DD:EE:B5", name: "Repeat Speaker B")
        await startAndDiscover(backend, engine, discovery, deviceA)
        await startAndDiscover(backend, engine, discovery, deviceB)

        _ = await collect(from: backend, until: { events in
            takeoverEvents(in: events).contains { $0 == .needsApproval(.requiresApproval) }
        }, after: { backend.setOutputSet([deviceA.id]) })

        // A second, independent connect attempt resolving to the SAME status
        // must be silent on this channel. The status is decided inside that
        // converge, so once it has finished, a (wrong) emit has been recorded.
        let (recorder, task) = recordEvents(backend)
        defer { task.cancel() }
        backend.setOutputSet([deviceA.id, deviceB.id])
        await awaitConvergesSettled(backend)
        await recorder.flush(backend)
        #expect(takeoverEvents(in: recorder.events).isEmpty,
                "an unchanged takeover status must not re-emit on a second connect attempt")
    }

    /// Never-strand invariant: a `stop()` mid-takeover (or with a stale
    /// terminal state still showing) must clear the strip — there is no more
    /// connect for it to explain, mirroring `clearSystemAirPlayGuard()`'s
    /// stop()-path clear.
    @Test func takeoverStatusClearsOnStop() async {
        let activator = ScriptedPTPHelperActivator(willWaitForClock: false, outcome: .timingPortsUnavailable)
        let (backend, engine, discovery) = makeBackend(ptpHelperActivator: activator)
        let device = ap2Device(id: "AA:BB:CC:DD:EE:B6", name: "Stranded Speaker")
        await startAndDiscover(backend, engine, discovery, device)

        _ = await collect(from: backend, until: { events in
            takeoverEvents(in: events).contains { $0 == .timedOut }
        }, after: { backend.setOutputSet([device.id]) })

        let events = await collect(from: backend, until: { events in
            takeoverEvents(in: events).contains { $0 == nil }
        }, after: { backend.stop() })
        #expect(takeoverEvents(in: events) == [nil], "stop() must clear a stranded takeover status")
    }

    @Test func handleAppLaunchedRefreshesSystemTapExclusionForExcludedApp() async {
        let (backend, engine, _) = makeBackend()
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        backend.handleAppLaunched(bundleID: "com.excluded.only")

        #expect(capture.refreshedBundleIDs == ["com.excluded.only"],
                Comment(rawValue: "handleAppLaunched must refresh the system tap's exclusion pids even for a bundle ID with no active route (a purely user-excluded app)"))
    }

    /// R14: a ROUTED app's relaunch also refreshes the system-tap exclusion
    /// (not just its own per-app capture restart), so its fresh pid can't
    /// double into both the target route and the system/Main-Out mix.
    @Test func handleAppLaunchedRefreshesSystemTapExclusionForRoutedApp() async {
        let (backend, engine, discovery) = makeBackend(injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.routed.relaunch"]))
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:92", name: "Refresh Speaker")
        await startAndDiscover(backend, engine, discovery, device)

        backend.updateAppRoutes([route("com.routed.relaunch", name: "Relaunch", toDevice: device.id)])
        await pollUntil { engine.streamAddCalls.contains { $0.0 == device.outputID } }

        backend.handleAppTerminated(bundleID: "com.routed.relaunch")
        await pollUntil { engine.removedIDs.contains(device.outputID) }

        backend.handleAppLaunched(bundleID: "com.routed.relaunch")

        #expect(capture.refreshedBundleIDs.contains("com.routed.relaunch"),
               "a routed app's relaunch must also refresh the system tap's exclusion pids")
    }

    /// R9 (W1-T7 Gap 2): routing an app BEFORE it plays any sound double-sends it
    /// the moment it starts — its audio reaching its own device AND the system mix.
    /// Until the app is audible its pid cannot be translated to a Core Audio process
    /// object, so the whole-system tap's exclusion list does not actually exclude it,
    /// and nothing else re-resolves for this case: the app's PID set never changed,
    /// only the pid's TRANSLATABILITY did, which the membership diff cannot see. The
    /// fix hangs the re-resolve off the per-app tap reaching `.capturing`.
    ///
    /// This is the missing regression guard for that wiring — the fix itself survived
    /// the 2026-07-24 `main` merge, its test did not. Discriminating because the test
    /// never calls `handleAppLaunched`, the backend's ONLY other refresh call site, so
    /// a recorded refresh can only have come from the capture-health transition.
    @Test func exclusionRefreshesWhenARoutedAppFinallyBecomesAudible() async {
        // Fails the first tap attempt with `.processNotYetAudible` (routed while
        // silent), then succeeds. The retry fires only when this clock says, so
        // the "not yet audible" assertion below runs before it.
        let tap = FlakyThenSucceedsTap(failuresBeforeSuccess: 1)
        let retries = ManualDelayClock()
        let resolver = singleProcessResolver(["com.notyet.audible": 4242])
        let perAppCapture = PerAppCaptureCoordinator(
            makeTap: { tap }, processResolver: resolver, muteBehavior: .mutedWhenTapped)
        let engine = SpyEngine()
        let discovery = FakeDiscovery()
        let backend = NativeBackend(
            engineControl: engine, discoverySource: discovery, systemVolume: FakeSystemVolume(),
            ptpHelperActivator: AlwaysReadyPTPHelperActivator(),
            processResolver: resolver, injectedPerAppCapture: perAppCapture,
            processNotYetAudibleRetryDelay: 1, processNotYetAudibleMaxBackoff: 4,
            delayClock: retries.clock,
            aggregateControl: NoOpAggregateControl(),
            handoffWatcherFactory: { onBlockedAttempt in
                AirPlayHandoffWatcher(spawn: NoOpLogStream(), onBlockedAttempt: onBlockedAttempt)
            })
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:95", name: "Not-Yet-Audible Speaker")
        await startAndDiscover(backend, engine, discovery, device)

        backend.updateAppRoutes([route("com.notyet.audible", name: "Quiet", toDevice: device.id)])

        // First attempt: the app is routed but silent, so the tap fails and no
        // exclusion refresh has happened yet — this is exactly the window in which
        // the app's audio would leak into the system mix if it started now.
        await pollUntil { tap.attemptsMade >= 1 }
        #expect(!capture.refreshedBundleIDs.contains("com.notyet.audible"),
                "nothing should have refreshed yet — the app has never been audible")

        // The app starts playing: the retry's tap succeeds, capture health goes
        // `.capturing`, and THAT is the edge which must re-resolve the exclusion.
        await pollUntil { retries.pendingCount > 0 }
        retries.fireAll()
        await pollUntil { tap.attemptsMade >= 2 }
        await pollUntil { capture.refreshedBundleIDs.contains("com.notyet.audible") }
        #expect(capture.refreshedBundleIDs.contains("com.notyet.audible"),
                Comment(rawValue: "the instant a routed app's per-app tap reaches .capturing, the whole-system tap's exclusion must re-resolve — its pid only became translatable now, so until this refresh the app is double-sent to its device AND the system mix"))
    }

    // MARK: Per-device + Main Out EQ (tone)

    /// A live scrub (`commit: false`) is heard immediately and seen immediately:
    /// the device snapshot carries the new value out on `deviceUpdated`, the same
    /// optimistic echo a volume change gets.
    @Test func setEQEchoesTheValueOnDeviceUpdated() async {
        let (backend, engine, discovery) = makeBackend()
        let device = ap2Device()
        await startSelectAndStream(backend, engine, discovery, FakeCapture(), device)
        defer { backend.stop() }

        let eq = DeviceEQ(bassDB: 4, trebleDB: -2)
        let events = await collect(from: backend) { events in
            events.contains {
                if case .deviceUpdated(let d) = $0 { return d.id == device.id && d.eq == eq }
                return false
            }
        } after: { backend.setEQ(eq, for: device.id, commit: false) }

        #expect(events.contains {
            if case .deviceUpdated(let d) = $0 { return d.id == device.id && d.eq == eq }
            return false
        }, "an EQ edit must echo back on the device snapshot, committed or not")
    }

    /// A committed edit reaches disk, and a NEW backend over the same directory
    /// starts already knowing it: the device it re-connects goes straight onto an
    /// EQ stream with no second edit from the user.
    @Test func committedEQPersistsAndAFreshBackendReloadsIt() async throws {
        let directory = isolation.scratchDir
        let device = ap2Device()
        let eq = DeviceEQ(bassDB: 6)

        do {
            let (backend, engine, discovery) = makeBackend(eqStore: DeviceEQStore(directory: directory))
            await startSelectAndStream(backend, engine, discovery, FakeCapture(), device)
            defer { backend.stop() }
            backend.setEQ(eq, for: device.id, commit: true)
            await pollUntil { (try? DeviceEQStore(directory: directory).load())??.devices[device.id] != nil }
        }

        let saved = try DeviceEQStore(directory: directory).load()
        #expect(saved?.devices[device.id] == eq, "a committed edit must be on disk")

        let (reloaded, engine, discovery) = makeBackend(eqStore: DeviceEQStore(directory: directory))
        await startSelectAndStream(reloaded, engine, discovery, FakeCapture(), device)
        defer { reloaded.stop() }
        await pollUntil { (engine.liveStream(of: device.outputID) ?? 0) >= SpyEngine.wholeSystemStreamIDBase }
        #expect((engine.liveStream(of: device.outputID) ?? 0) >= SpyEngine.wholeSystemStreamIDBase,
                "a backend that loaded a stored EQ must put the device on its own stream at connect")
    }

    /// A stored EQ is on the row the moment it appears — at DISCOVERY, before
    /// anything is selected or streaming. The snapshot is what the UI renders,
    /// so a device whose audio is being shaped must never be drawn flat.
    @Test func aStoredEQIsOnTheDeviceSnapshotFromDiscovery() async throws {
        let directory = isolation.scratchDir
        let device = ap2Device()
        let eq = DeviceEQ(bassDB: 3, loudness: true)
        try DeviceEQStore(directory: directory).save(mainOut: nil, devices: [device.id: eq])

        let (backend, engine, discovery) = makeBackend(eqStore: DeviceEQStore(directory: directory))
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let events = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        let added = events.compactMap {
            if case .deviceAdded(let d) = $0 { return d } else { return nil }
        }.first { $0.id == device.id }
        #expect(added?.eq == eq, "the first snapshot of a device must already carry its stored tone")
        #expect(added?.eqBypassReason == nil,
                "nothing is streaming yet, so nothing can have been bypassed")
        #expect(backend.devices.first { $0.id == device.id }?.eq == eq)
    }

    /// A connect binds the speaker straight to its OWN stream — before any EQ is
    /// set — and no edit ever moves it again. Moving a live session is a fresh
    /// AirPlay negotiation that throws away the receiver's ~2 s lead, which the
    /// owner hears as a gap on every crossing between flat and shaped.
    @Test func aConnectBindsStraightToTheDevicesOwnStreamAndAnEditNeverRebinds() async throws {
        let (backend, engine, discovery) = makeBackend()
        let device = ap2Device()
        await startSelectAndStream(backend, engine, discovery, FakeCapture(), device)
        defer { backend.stop() }

        let home = try #require(engine.liveStream(of: device.outputID))
        #expect(home >= SpyEngine.wholeSystemStreamIDBase,
                "a fresh connect owns its own stream with no EQ set at all")

        backend.setEQ(DeviceEQ(trebleDB: 3), for: device.id, commit: true)
        await pollUntil { backend.devices.first { $0.id == device.id }?.eq.trebleDB == 3 }
        backend.setEQ(.flat, for: device.id, commit: true)
        await pollUntil { backend.devices.first { $0.id == device.id }?.eq == .flat }

        #expect(engine.liveStream(of: device.outputID) == home,
                "a shaped value and a flat one live on the SAME stream — only the coefficients change")
        #expect(engine.rebindCalls.isEmpty,
                "no EQ value may move a live session: that is the gap this design exists to remove")
    }

    /// A speaker with a SAVED curve costs exactly one AirPlay session on connect.
    /// Binding it to stream 0 and moving it onto a shaped stream afterwards is
    /// two negotiations for one connect, and the second one is the silence the
    /// owner hears.
    @Test func aStoredCurveCostsOneSessionOnConnect() async throws {
        let directory = isolation.scratchDir
        let device = ap2Device()
        try DeviceEQStore(directory: directory).save(
            mainOut: nil, devices: [device.id: DeviceEQ(bassDB: 4)])

        let (backend, engine, discovery) = makeBackend(eqStore: DeviceEQStore(directory: directory))
        let capture = FakeCapture()
        await startSelectAndStream(backend, engine, discovery, capture, device)
        defer { backend.stop() }

        let home = try #require(engine.liveStream(of: device.outputID))
        #expect(home >= SpyEngine.wholeSystemStreamIDBase,
                "the stored curve's speaker binds straight to its own stream")
        #expect(engine.ops.filter { $0 == "add:\(device.outputID.rawValue)" }.count == 1,
                "one connect, one session — a second add is the double negotiation the user hears")
        #expect(engine.rebindCalls.isEmpty, "nothing may move the session the connect just established")

        await pollUntil {
            capture.eqPlans.last?.streams
                .contains { $0.streamID == home && $0.processor != nil } == true
        }
        #expect(capture.eqPlans.last?.streams
            .contains { $0.streamID == home && $0.processor != nil } == true,
            "the plan must shape the very stream the session is bound to")
    }

    /// The whole-mix tone is readable back off the backend, so the Main Audio
    /// page can seed its editor from what is actually in force.
    @Test func mainOutEQRoundTripsThroughTheGetter() async {
        let (backend, engine, discovery) = makeBackend()
        #expect(backend.mainOutEQ == .flat, "a fresh backend has no tone stored")

        let device = ap2Device()
        await startSelectAndStream(backend, engine, discovery, FakeCapture(), device)
        defer { backend.stop() }

        backend.setMainOutEQ(DeviceEQ(trebleDB: 3), commit: true)
        await pollUntil { backend.mainOutEQ == DeviceEQ(trebleDB: 3) }
        #expect(backend.mainOutEQ == DeviceEQ(trebleDB: 3))
    }

    /// One more whole-system speaker than the engine has streams for: stream 0
    /// carries the flat program, so the LAST speaker to connect shares it, keeps
    /// its stored values, and says out loud why they are not reaching the audio.
    /// No engine op is ever issued on its behalf — there is nowhere to move it.
    @Test func theSpeakerThatConnectsWithNoStreamLeftSharesStreamZeroAndSaysSo() async {
        let (backend, engine, discovery) = makeBackend()
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start()
        defer { backend.stop() }
        await waitUntilStarted(engine)

        // One speaker per stream the engine has, which is one more than the
        // capacity less stream 0. Driven off the constant so a capacity change
        // keeps the shape.
        let devices = (1...NativeBackend.engineStreamCapacity).map { index in
            ap2Device(id: String(format: "AA:BB:CC:DD:EE:%02d", index), name: "Speaker \(index)")
        }
        for device in devices {
            _ = await collect(from: backend) { events in
                events.contains {
                    if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false }
                }
            } after: { discovery.fire(.appeared(device)) }
        }
        // Selected ONE AT A TIME: the speaker left out is decided by connect
        // order, so a single `setOutputSet` would leave which one loses up to
        // converge scheduling.
        var selected: Set<String> = []
        for device in devices {
            selected.insert(device.id)
            backend.setOutputSet(selected)
            await pollUntil { engine.liveStream(of: device.outputID) != nil }
        }

        // One shared curve is enough: every speaker owns a stream whatever its
        // values are, so nothing here depends on the settings being distinct.
        let eq = DeviceEQ(bassDB: 3)
        for device in devices { backend.setEQ(eq, for: device.id, commit: true) }

        let loser = devices.last!
        await pollUntil {
            backend.devices.filter { $0.eqBypassReason != nil }.count == 1
        }
        let bypassed = backend.devices.filter { $0.eqBypassReason != nil }.map(\.id)
        #expect(bypassed == [loser.id], "exactly the speaker that found no stream left is bypassed")
        #expect(backend.devices.first { $0.id == loser.id }?.eqBypassReason == .streamBudget,
                "the budget is the reason, and the drawer's sentence depends on knowing that")
        #expect(engine.liveStream(of: loser.outputID) == 0,
                "an unadmitted speaker shares stream 0 — it streams flat, it does not get a stream")
        #expect(!engine.rebindCalls.contains { $0.0 == loser.outputID },
                "no engine op may be issued for a speaker that could not be admitted")
        #expect(backend.devices.first { $0.id == loser.id }?.eq == eq,
                "the stored values survive the bypass — only the streaming is flat")

        // Deselecting it releases the shared stream 0 with everything else, so
        // the sentence has to go with it: a speaker nobody selected is not
        // being denied anything.
        backend.setOutputSet(selected.subtracting([loser.id]))
        await pollUntil { backend.devices.first { $0.id == loser.id }?.eqBypassReason == nil }
        #expect(backend.devices.first { $0.id == loser.id }?.eqBypassReason == nil,
                "a deselected speaker must not keep saying its tone is being refused")
    }

    /// A departed speaker's stream has to leave the plan, or the delivery thread
    /// keeps copying and filtering a buffer no output is bound to.
    /// `setOutputSet`'s own reconcile cannot see it: that runs while the teardown
    /// is still in flight, with the device still in the streaming set.
    @Test func aDepartureTakesTheDevicesStreamOutOfThePlan() async throws {
        let (backend, engine, discovery) = makeBackend()
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start()
        defer { backend.stop() }
        await waitUntilStarted(engine)

        let departing = ap2Device(id: "AA:BB:CC:DD:EE:01", name: "Leaving")
        let staying = ap2Device(id: "AA:BB:CC:DD:EE:02", name: "Staying")
        for device in [departing, staying] {
            _ = await collect(from: backend) { events in
                events.contains {
                    if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false }
                }
            } after: { discovery.fire(.appeared(device)) }
        }
        backend.setOutputSet([departing.id, staying.id])
        await pollUntil {
            [departing, staying].allSatisfy {
                (engine.liveStream(of: $0.outputID) ?? 0) >= SpyEngine.wholeSystemStreamIDBase
            }
        }
        backend.setEQ(DeviceEQ(bassDB: 3), for: departing.id, commit: true)
        let departingStream = try #require(engine.liveStream(of: departing.outputID))
        await pollUntil {
            capture.eqPlans.last?.streams.contains { $0.streamID == departingStream } == true
        }

        backend.setOutputSet([staying.id])

        await pollUntil {
            capture.eqPlans.last?.streams.contains { $0.streamID == departingStream } == false
        }
        #expect(capture.eqPlans.last?.streams.contains { $0.streamID == departingStream } == false,
                "a departed device's stream must not stay in the plan")

        // And the deselect really RELEASED the stream: ids are never reused, so
        // re-selecting the same speaker has to home it somewhere new.
        backend.setOutputSet([departing.id, staying.id])
        await pollUntil {
            (engine.liveStream(of: departing.outputID) ?? 0) >= SpyEngine.wholeSystemStreamIDBase
        }
        #expect(engine.liveStream(of: departing.outputID) != departingStream,
                "a deselect frees the home, so the reselect allocates a fresh stream")
    }

    /// A deselect landing INSIDE a connect's negotiation must NOT take the
    /// stream that connect already read. The add lands afterwards and inserts
    /// the device into the streaming set; with its home gone the plan carries no
    /// stream for it at all, and the converge — settled at `want == isOn` — never
    /// runs again to notice. The row says connected and the speaker is fed
    /// nothing but idle fill.
    @Test func aDeselectDuringAnInFlightConnectKeepsTheStream() async throws {
        let (backend, engine, discovery) = makeBackend()
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        let device = ap2Device(id: "AA:BB:CC:DD:EE:73", name: "Slow Negotiator")
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)
        _ = await collect(from: backend) { events in
            events.contains {
                if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false }
            }
        } after: { discovery.fire(.appeared(device)) }

        // Hold the add open where a real receiver spends its ~2 s negotiating.
        let addHold = HoldPoint()
        engine.onAddOutputHold = { id, _ in
            if id == device.outputID { await addHold.hold() }
        }

        backend.setOutputSet([device.id])
        await pollUntil { addHold.entered }
        let home = try #require(
            engine.wholeSystemAddCalls.first { $0.0 == device.outputID }?.1)

        // The user toggles the speaker off and straight back on while the
        // receiver is still negotiating.
        backend.setOutputSet([])
        backend.setOutputSet([device.id])
        addHold.open()

        await pollUntil { engine.liveStream(of: device.outputID) == home }
        #expect(engine.liveStream(of: device.outputID) == home,
                "the engine bound the stream the converge read — nothing may move it")
        await pollUntil {
            capture.eqPlans.last?.streams.contains { $0.streamID == home } == true
        }
        #expect(capture.eqPlans.last?.streams.contains { $0.streamID == home } == true,
                "a connected row whose stream the plan does not carry is a speaker fed nothing")
    }

    /// A speaker deselected while it has NO live session must still give its
    /// stream back. A connect the receiver refused reaches no teardown, so
    /// without a release on the deselect edge the home stays allocated: it keeps
    /// counting against the budget, and the reselect lands straight back on the
    /// same stream — the shape that would pin an over-budget speaker to the flat
    /// stream 0 for the rest of the session.
    @Test func aDeselectWithNoLiveSessionStillReleasesTheStream() async throws {
        let (backend, engine, discovery) = makeBackend()
        backend.captureCoordinator = FakeCapture()
        let device = ap2Device(id: "AA:BB:CC:DD:EE:72", name: "Refusing Speaker")
        engine.addFailures = [device.outputID.rawValue]
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)
        _ = await collect(from: backend) { events in
            events.contains {
                if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false }
            }
        } after: { discovery.fire(.appeared(device)) }

        // The connect takes a home stream and THEN the receiver refuses it.
        backend.setOutputSet([device.id])
        await pollUntil { engine.wholeSystemAddCalls.contains { $0.0 == device.outputID } }
        let refused = try #require(
            engine.wholeSystemAddCalls.first { $0.0 == device.outputID }?.1)
        #expect(refused >= SpyEngine.wholeSystemStreamIDBase,
                "precondition: the refused connect had already taken a stream of its own")
        await pollUntil { backend.devices.first { $0.id == device.id }?.isAvailable == false }

        backend.setOutputSet([])
        engine.addFailures = []
        backend.setOutputSet([device.id])
        await pollUntil {
            (engine.liveStream(of: device.outputID) ?? 0) >= SpyEngine.wholeSystemStreamIDBase
        }
        #expect((engine.liveStream(of: device.outputID) ?? 0) > refused,
                "ids are monotonic, so anything but a HIGHER stream means the deselect never released it")
    }

    /// The same release when the deselect lands while the refused connect
    /// still holds its converge slot. `setOutputSet` has to leave the stream
    /// alone then, so the slot's release gives it back. Drop that release
    /// (`streamReleaseOnSettle`) and the retry lands on the refused stream.
    /// Under load the test above landed its deselect in this window by chance.
    @Test func aDeselectWhileTheRefusedConnectIsInFlightStillReleasesTheStream() async throws {
        let (backend, engine, discovery) = makeBackend()
        backend.captureCoordinator = FakeCapture()
        let device = ap2Device(id: "AA:BB:CC:DD:EE:6E", name: "Refusing Mid-Connect")
        engine.addFailures = [device.outputID.rawValue]
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)
        _ = await collect(from: backend) { events in
            events.contains {
                if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false }
            }
        } after: { discovery.fire(.appeared(device)) }
        let addHold = HoldPoint()
        engine.onAddOutputHold = { id, _ in
            if id == device.outputID { await addHold.hold() }
        }

        backend.setOutputSet([device.id])
        await pollUntil { addHold.entered }
        let refused = try #require(
            engine.wholeSystemAddCalls.first { $0.0 == device.outputID }?.1)

        // Off and back on while the connect is still negotiating, then the
        // receiver refuses it.
        backend.setOutputSet([])
        backend.setOutputSet([device.id])
        addHold.open()
        await pollUntil { backend.devices.first { $0.id == device.id }?.isAvailable == false }

        engine.addFailures = []
        backend.retryOutput(device.id)
        await pollUntil {
            (engine.liveStream(of: device.outputID) ?? 0) >= SpyEngine.wholeSystemStreamIDBase
        }
        #expect((engine.liveStream(of: device.outputID) ?? 0) > refused,
                "the deselect released the refused stream, so the retry takes a fresh one")
    }

    /// The same deferred release when sleep, not the slot's own release, frees
    /// the slot: a rebind recovery holds it through its backoff, the session
    /// dies under it, the user deselects. Sleep frees rebind-held slots
    /// directly, so drop the release there and the reselect after wake lands
    /// back on the old stream.
    @Test func aDeselectWaitingOnARebindSlotStillReleasesTheStreamAcrossSleep() async throws {
        let retries = ManualDelayClock()
        let (backend, engine, discovery) = makeBackend(delayClock: retries.clock)
        let capture = FakeCapture()
        let device = ap2Device(id: "AA:BB:CC:DD:EE:6D", name: "Sleep-Release Speaker")
        await startSelectAndStream(backend, engine, discovery, capture, device)
        defer { backend.stop() }
        let home = try #require(engine.liveStream(of: device.outputID))

        // Recovery attempt 1 is refused; its retry waits out the backoff,
        // holding the device's converge slot.
        engine.flushFailures = [device.outputID.rawValue]
        engine.addFailures = [device.outputID.rawValue]
        capture.fireDeviceRateRebuild()
        await pollUntil { backend.test_hasPendingRebindRecovery(deviceID: device.id) }

        // The session dies out of band, then the user deselects.
        engine.pushState(device.outputID, .failed)
        await pollUntil { backend.devices.first { $0.id == device.id }?.isAvailable == false }
        backend.setOutputSet([])

        backend.handleSystemWillSleep()
        backend.handleSystemDidWake()
        engine.addFailures = []
        backend.setOutputSet([device.id])
        await pollUntil {
            (engine.liveStream(of: device.outputID) ?? 0) >= SpyEngine.wholeSystemStreamIDBase
        }
        #expect((engine.liveStream(of: device.outputID) ?? 0) > home,
                "the deselect released the old stream, so the reselect takes a fresh one")
    }

    /// A session that dies under a speaker the user still wants keeps its home
    /// stream. The engine can re-establish that session itself, out of band and
    /// on the stream id it still holds, so dropping the home on `.failed` leaves
    /// the plan carrying no entry for the stream the speaker is actually on —
    /// audibly, a speaker that comes back silent and stays that way.
    @Test func aFailureUnderADesiredSpeakerKeepsItsStream() async throws {
        let (backend, engine, discovery) = makeBackend()
        let capture = FakeCapture()
        let device = ap2Device(id: "AA:BB:CC:DD:EE:71", name: "Dropped Tone")
        await startSelectAndStream(backend, engine, discovery, capture, device)
        defer { backend.stop() }

        backend.setEQ(DeviceEQ(bassDB: 4), for: device.id, commit: true)
        let home = try #require(engine.liveStream(of: device.outputID))
        try #require(home >= SpyEngine.wholeSystemStreamIDBase,
                     "precondition: the speaker owns a stream of its own")
        await pollUntil {
            capture.eqPlans.last?.streams.contains { $0.streamID == home } == true
        }
        let rebindsBeforeFailure = engine.rebindCalls.count

        // The session dies out of band — the user never deselected, so the
        // speaker is still desired.
        engine.pushState(device.outputID, .failed)
        await pollUntil { backend.devices.first { $0.id == device.id }?.isAvailable == false }

        // The engine recovers it itself: this never passes through
        // `convergeDevice`, so nothing re-reads or re-binds the stream.
        engine.pushState(device.outputID, .connected)
        await pollUntil { backend.devices.first { $0.id == device.id }?.isAvailable == true }

        await pollUntil {
            capture.eqPlans.last?.streams.contains { $0.streamID == home } == true
        }
        #expect(capture.eqPlans.last?.streams
            .contains { $0.streamID == home && $0.processor != nil } == true,
            "the recovered speaker must be back in the plan on the SAME stream, still shaped")
        #expect(engine.rebindCalls.count == rebindsBeforeFailure,
                "an out-of-band recovery must cost no engine op of ours")
    }

    /// A slider drag on ONE device must be inaudible on every other stream. Each
    /// frame republishes the plan, and a rebuilt `EQProcessor` starts with empty
    /// IIR delay memory — a step discontinuity, i.e. a tick out of a speaker
    /// nobody touched. Unchanged stages therefore keep the very same instance.
    @Test func aScrubOnOneDeviceKeepsEveryOtherStreamsProcessorInstance() async throws {
        let (backend, engine, discovery) = makeBackend()
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start()
        defer { backend.stop() }
        await waitUntilStarted(engine)

        let scrubbed = ap2Device(id: "AA:BB:CC:DD:EE:01", name: "Scrubbed")
        let untouched = ap2Device(id: "AA:BB:CC:DD:EE:02", name: "Untouched")
        for device in [scrubbed, untouched] {
            _ = await collect(from: backend) { events in
                events.contains {
                    if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false }
                }
            } after: { discovery.fire(.appeared(device)) }
        }
        backend.setOutputSet([scrubbed.id, untouched.id])
        await pollUntil {
            [scrubbed, untouched].allSatisfy { engine.liveStream(of: $0.outputID) != nil }
        }

        // Each speaker already owns a stream; these give the two of them
        // different coefficients so a leak between stages would be visible.
        backend.setEQ(DeviceEQ(bassDB: 3), for: scrubbed.id, commit: true)
        backend.setEQ(DeviceEQ(trebleDB: -3), for: untouched.id, commit: true)
        await pollUntil {
            [scrubbed, untouched].allSatisfy {
                (engine.liveStream(of: $0.outputID) ?? 0) >= SpyEngine.wholeSystemStreamIDBase
            }
        }
        let otherStream = try #require(engine.liveStream(of: untouched.outputID))
        await pollUntil {
            capture.eqPlans.last?.streams
                .contains { $0.streamID == otherStream && $0.processor != nil } == true
        }
        let before = try #require(
            capture.eqPlans.last?.streams.first { $0.streamID == otherStream }?.processor)
        let publishedPlans = capture.eqPlans.count

        backend.setEQ(DeviceEQ(bassDB: 4), for: scrubbed.id, commit: false)
        await pollUntil { capture.eqPlans.count > publishedPlans }
        #expect(capture.eqPlans.count > publishedPlans, "the scrub must still reach the audio")

        let after = capture.eqPlans.last?.streams.first { $0.streamID == otherStream }?.processor
        #expect(after === before,
                "an untouched stream must keep its processor — a new one loses its filter memory")
    }

    /// And the SCRUBBED device keeps its own instance too. Its value genuinely
    /// changed, so the old code handed it a NEW `EQProcessor` on every drag
    /// frame — zeroing that stage's IIR delay memory dozens of times a second,
    /// which the owner heard as a crackle running the length of the drag. The
    /// stage is retargeted in place instead, so the instance is stable.
    @Test func aScrubOnTheEditedDeviceKeepsItsOwnProcessorInstance() async throws {
        let (backend, engine, discovery) = makeBackend()
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start()
        defer { backend.stop() }
        await waitUntilStarted(engine)

        let scrubbed = ap2Device(id: "AA:BB:CC:DD:EE:01", name: "Scrubbed")
        let untouched = ap2Device(id: "AA:BB:CC:DD:EE:02", name: "Untouched")
        for device in [scrubbed, untouched] {
            _ = await collect(from: backend) { events in
                events.contains {
                    if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false }
                }
            } after: { discovery.fire(.appeared(device)) }
        }
        backend.setOutputSet([scrubbed.id, untouched.id])
        await pollUntil {
            [scrubbed, untouched].allSatisfy { engine.liveStream(of: $0.outputID) != nil }
        }

        // Each speaker already owns a stream; these give the two of them
        // different coefficients so a leak between stages would be visible.
        backend.setEQ(DeviceEQ(bassDB: 3), for: scrubbed.id, commit: true)
        backend.setEQ(DeviceEQ(trebleDB: -3), for: untouched.id, commit: true)
        await pollUntil {
            [scrubbed, untouched].allSatisfy {
                (engine.liveStream(of: $0.outputID) ?? 0) >= SpyEngine.wholeSystemStreamIDBase
            }
        }
        let ownStream = try #require(engine.liveStream(of: scrubbed.outputID))
        await pollUntil {
            capture.eqPlans.last?.streams
                .contains { $0.streamID == ownStream && $0.processor != nil } == true
        }
        let before = try #require(
            capture.eqPlans.last?.streams.first { $0.streamID == ownStream }?.processor)
        let publishedPlans = capture.eqPlans.count

        backend.setEQ(DeviceEQ(bassDB: 4), for: scrubbed.id, commit: false)
        await pollUntil { capture.eqPlans.count > publishedPlans }
        #expect(capture.eqPlans.count > publishedPlans, "the scrub must still reach the audio")

        let after = capture.eqPlans.last?.streams.first { $0.streamID == ownStream }?.processor
        #expect(after === before,
                "the edited stage must be retargeted, not rebuilt — a new instance crackles")
    }

    /// A scrub on a device that ISN'T in the EQ domain publishes nothing at all.
    /// Nothing it could change is audible, so the value is simply remembered for
    /// the commit — where the old code ran a FULL topology recompute per drag
    /// frame, rebuilding every live stream's processor each time.
    @Test func anUncommittedEditOnANonStreamingDevicePublishesNoPlan() async {
        let (backend, engine, discovery) = makeBackend()
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start()
        defer { backend.stop() }
        await waitUntilStarted(engine)

        // Discovered but never selected: no session, so no EQ stream to change.
        let device = ap2Device()
        _ = await collect(from: backend) { events in
            events.contains {
                if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false }
            }
        } after: { discovery.fire(.appeared(device)) }

        let publishedPlans = capture.eqPlans.count
        for value in 1...5 {
            backend.setEQ(DeviceEQ(bassDB: Double(value)), for: device.id, commit: false)
        }
        await pollUntil { backend.devices.first { $0.id == device.id }?.eq.bassDB == 5 }

        #expect(backend.devices.first { $0.id == device.id }?.eq.bassDB == 5,
                "the scrub is still remembered — the commit is what will apply it")
        #expect(capture.eqPlans.count == publishedPlans,
                "nothing about this device is audible, so no plan may be published")
    }

    /// Per-app routing takes a device's session out of the whole-system EQ domain
    /// entirely, so its stored tone is not being applied — and the row must say so
    /// with its OWN reason, not the budget's. Dropping the route gives it back.
    @Test func perAppRoutingBypassesTheStoredEQAndUnroutingRestoresIt() async {
        let (backend, engine, discovery) = makeBackend(
            injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo.player"]))
        defer { backend.stop() }
        let device = ap2Device()
        await startAndDiscover(backend, engine, discovery, device)

        let eq = DeviceEQ(bassDB: 5)
        backend.setEQ(eq, for: device.id, commit: true)
        backend.updateAppRoutes([route("com.foo.player", name: "Foo", toDevice: device.id)])
        await pollUntil {
            backend.devices.first { $0.id == device.id }?.eqBypassReason == .perAppRouting
        }
        #expect(backend.devices.first { $0.id == device.id }?.eqBypassReason == .perAppRouting,
                "a per-app-claimed device's stored tone is not being applied, and must say why")

        backend.updateAppRoutes([])
        await pollUntil {
            backend.devices.first { $0.id == device.id }?.eqBypassReason == nil
        }
        #expect(backend.devices.first { $0.id == device.id }?.eqBypassReason == nil,
                "giving the device back to the whole-system domain clears the bypass")
        #expect(backend.devices.first { $0.id == device.id }?.eq == eq,
                "the stored values survive the whole round trip")
    }

    /// Close the lid, open it again: the speaker must come back SHAPED, on the
    /// very stream it slept on. Sleep tears every engine session down while
    /// keeping the selection intent, so the wake re-add is a fresh session — and
    /// it has to land on the same stream the plan is still shaped for, with no
    /// second engine op to move it there.
    @Test func aSleepWakeCycleReAddsTheSpeakerOntoItsOwnStreamWithoutARebind() async throws {
        let (backend, engine, discovery) = makeBackend()
        let capture = FakeCapture()
        let device = ap2Device(id: "AA:BB:CC:DD:EE:70", name: "Sleepy Tone")
        await startSelectAndStream(backend, engine, discovery, capture, device)
        defer { backend.stop() }

        backend.setEQ(DeviceEQ(bassDB: 4), for: device.id, commit: true)
        let beforeSleep = try #require(engine.liveStream(of: device.outputID))
        try #require(beforeSleep >= SpyEngine.wholeSystemStreamIDBase,
                     "precondition: the speaker owns a stream of its own")
        let rebindsBeforeSleep = engine.rebindCalls.count

        backend.handleSystemWillSleep()
        await pollUntil { engine.liveStream(of: device.outputID) == nil }
        try #require(engine.liveStream(of: device.outputID) == nil,
                     "precondition: sleep really tore the session down")

        backend.handleSystemDidWake()
        await pollUntil { engine.liveStream(of: device.outputID) != nil }
        #expect(engine.liveStream(of: device.outputID) == beforeSleep,
                "the wake re-add must land on the stream the speaker slept on, shaped from the first buffer")
        #expect(engine.rebindCalls.count == rebindsBeforeSleep,
                "no second engine op: a rebind after the re-add is the gap this design removed")

        await pollUntil {
            capture.eqPlans.last?.streams.contains { $0.streamID == beforeSleep } == true
        }
        #expect(capture.eqPlans.last?.streams
            .contains { $0.streamID == beforeSleep && $0.processor != nil } == true,
            "the plan the coordinator is running must carry the stream the output is bound to")
    }

}

extension SerializedSharedState {

/// The ``NativeBackendTests`` cases that must never run alongside another test,
/// nested here so the `.serialized` parent (`SerializedSharedStateSuite.swift`)
/// mutually excludes them from each other AND from every other suite under it.
///
/// THREE kinds qualify, and nothing else does:
///  - **`Telemetry._installTestSink` users** (17 of them). The sink is one
///    process-global slot: a second test's `_installTestSink(nil)` teardown tears
///    this one's sink out mid-run, and each reads back a mixture of both tests'
///    lines. That is the hazard the parent suite exists for.
///  - **The two that let `NativeBackend` build its DEFAULT `aggregateControl`**
///    (`wholeSystemFlushReanchorRunsWithoutThePTPTakeoverGate`,
///    `wholeSystemTeardownFallbackIsStillRefusedWithoutAClock`). A real
///    `CoreAudioAggregateDeviceControl` adopts/creates/sweeps ONE macOS-wide
///    aggregate device keyed on a fixed UID, so `start()`/`stop()` in two
///    concurrent tests would fight over the same system object. Every other
///    construction in this file injects `NoOpAggregateControl`; until these two
///    do the same they are not parallel-safe.
///  - **`StoreRecovery.onWriteFailure` installers.** That handler is one
///    process-global slot too, with the same hazard: a second test's `nil`
///    teardown removes this one's handler mid-run, and each reads back a
///    mixture of both tests' store failures.
///
/// Everything else asserts only on doubles it created itself, so it stays parallel
/// — those ~183 tests were the bulk of this serialized chain's wall-clock cost.
/// Being over-inclusive here is not free: everything under the parent runs
/// strictly one at a time.
///
/// NOTE for the inner loop: `--filter NativeBackendTests` reaches this suite
/// too — it matches all three suites nested here: `NativeBackendGlobalStateTests`,
/// `SerializedSharedState`, and `NativeBackendTests` itself, 254 tests total.
@Suite struct NativeBackendGlobalStateTests {

    private let isolation = TestIsolation(owner: "NativeBackendGlobalStateTests")

    /// A corrupt tone store must REPORT its failed load. `DeviceEQStore.load()`
    /// quarantines the bad file and throws; `init` swallowed that throw, so every
    /// stored EQ silently reset to flat with nothing said. Putting the `try?`
    /// back at the `eqStore?.load()` site in `NativeBackend.init` turns this red.
    @Test func aCorruptEQStoreReportsTheFailedLoad() throws {
        let directory = isolation.scratchDir
        try Data("not json".utf8).write(to: directory.appendingPathComponent("device-eq.json"))

        let failures = StoreFailureBox()
        StoreRecovery.onWriteFailure = { failures.append($0) }
        defer { StoreRecovery.onWriteFailure = nil }

        // The failure happens in `init` — no `start()` needed.
        _ = makeBackend(eqStore: DeviceEQStore(directory: directory))

        #expect(!failures.snapshot().isEmpty,
                "a corrupt tone store must report its failed load — it silently resets every stored EQ to flat")
    }

    /// A synced-local sink that refuses to start must be REPORTED: "play
    /// everywhere" then leaves the Mac itself silent while the speakers play,
    /// and the start was a bare `try?` that said nothing anywhere. Putting that
    /// `try?` back in `applySyncedLocalSinkTransition` turns this red.
    @Test func aSyncedLocalSinkThatRefusesToStartIsReported() async {
        struct SinkRefusedToStart: Error {}
        let settle = ManualDelayClock()
        let (backend, engine, discovery, _, sink, _) = makeSyncedLocalBackend(
            macSelectedByDefault: true, delayClock: settle.queueHoppingClock)
        defer { backend.stop() }
        sink.startError = SinkRefusedToStart()

        let box = TelemetryLineBox()
        Telemetry._installTestSink { box.append($0) }
        defer { Telemetry._installTestSink(nil) }

        let device = ap2Device(id: "AA:BB:CC:DD:EE:91", name: "Silent Mac Partner")
        await startAndDiscover(backend, engine, discovery, device)
        backend.setOutputSet([device.id])   // Mac + 1 AirPlay -> the sink starts and throws
        settle.fireAll()                    // the settle window elapses

        func failedLines() -> [String] {
            box.snapshot().filter { $0.contains("\"evt\":\"local_playback:start_failed\"") }
        }
        await pollUntil { !failedLines().isEmpty }
        #expect(!failedLines().isEmpty,
                "a synced-local sink that will not start must be reported — otherwise the Mac goes silent in a play-everywhere selection with nothing logged")
    }

    /// Turns red if the per-app branch of the engine-state `.failed` handler stops reporting `airplay:session_failed`.
    @Test func aPerAppSessionFailingOutOfBandIsReported() async {
        let (backend, engine, discovery) = makeBackend(
            injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo"]))
        defer { backend.stop() }
        let box = TelemetryLineBox()
        Telemetry._installTestSink { box.append($0) }
        defer { Telemetry._installTestSink(nil) }

        let device = ap2Device(id: "AA:BB:CC:DD:EE:D1", name: "Reported Drop")
        await startAndDiscover(backend, engine, discovery, device)
        func state() -> ConnectionState? { backend.devices.first { $0.id == device.id }?.connectionState }
        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])
        await pollUntil { state() == .connected }
        engine.pushState(device.outputID, .failed)

        func lines() -> [String] {
            box.snapshot().filter {
                $0.contains("\"evt\":\"airplay:session_failed\"") && $0.contains("\"level\":\"error\"")
            }
        }
        await pollUntil { !lines().isEmpty }
        let line = lines().first ?? ""
        #expect(line.contains("\"cause\":\"droppedMidStream\""))
        #expect(line.contains("\"device\":\"\(device.id)\""))
    }

    /// Turns red if `handleBindFailure` goes back to `Telemetry.log("bind_failed")` instead of `Telemetry.fail`.
    @Test func aPerAppBindThatThrowsIsReportedAsConnectFailed() async {
        let (backend, engine, discovery) = makeBackend(
            injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo"]))
        defer { backend.stop() }
        let box = TelemetryLineBox()
        Telemetry._installTestSink { box.append($0) }
        defer { Telemetry._installTestSink(nil) }

        let device = ap2Device(id: "AA:BB:CC:DD:EE:D2", name: "Reported Refusal")
        await startAndDiscover(backend, engine, discovery, device)
        engine.addFailures = [device.outputID.rawValue]
        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])

        func lines() -> [String] {
            box.snapshot().filter {
                $0.contains("\"evt\":\"airplay:connect_failed\"") && $0.contains("\"level\":\"error\"")
            }
        }
        await pollUntil { !lines().isEmpty }
        let line = lines().first ?? ""
        #expect(line.contains("\"op\":\"bind\""))
        #expect(line.contains("\"cause\":\"unknown\""))
        #expect(line.contains("\"reason\":\"sessionFailed\""), "the engine case name rides along as `reason`")
        #expect(!box.snapshot().contains { $0.contains("\"evt\":\"bind_failed\"") })
    }

    /// Selecting a device (the gate's false->true edge) must re-arm the poll —
    /// and the poll's own immediate synchronous call (inside
    /// `startSchedulingSnapshotPolling()`) must actually log `send_sched`,
    /// proving this isn't just bookkeeping with no observable effect.
    @Test func wholeSystemCaptureStartArmsSchedulingPollAndLogsSendSched() async {
        let (backend, engine, discovery) = makeBackend()
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        // At launch (no device selected yet), `captureRunning` is false, so
        // the poll must NOT be armed — the exact dead shape the investigation
        // found; still correct after the fix, since it's the RE-arm on later
        // selection that was missing, not this launch-time no-op.
        #expect(!backend.test_hasPendingSchedulingPoll(), "the poll must not arm before any device is ever selected")

        let box = TelemetryLineBox()
        Telemetry._installTestSink { box.append($0) }
        defer { Telemetry._installTestSink(nil) }

        let device = ap2Device(id: "AA:BB:CC:DD:EE:A1", name: "Scheduling Speaker")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false } }
        } after: { discovery.fire(.appeared(device)) }

        backend.setOutputSet([device.id])
        await pollUntil { capture.isCapturing }
        await pollUntil { backend.test_hasPendingSchedulingPoll() }
        #expect(backend.test_hasPendingSchedulingPoll(), "selecting a device (captureRunning false->true) must re-arm the scheduling poll")

        func sendSchedLines() -> [String] { box.snapshot().filter { $0.contains("\"evt\":\"send_sched\"") } }
        await pollUntil { !sendSchedLines().isEmpty }
        #expect(!sendSchedLines().isEmpty, "arming the poll must immediately log send_sched at least once — this event had never fired in production")
    }

    /// A `stream_health` row must name the speakers the stream actually serves.
    /// Under one-stream-per-speaker a whole-system speaker has no entry in
    /// `streamBindings` (the per-app map), so the row for its own home stream
    /// used to name nobody, and the live log could not say which speaker a
    /// stream belonged to — an hour of the 2026-09-15 EQ investigation went on
    /// inferring it from peak levels. Reverting `devices` to `streamBindings`
    /// alone turns this red.
    @Test func streamHealthNamesTheSpeakerOnItsOwnWholeSystemStream() async throws {
        let (backend, engine, discovery) = makeBackend()
        let capture = FakeCapture()
        let device = ap2Device(id: "AA:BB:CC:DD:EE:A7", name: "Health Named Speaker")
        await startSelectAndStream(backend, engine, discovery, capture, device)
        defer { backend.stop() }

        backend.setEQ(DeviceEQ(bassDB: 6), for: device.id, commit: true)
        await pollUntil { backend.devices.first { $0.id == device.id }?.eq.bassDB == 6 }
        let home = try #require(engine.liveStream(of: device.outputID))
        try #require(home >= SpyEngine.wholeSystemStreamIDBase,
                     "precondition: the speaker owns a whole-system stream of its own")

        let box = TelemetryLineBox()
        Telemetry._installTestSink { box.append($0) }
        defer { Telemetry._installTestSink(nil) }
        backend.test_pollSchedulingSnapshotNow()

        func homeRows() -> [String] {
            box.snapshot().filter {
                $0.contains("\"evt\":\"stream_health\"") && $0.contains("\"stream\":\"\(home)\"")
            }
        }
        await pollUntil { !homeRows().isEmpty }
        let row = try #require(homeRows().last)
        #expect(row.contains("\"devices\":\"\(device.id)\""),
                "the row for a speaker's own whole-system stream must name that speaker")
    }

    /// `stream_health` reports the streams the app still assigns, not every
    /// stream the engine's level tracker remembers: the tracker never forgets an
    /// id, so a removed speaker's stream logged every 5 s with no devices and
    /// frozen writes (live 2026-10-07).
    /// The first expectation goes red if the loop logs every row the engine
    /// reports. The second goes red if the skip keys on `added` instead of the
    /// stream assignment, because a speaker whose session died while still
    /// selected is out of `added` until it reconnects. The third goes red if
    /// the `devices` field is filtered on `added` again.
    @Test func streamHealthSkipsARetiredStreamButKeepsOneStillAssigned() async throws {
        let (backend, engine, discovery) = makeBackend(watchdogScheduler: ManualWatchdogScheduler())
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start()
        defer { backend.stop() }
        await waitUntilStarted(engine)

        let retired = ap2Device(id: "AA:BB:CC:DD:EE:A8", name: "Health Retired Speaker")
        let kept = ap2Device(id: "AA:BB:CC:DD:EE:A9", name: "Health Kept Speaker")
        for device in [retired, kept] {
            _ = await collect(from: backend) { events in
                events.contains {
                    if case .deviceAdded(let d) = $0 { return d.id == device.id } else { return false }
                }
            } after: { discovery.fire(.appeared(device)) }
        }

        backend.setOutputSet([retired.id])
        await pollUntil { (engine.liveStream(of: retired.outputID) ?? 0) >= SpyEngine.wholeSystemStreamIDBase }
        let retiredHome = try #require(engine.liveStream(of: retired.outputID))
        backend.setOutputSet([retired.id, kept.id])
        await pollUntil { (engine.liveStream(of: kept.outputID) ?? 0) >= SpyEngine.wholeSystemStreamIDBase }
        let keptHome = try #require(engine.liveStream(of: kept.outputID))
        // Rows are logged in id order and the telemetry queue is FIFO, so once
        // keptHome's row arrives a wrongly logged retiredHome row is already in the box.
        try #require(retiredHome < keptHome, "precondition: the retired stream's row is logged first")

        await pollUntil { capture.eqPlans.last?.streams.contains { $0.streamID == retiredHome } == true }
        backend.setOutputSet([kept.id])
        await pollUntil { capture.eqPlans.last?.streams.contains { $0.streamID == retiredHome } == false }

        engine.pushState(kept.outputID, .failed)
        await pollUntil { backend.devices.first { $0.id == kept.id }?.isAvailable == false }

        let box = TelemetryLineBox()
        Telemetry._installTestSink { box.append($0) }
        defer { Telemetry._installTestSink(nil) }
        backend.test_pollSchedulingSnapshotNow()

        // The sink is process-wide and every SpyEngine numbers streams from the
        // same base, so a parallel test's row can carry this stream id; keep
        // only rows naming no speaker or one of this test's.
        func ours(_ line: String) -> Bool {
            guard let start = line.range(of: "\"devices\":\"") else { return true }
            let devices = line[start.upperBound...].prefix { $0 != "\"" }
            return devices.isEmpty || [retired.id, kept.id].contains { devices.contains($0) }
        }
        func rows(_ id: UInt32) -> [String] {
            box.snapshot().filter {
                $0.contains("\"evt\":\"stream_health\"") && $0.contains("\"stream\":\"\(id)\"") && ours($0)
            }
        }
        await pollUntil { !rows(keptHome).isEmpty }
        #expect(rows(retiredHome).isEmpty, "a deselected speaker's stream must not be logged again")
        #expect(!rows(keptHome).isEmpty, "a speaker still selected keeps its stream's line while its session is down")
        #expect(rows(keptHome).first?.contains(kept.id) == true, "the stalled stream names the speaker it belongs to")
    }

    /// Selecting a SECOND device while already capturing (captureRunning
    /// stays true->true) must NOT re-arm the poll a second time —
    /// `reconcileCaptureGate`'s own `want != captureRunning` guard must
    /// short-circuit before reaching the new arm/cancel code, so the poll arms
    /// once per capture-start episode, not once per device added while already
    /// streaming (which would double the `send_sched` log rate every time a
    /// second speaker joins an already-playing session).
    ///
    /// Asserted on the backend's own log count rather than on the emitted
    /// `send_sched` lines: the telemetry sink is process-global and the event
    /// carries no backend identity, so a still-polling backend left over from
    /// any other test in the process lands extra lines in the counting window.
    /// Note the poll can ARM twice here — a re-arm that finds capture already
    /// stopped logs nothing — so arming is not the observable this guards.
    @Test func wholeSystemCaptureSelectingSecondDeviceDoesNotDoubleArmSchedulingPoll() async {
        let (backend, engine, discovery) = makeBackend()
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        backend.start(); defer { backend.stop() }
        await waitUntilStarted(engine)

        let deviceA = ap2Device(id: "AA:BB:CC:DD:EE:A4", name: "First Poll Speaker")
        let deviceB = ap2Device(id: "AA:BB:CC:DD:EE:A5", name: "Second Poll Speaker")
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == deviceA.id } else { return false } }
        } after: { discovery.fire(.appeared(deviceA)) }
        _ = await collect(from: backend) { events in
            events.contains { if case .deviceAdded(let d) = $0 { return d.id == deviceB.id } else { return false } }
        } after: { discovery.fire(.appeared(deviceB)) }

        backend.setOutputSet([deviceA.id])
        await pollUntil { capture.isCapturing }
        await pollUntil { backend.test_schedulingPollLogCount() == 1 }

        // Adding a second already-streaming device: captureRunning stays
        // true->true, so `reconcileCaptureGate`'s own guard must return before
        // ever reaching the arm/cancel code — no second arm.
        backend.setOutputSet([deviceA.id, deviceB.id])
        await pollUntil { engine.addedIDs.count == 2 }
        #expect(backend.test_schedulingPollLogCount() == 1, "selecting an additional device while already capturing must not double the scheduling-poll log rate")
    }

    // MARK: Write-cadence drift sampling (T-ENG-CADENCE-1, whole-system-
    // dropout investigation) — `AirPlayEngine.writeCadenceSnapshot()` was
    // previously referenced nowhere in `AudioutCore`. `sampleWriteCadenceIfDue()`
    // wires it in on the per-app mixer's write path (`onMixedBuffer`), same
    // throttled/delta-gated shape as the sibling `sampleWriteBacklogIfDue()`.

    /// The delta-gate's core property: an unchanging (healthy) cadence
    /// snapshot must never log `write_cadence_drift`, no matter how much real
    /// per-buffer traffic flows through the sampler's trigger — this is NOT
    /// "we never got around to sampling", it holds whether or not the
    /// sample interval was crossed, since an unchanged snapshot reads equal to
    /// the zero-initialized last-reported baseline either way. Then, scripting
    /// the engine to report genuine degradation and pushing enough buffers to
    /// cross the sample interval proves the sampler is actually wired up and
    /// CAN log when there is something worth logging.
    @Test func writeCadenceDriftStaysSilentWhileHealthyThenLogsOnDegradation() async {
        let registry = TapRegistry()
        let perAppCapture = registeringPerAppCapture(muteBehavior: .mutedWhenTapped, bundleIDs: ["com.cadence"], into: registry)
        let (backend, engine, discovery) = makeBackend(injectedPerAppCapture: perAppCapture)
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:A6", name: "Cadence Speaker")
        await startAndDiscover(backend, engine, discovery, device)

        backend.updateAppRoutes([route("com.cadence", name: "Cadence App", toDevice: device.id)])
        await pollUntil { engine.streamAddCalls.contains { $0.0 == device.outputID } }
        await pollUntil {
            if case .capturing = perAppCapture.state(for: "com.cadence") { return true }; return false
        }
        guard let tap = registry.tap(for: "com.cadence") else {
            Issue.record("the routed app's per-app tap must have registered")
            return
        }

        let box = TelemetryLineBox()
        Telemetry._installTestSink { box.append($0) }
        defer { Telemetry._installTestSink(nil) }
        func driftLines() -> [String] { box.snapshot().filter { $0.contains("\"evt\":\"write_cadence_drift\"") } }

        // Healthy (the spy's zeroed default `writeCadenceSnapshot()`): must
        // stay silent under real per-buffer traffic through the full pipeline.
        for i in 0..<10 {
            tap.push(fingerprintedBuffer(fill: 0xAA, frames: 200, atSecond: i))
        }
        // Each push runs the mixer, the engine write and the sampler on this
        // thread; re-installing the sink then flushes Telemetry's writer queue.
        Telemetry._installTestSink { box.append($0) }
        #expect(driftLines().isEmpty, "an unchanging (healthy) cadence snapshot must never log write_cadence_drift")

        // Script real degradation, then push well past the sample interval
        // (`backlogSampleInterval`, reused by design). Each push is a
        // single-contributor-stream buffer, which `AppRouteMixer.handleBuffer`
        // passes straight through as exactly ONE `onMixedBuffer` emission (no
        // hold-window accumulation on that path), so N pushes reliably cross
        // an N-buffer sampling threshold.
        engine.scriptCadenceSnapshot(WriteCadenceSnapshot(
            writeCount: 999, deficitSeconds: 1.25, overrunSeconds: 0, lastGapSeconds: 1))
        for i in 10..<520 {
            tap.push(fingerprintedBuffer(fill: 0xAA, frames: 200, atSecond: i))
        }

        await pollUntil { !driftLines().isEmpty }
        #expect(!driftLines().isEmpty, "a genuinely degraded cadence snapshot must log write_cadence_drift once the sample interval is crossed")
        #expect(driftLines().allSatisfy { $0.contains("\"path\":\"perApp\"") },
                      "the per-app call site must tag its own path — EngineSink's mirror in NativeCaptureCoordinator.swift tags \"wholeSystem\", and the two must stay distinguishable")
    }

    /// The whole-system mirror of the test above, at the ACTUAL
    /// production `EngineSink` (not `SpyEngine` — `EngineSink.init(engine:)`
    /// takes the concrete `AirPlayEngine`, not the `EngineControlling` seam,
    /// so this is the one place a real engine instance is the only way to
    /// exercise this code at all). `AirPlayEngine.init(config:)` is
    /// documented side-effect-free ("the engine thread is created lazily in
    /// start(), not here"), and every `write` is a no-op while `startedFlag`
    /// is false (never set, since `start()` is never called) — so this is
    /// still a hermetic, no-hardware test: it proves `EngineSink`'s new
    /// cadence sampler (mirroring `sampleWriteCadenceIfDue()` byte-for-byte)
    /// runs across real per-buffer traffic without crashing and never
    /// spuriously logs — the delta-gate half of the mirror. It can't
    /// exercise the "logs on real degradation" half the way the per-app test
    /// does above, because that needs the engine's OWN wall-clock-driven
    /// counters to move, and this spy has no way to script the concrete
    /// `AirPlayEngine` the way `SpyEngine.scriptCadenceSnapshot` scripts the
    /// seam — the same reason `write_backlog_drop`'s whole-system sampler
    /// (9965bd9) has never had a dedicated unit test either. The "fires on
    /// degradation" arithmetic itself is proven above; this test's job is
    /// only to prove THIS call site's wiring doesn't crash and respects the
    /// same gate.
    @Test func engineSinkWriteCadenceStaysSilentWithRealUnstartedEngine() {
        let engine = AirPlayEngine()
        let sink = EngineSink(engine: engine)

        let box = TelemetryLineBox()
        Telemetry._installTestSink { box.append($0) }
        defer { Telemetry._installTestSink(nil) }

        for i in 0..<520 {
            let pcm = Data(repeating: 0xAA, count: 4 * 200)
            sink.write(pcm: pcm, pts: timespec(tv_sec: i, tv_nsec: 0))
        }

        let driftLines = box.snapshot().filter { $0.contains("\"evt\":\"write_cadence_drift\"") }
        #expect(driftLines.isEmpty, "a never-started engine's cadence counters never move, so EngineSink must never log write_cadence_drift for it")
    }

    /// MERGE COLLISION (F-REANCHOR × T-PERAPP-GATE): the takeover gate was added
    /// to EVERY session-establishing engine op — including `performRebindRecovery`,
    /// which at the time was always a removeOutput→addOutput. F-REANCHOR then made
    /// the whole-system recovery try an in-place RTSP FLUSH first. Fused naively,
    /// the gate sat in front of the flush too: a clockless verdict made the recovery
    /// give up without even attempting the re-anchor that needs no clock (the
    /// session and its timing are already up — flushing only re-syncs the receiver's
    /// timeline), and every ordinary rebuild dragged the gate's real side effects —
    /// a default-output switch-away, the "taking over" strip, a bounded activation
    /// wait — onto the path whose entire purpose is avoiding an audible drop.
    /// The gate belongs in front of the re-add ONLY.
    @Test func wholeSystemFlushReanchorRunsWithoutThePTPTakeoverGate() async {
        let engine = SpyEngine()
        let discovery = FakeDiscovery()
        let capture = FakeCapture()
        let activator = ScriptedPTPHelperActivator(willWaitForClock: false, outcome: .ready)
        let backend = NativeBackend(
            engineControl: engine, discoverySource: discovery, systemVolume: FakeSystemVolume(),
            ptpHelperActivator: activator,
            maxRebindRecoveryAttempts: 5, rebindRecoveryRetryDelay: 1,
            aggregateControl: NoOpAggregateControl(),
            handoffWatcherFactory: { onBlockedAttempt in
                AirPlayHandoffWatcher(spawn: NoOpLogStream(), onBlockedAttempt: onBlockedAttempt)
            })
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:93", name: "Reanchor Speaker")
        await startSelectAndStream(backend, engine, discovery, capture, device)

        let addsAfterConnect = engine.addedIDs.filter { $0 == device.outputID }.count
        let removesAfterConnect = engine.removedIDs.filter { $0 == device.outputID }.count
        // The clock goes away mid-session, AFTER the connect that established the
        // session the flush will re-anchor.
        activator.setOutcome(.needsApproval(.requiresApproval))

        capture.fireDeviceRateRebuild()   // device/rate change rebuilt the tap
        await pollUntil { engine.flushedIDs.contains(device.outputID) }

        #expect(engine.flushedIDs.filter { $0 == device.outputID }.count == 1,
                "the in-place flush re-anchor must run even with no clock available — it re-anchors a session that already exists")
        // A successful flush ends the recovery: no teardown, so the gate is never
        // reached and nothing extra hits the engine. The recovery holds the
        // device's converge slot until it ends.
        await awaitConvergesSettled(backend)
        #expect(engine.removedIDs.filter { $0 == device.outputID }.count == removesAfterConnect,
                "a successful flush must not fall through to the teardown")
        #expect(engine.addedIDs.filter { $0 == device.outputID }.count == addsAfterConnect,
                "a successful flush must not re-add the output")
    }

    /// The other half of the same seam: once the flush is NOT available (it throws,
    /// as a receiver that NACKs it does), the recovery falls through to the
    /// teardown+re-add — and THAT is session-establishing, so a clockless verdict
    /// must refuse it rather than re-establish a session that plays silence.
    @Test func wholeSystemTeardownFallbackIsStillRefusedWithoutAClock() async {
        let engine = SpyEngine()
        let discovery = FakeDiscovery()
        let capture = FakeCapture()
        let activator = ScriptedPTPHelperActivator(willWaitForClock: false, outcome: .ready)
        let backend = NativeBackend(
            engineControl: engine, discoverySource: discovery, systemVolume: FakeSystemVolume(),
            ptpHelperActivator: activator,
            maxRebindRecoveryAttempts: 1, rebindRecoveryRetryDelay: 1,
            aggregateControl: NoOpAggregateControl(),
            handoffWatcherFactory: { onBlockedAttempt in
                AirPlayHandoffWatcher(spawn: NoOpLogStream(), onBlockedAttempt: onBlockedAttempt)
            })
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:94", name: "Clockless Speaker")
        await startSelectAndStream(backend, engine, discovery, capture, device)

        engine.flushFailures = [device.outputID.rawValue]   // no in-place re-anchor available
        let addsAfterConnect = engine.addedIDs.filter { $0 == device.outputID }.count
        activator.setOutcome(.needsApproval(.requiresApproval))

        capture.fireDeviceRateRebuild()
        await pollUntil { engine.flushedIDs.contains(device.outputID) }
        // The recovery holds the device's converge slot until it ends.
        await awaitConvergesSettled(backend)

        #expect(engine.addedIDs.filter { $0 == device.outputID }.count == addsAfterConnect,
                "a clockless re-add must be refused — it would re-establish a session the receiver plays as silence")
    }

    /// Test 1 (sanctioned direction, steady state): selecting a device that
    /// currently carries a per-app redirect demotes the route, clears its
    /// `.routedApps` claim, records a queryable conflict, and leaves the engine
    /// session on a whole-system stream with that domain the sole owner — the
    /// deferred/downgraded unbind settles with a NO-OP verify, never a
    /// session-killing removeOutput.
    @Test func selectingARedirectTargetDemotesTheRouteAndWinsTheSession() async {
        let (backend, engine, discovery) = makeBackend(
            injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo.player"]))
        defer { backend.stop() }
        let device = ap2Device()
        await startAndDiscover(backend, engine, discovery, device)

        let box = TelemetryLineBox()
        Telemetry._installTestSink { box.append($0) }
        defer { Telemetry._installTestSink(nil) }
        let (routedApps, sub) = subscribeRoutedApps(backend, deviceID: device.id)
        defer { sub.cancel() }

        backend.updateAppRoutes([route("com.foo.player", name: "Foo", toDevice: device.id)])
        await pollUntil { onAPerAppStream(engine, device.outputID) }
        await pollUntil { routedApps.last == ["Foo"] }

        backend.setOutputSet([device.id])

        await pollUntil { onAWholeSystemStream(engine, device.outputID) }
        #expect(onAWholeSystemStream(engine, device.outputID),
                "whole-system must win the contested device onto its own stream")
        await pollUntil { routedApps.last?.isEmpty == true }
        #expect(routedApps.last?.isEmpty == true,
                ".routedApps must be cleared for the demoted device — the teal dot never lies")
        await pollUntil {
            telemetryLines(box, evt: "scope_conflict", device: device.id)
                .contains { $0["stage"] as? String == "routeDemoted" }
        }
        #expect(telemetryLines(box, evt: "scope_conflict", device: device.id)
                    .contains { $0["stage"] as? String == "routeDemoted" })
        #expect(backend.test_scopeConflict(deviceID: device.id)?.bundleIDs == ["com.foo.player"],
                "the conflict must be queryable while it is engaged")

        // The demotion's trailing unbind resolves through the verify-first
        // settle and finds the session already on 0 — zero extra engine ops.
        await pollUntil {
            telemetryLines(box, evt: "unbind_downgraded", device: device.id)
                .contains { $0["settled"] as? String == "noop" }
        }
        #expect(telemetryLines(box, evt: "unbind_downgraded", device: device.id)
                    .contains { $0["settled"] as? String == "noop" })
        #expect(engine.ops.filter { $0 == "remove:\(device.outputID.rawValue)" }.count == 1,
                "exactly ONE remove — the scope rebind's own stop half; the unbind must never have issued the I4 session-killer")
        #expect(onAWholeSystemStream(engine, device.outputID))
    }

    /// Test 2 (demote-at-decision): a route pushed at an ALREADY-selected device
    /// is ineligible from the first read — no `.bind` op ever exists, so there is
    /// no fire-time race to win.
    @Test func redirectToASelectedDeviceNeverBindsAtAll() async {
        let (backend, engine, discovery) = makeBackend(
            injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo.player"]))
        defer { backend.stop() }
        let device = ap2Device()
        await startAndDiscover(backend, engine, discovery, device)

        backend.setOutputSet([device.id])
        await pollUntil { onAWholeSystemStream(engine, device.outputID) }

        let box = TelemetryLineBox()
        Telemetry._installTestSink { box.append($0) }
        defer { Telemetry._installTestSink(nil) }

        backend.updateAppRoutes([route("com.foo.player", name: "Foo", toDevice: device.id)])

        // The conflict record engaging proves the route WAS processed — and
        // demoted at decision, so the absence of a bind op below is a settled
        // fact, not a not-yet.
        await pollUntil { backend.test_scopeConflict(deviceID: device.id) != nil }
        #expect(backend.test_scopeConflict(deviceID: device.id)?.bundleIDs == ["com.foo.player"])
        #expect(!engine.ops.contains { $0.hasPrefix("streamAdd:\(device.outputID.rawValue):") },
                "demoted at decision: no per-app bind op may ever be issued for a Selected Device")
        // Poll for the telemetry LINE separately from the conflict RECORD: the
        // record is written under `stateQueue` (what the poll above saw), but
        // `Telemetry.log` hands the line to its own queue, so the sink append
        // races a bare read of the box (flaked exactly so, 2026-08-07 — same
        // discipline as the `unbind_downgraded` polls in the sibling tests).
        await pollUntil {
            telemetryLines(box, evt: "scope_conflict", device: device.id)
                .contains { $0["stage"] as? String == "routeDemoted" }
        }
        #expect(telemetryLines(box, evt: "scope_conflict", device: device.id)
                    .contains { $0["stage"] as? String == "routeDemoted" })
        #expect(onAWholeSystemStream(engine, device.outputID),
                "the whole-system session is untouched")
    }

    /// Test 3 (forces I4 — the kill-the-fresh-session bug): the demotion's
    /// `.unbind` fires while converge's per-app → whole-system rebind is HELD
    /// OPEN mid-op (`onRebindBody` between the stop and add halves), so its
    /// classification deterministically sees the whole-system op in flight →
    /// case 3, deferred — and the release-side settle then verifies engine truth
    /// (already home) with zero extra ops. The whole-system session the user just
    /// asked for survives.
    @Test func unbindFiringDuringConvergesRebindIsDeferredThenSettles() async {
        let (backend, engine, discovery) = makeBackend(
            injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo.player"]))
        defer { backend.stop() }
        let device = ap2Device()
        await startAndDiscover(backend, engine, discovery, device)

        let box = TelemetryLineBox()
        Telemetry._installTestSink { box.append($0) }
        defer { Telemetry._installTestSink(nil) }

        backend.updateAppRoutes([route("com.foo.player", name: "Foo", toDevice: device.id)])
        await pollUntil { onAPerAppStream(engine, device.outputID) }

        // Hold converge's per-app → whole-system rebind open between its stop
        // and add halves.
        let rebindHold = HoldPoint()
        engine.onRebindBody = { id, streamId in
            if id == device.outputID, SpyEngine.isWholeSystem(streamId) { await rebindHold.hold() }
        }

        backend.setOutputSet([device.id])

        // The demotion's `.unbind` fires while the rebind is held → deferred,
        // not executed (case 3): the converge's outcome is unknowable now.
        await pollUntil {
            !telemetryLines(box, evt: "unbind_deferred", device: device.id).isEmpty
        }
        #expect(!telemetryLines(box, evt: "unbind_deferred", device: device.id).isEmpty,
                "an unbind landing inside an in-flight whole-system op must defer to its release")

        rebindHold.open()

        // Converge completes; its release consumes the pending settle; the
        // verify reads live == 0 → success with zero engine ops.
        await pollUntil {
            telemetryLines(box, evt: "unbind_downgraded", device: device.id)
                .contains { $0["settled"] as? String == "noop" }
        }
        #expect(telemetryLines(box, evt: "unbind_downgraded", device: device.id)
                    .contains { $0["settled"] as? String == "noop" })
        #expect(onAWholeSystemStream(engine, device.outputID),
                "the fresh whole-system session must survive the deferred unbind")
        #expect(engine.ops.filter { $0 == "remove:\(device.outputID.rawValue)" }.count == 1,
                "exactly one remove — the held rebind's own stop half; the deferred unbind issued none")
        #expect(backend.devices.first { $0.id == device.id }?.isSelected == true,
                "whole-system bookkeeping still owns the device")
    }

    /// Test 4 (forces I3 — deselect-then-redirect): the route lands strictly
    /// INSIDE converge's teardown `removeOutput` (pushed from the
    /// `onRemoveOutputBody` hook, which then HOLDS the teardown open until the
    /// bind has provably bowed out — without the hold the bind would race the
    /// slot release and the test would flake between bow-out and direct bind).
    /// The bind bows out `ws_in_flight`; the release re-drives it; the device
    /// ends genuinely owned by the per-app domain.
    @Test func bindBowsOutDuringWholeSystemTeardownAndIsRedriven() async {
        let (backend, engine, discovery) = makeBackend(
            injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo.player"]))
        defer { backend.stop() }
        let device = ap2Device()
        await startAndDiscover(backend, engine, discovery, device)

        backend.setOutputSet([device.id])
        await pollUntil { onAWholeSystemStream(engine, device.outputID) }

        let box = TelemetryLineBox()
        Telemetry._installTestSink { box.append($0) }
        defer { Telemetry._installTestSink(nil) }

        let appRoute = route("com.foo.player", name: "Foo", toDevice: device.id)
        let once = OnceFlag()
        let backendRef = backend
        engine.onRemoveOutputBody = { id in
            guard id == device.outputID, !once.testAndSet() else { return }
            // Fire the other FIFO from strictly within the teardown window…
            backendRef.updateAppRoutes([appRoute])
            // …and hold the teardown open until the bind has bowed out.
            await pollUntil {
                box.snapshot().contains { $0.contains("bind_superseded") && $0.contains(device.id) }
            }
        }

        backend.setOutputSet([])   // converge teardown: the removeOutput runs the hook

        await pollUntil { onAPerAppStream(engine, device.outputID) }
        // The telemetry sink is delivered on its own queue, so the re-drive's
        // line can trail the stream it produced.
        await pollUntil { !telemetryLines(box, evt: "per_app_redrive").isEmpty }
        let live = engine.liveStream(of: device.outputID)
        #expect(onAPerAppStream(engine, device.outputID),
                "the re-driven bind must land after the whole-system release")
        #expect(telemetryLines(box, evt: "bind_superseded", device: device.id)
                    .contains { $0["reason"] as? String == "ws_in_flight" },
                "the bind must bow out loudly while the teardown is in flight")
        #expect(!telemetryLines(box, evt: "per_app_redrive").isEmpty,
                "the release side must re-drive the bowed-out bind")
        let ops = engine.ops
        let removeIdx = ops.firstIndex(of: "remove:\(device.outputID.rawValue)")
        let bindIdx = ops.firstIndex { $0.hasPrefix("streamAdd:\(device.outputID.rawValue):") }
        #expect(removeIdx != nil && bindIdx != nil && removeIdx! < bindIdx!,
                "the teardown's remove must strictly precede the re-driven bind — no resurrection ordering")
    }

    /// Test 5 (forces I5 — recovery-backoff ping-pong): a route pushed while a
    /// whole-system rebind recovery holds `converging[D]` across its backoff is
    /// demoted at decision (the device is still SELECTED), so the `.bind` that
    /// used to land between retry attempts never exists. Deselecting mid-backoff
    /// lets the chain reach a terminal exit, release the slot, and re-drive the
    /// per-app bind — with no alternating add(0)/streamAdd anywhere.
    @Test func routeDuringWholeSystemRecoveryBackoffDoesNotPingPong() async {
        let engine = SpyEngine()
        // The recovery's backoff retry fires only when this clock says, so the
        // route and the deselect below both land inside the backoff.
        let retries = ManualDelayClock()
        let discovery = FakeDiscovery()
        let capture = FakeCapture()
        let backend = NativeBackend(
            engineControl: engine, discoverySource: discovery, dacpEndpoint: FakeDACPEndpoint(),
            systemVolume: FakeSystemVolume(),
            ptpHelperActivator: AlwaysReadyPTPHelperActivator(),
            injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo.player"]),
            maxRebindRecoveryAttempts: 6, rebindRecoveryRetryDelay: 1,
            delayClock: retries.clock,
            aggregateControl: NoOpAggregateControl(),
            handoffWatcherFactory: { onBlockedAttempt in
                AirPlayHandoffWatcher(spawn: NoOpLogStream(), onBlockedAttempt: onBlockedAttempt)
            })
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:A5", name: "Backoff Speaker")
        await startSelectAndStream(backend, engine, discovery, capture, device)

        let box = TelemetryLineBox()
        Telemetry._installTestSink { box.append($0) }
        defer { Telemetry._installTestSink(nil) }

        // Make the recovery's attempt fail: flush no-ops (falls through to
        // teardown+re-add), re-add throws → a backed-off retry holds the slot.
        engine.flushNoOps = [device.outputID.rawValue]
        engine.addFailures = [device.outputID.rawValue]
        capture.fireDeviceRateRebuild()
        await pollUntil {
            telemetryLines(box, evt: "rebind", device: device.id)
                .contains { $0["outcome"] as? String == "retry_scheduled" }
        }

        // The route lands while the recovery owns the device across its backoff.
        backend.updateAppRoutes([route("com.foo.player", name: "Foo", toDevice: device.id)])
        await pollUntil { backend.test_scopeConflict(deviceID: device.id) != nil }
        #expect(backend.test_scopeConflict(deviceID: device.id) != nil,
                "the route must be demoted — the device is still selected")
        #expect(!engine.ops.contains { $0.hasPrefix("streamAdd:\(device.outputID.rawValue):") },
                "no per-app bind may land between the recovery's retry attempts")

        // Deselect mid-backoff and let the engine accept the next attempt: the
        // chain reaches a terminal exit, the release re-drives the route.
        backend.setOutputSet([])
        engine.addFailures = []
        retries.fireAll()   // the backoff elapses
        await pollUntil { onAPerAppStream(engine, device.outputID) }
        #expect(onAPerAppStream(engine, device.outputID),
                "after the deselect the demoted route must re-engage by itself")
        let bindOps = engine.ops.filter {
            $0.hasPrefix("add:\(device.outputID.rawValue)")
                || $0.hasPrefix("streamAdd:\(device.outputID.rawValue):")
        }
        #expect(bindOps.filter { $0.hasPrefix("streamAdd:") }.count == 1,
                "exactly one per-app bind — no ping-pong")
        #expect(bindOps.last?.hasPrefix("streamAdd:") == true,
                "the FINAL bind for the device must be the per-app one — an add(0) after it is the ping-pong")
    }

    /// Test 6 (forces I1/I2 TOCTOU, favorable engine order): the selection lands
    /// MID per-app add — after the bind's fire-time check passed, before the
    /// spy's `liveStreams` write (the wired-into-`addOutput(_:streamId:)`
    /// `onAddOutputBody`). Arming the PTP activator from the same hook parks the
    /// kicked converge inside `ensurePTPTakeover` until the per-app session is
    /// provably live, FORCING converge's `boundStreamId` read to see stream 1 —
    /// so it must arbitrate on engine truth and rebind to 0.
    @Test func selectionLandingInsidePerAppAddConvergesToWholeSystem() async {
        let activator = ArmableHoldingPTPActivator()
        let (backend, engine, discovery) = makeBackend(
            ptpHelperActivator: activator,
            injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo.player"]))
        defer { backend.stop() }
        let device = ap2Device()
        await startAndDiscover(backend, engine, discovery, device)

        let box = TelemetryLineBox()
        Telemetry._installTestSink { box.append($0) }
        defer { Telemetry._installTestSink(nil) }

        let once = OnceFlag()
        let backendRef = backend
        engine.onAddOutputBody = { id in
            guard id == device.outputID, !once.testAndSet() else { return }
            activator.arm()
            backendRef.setOutputSet([device.id])
        }

        backend.updateAppRoutes([route("com.foo.player", name: "Foo", toDevice: device.id)])

        await pollUntil { engine.liveStream(of: device.outputID) == 1 }
        #expect(engine.liveStream(of: device.outputID) == 1,
                "precondition: the per-app session must be live while converge is still parked")
        await pollUntil { activator.holding }
        activator.release()

        await pollUntil { onAWholeSystemStream(engine, device.outputID) }
        #expect(onAWholeSystemStream(engine, device.outputID),
                "converge must arbitrate on engine truth and move the session out of the per-app domain")
        #expect(engine.rebindCalls.contains { $0.0 == device.outputID && SpyEngine.isWholeSystem($0.1) },
                "the move must go through the serialized rebindOutput")
        #expect(engine.maxConcurrent == 1,
                "the per-app add and converge's rebind must never overlap for the device")
        await pollUntil { backend.test_scopeConflict(deviceID: device.id) != nil }
        #expect(backend.test_scopeConflict(deviceID: device.id) != nil,
                "the mid-op claim must surface as a queryable demotion")
        // The demotion's deferred unbind settles with a no-op verify — no
        // surviving per-app engine claim.
        await pollUntil {
            telemetryLines(box, evt: "unbind_downgraded", device: device.id)
                .contains { $0["settled"] as? String == "noop" }
        }
        #expect(onAWholeSystemStream(engine, device.outputID))
    }

    /// Test 7 (end-to-end backend-only exclusivity, no GroupController): a
    /// demoted route re-engages BY ITSELF on deselect — no route-table edit in
    /// either direction, conflict record cleared, `.routedApps` repopulated.
    @Test func demotedRouteReengagesOnDeselect() async {
        let (backend, engine, discovery) = makeBackend(
            injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo.player"]))
        defer { backend.stop() }
        let device = ap2Device()
        await startAndDiscover(backend, engine, discovery, device)

        let box = TelemetryLineBox()
        Telemetry._installTestSink { box.append($0) }
        defer { Telemetry._installTestSink(nil) }
        let (routedApps, sub) = subscribeRoutedApps(backend, deviceID: device.id)
        defer { sub.cancel() }

        backend.updateAppRoutes([route("com.foo.player", name: "Foo", toDevice: device.id)])
        await pollUntil { onAPerAppStream(engine, device.outputID) }
        await pollUntil { routedApps.last == ["Foo"] }

        // Select: demoted, whole-system wins.
        backend.setOutputSet([device.id])
        await pollUntil { onAWholeSystemStream(engine, device.outputID) }
        await pollUntil { backend.test_scopeConflict(deviceID: device.id) != nil }
        await pollUntil { routedApps.last?.isEmpty == true }

        // Deselect: the route re-engages with no route-table edit. (The mixer may
        // assign a FRESH stream id on re-engage — any per-app stream (>= 1) is
        // the ownership fact under test.)
        backend.setOutputSet([])
        await pollUntil { onAPerAppStream(engine, device.outputID) }
        #expect(onAPerAppStream(engine, device.outputID),
                "the demoted route must re-engage the moment the device is deselected")
        await pollUntil { routedApps.last == ["Foo"] }
        #expect(routedApps.last == ["Foo"], ".routedApps must repopulate on restore")
        await pollUntil { backend.test_scopeConflict(deviceID: device.id) == nil }
        #expect(backend.test_scopeConflict(deviceID: device.id) == nil,
                "the conflict record must clear on disengage")
        // Polled like every other assertion here: `Telemetry.log` is
        // non-blocking, so the line lands on its own queue some time after the
        // state change that emitted it — reading the box once races it (this
        // flaked under a loaded suite), and the `_installTestSink(nil)` flush
        // barrier only runs in the `defer` above, i.e. after this expectation.
        await pollUntil {
            telemetryLines(box, evt: "scope_conflict", device: device.id)
                .contains { $0["stage"] as? String == "routeRestored" }
        }
        #expect(telemetryLines(box, evt: "scope_conflict", device: device.id)
                    .contains { $0["stage"] as? String == "routeRestored" },
                "the disengage must be loud too")
    }

    /// Test 9 (forces the I1 interleaving the original design believed
    /// impossible): converge reads `boundStreamId` = nil BEFORE the in-flight
    /// per-app add lands (its `liveStreams` write is held open), then converge's
    /// own whole-system `addOutput` is the engine's silent `.alreadyBound` no-op —
    /// `added` records a session the engine never moved, the engine is stuck on
    /// stream 1. The guaranteed trailing `.unbind` (FIFO-ordered after the
    /// astray bind) is the deterministic last word: its case-4 verify reads
    /// engine truth AFTER the astray op completed and rebinds it home.
    @Test func staleConvergeReadIsHealedByTheSettlingUnbind() async {
        let (backend, engine, discovery) = makeBackend(
            injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo.player"]))
        defer { backend.stop() }
        let device = ap2Device()
        await startAndDiscover(backend, engine, discovery, device)

        let box = TelemetryLineBox()
        Telemetry._installTestSink { box.append($0) }
        defer { Telemetry._installTestSink(nil) }

        let perAppHold = HoldPoint()
        let wsHold = HoldPoint()
        engine.onAddOutputHold = { id, stream in
            guard id == device.outputID else { return }
            if SpyEngine.isWholeSystem(stream) {
                await wsHold.hold()
            } else {
                await perAppHold.hold()
            }
        }

        backend.updateAppRoutes([route("com.foo.player", name: "Foo", toDevice: device.id)])
        await pollUntil { perAppHold.entered }   // per-app add in flight, pre-liveStreams-write

        backend.setOutputSet([device.id])
        // Converge's boundStreamId read is FORCED to see nil (the per-app write
        // is still held), so it falls to the plain whole-system add — held in turn.
        await pollUntil { wsHold.entered }

        perAppHold.open()                        // per-app session lands: live → 1
        await pollUntil { engine.liveStream(of: device.outputID) == 1 }
        wsHold.open()                            // converge's add: silent .alreadyBound no-op

        await pollUntil { onAWholeSystemStream(engine, device.outputID) }
        #expect(onAWholeSystemStream(engine, device.outputID),
                "the settling unbind must heal the silent-no-op corruption back to the whole-system stream")
        #expect(engine.rebindCalls.contains { $0.0 == device.outputID && SpyEngine.isWholeSystem($0.1) },
                "the heal must be the verify-first settle's rebind onto the whole-system stream")
        await pollUntil {
            telemetryLines(box, evt: "unbind_downgraded", device: device.id)
                .contains { $0["settled"] as? String == "rebound" }
        }
        #expect(telemetryLines(box, evt: "unbind_downgraded", device: device.id)
                    .contains { $0["settled"] as? String == "rebound" },
                "the settle must record that it found an astray session and rebound it")
        await pollUntil { backend.test_scopeConflict(deviceID: device.id) != nil }
        #expect(backend.test_scopeConflict(deviceID: device.id) != nil,
                "no per-app bookkeeping survives — the demotion is queryable")
    }

    /// Test 9's settle, refused once and waiting out its backoff when a
    /// sample-rate rebuild recaptures. The recapture must leave the settle
    /// alone: let it supersede a verify-first chain and its plain flush
    /// "succeeds" on stream 1, the settle is cancelled, and the speaker stays
    /// in the per-app domain.
    @Test func aRecaptureLeavesAVerifyFirstSettleInBackoffToFinish() async {
        let retries = ManualDelayClock()
        let (backend, engine, discovery) = makeBackend(
            injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo.player"]),
            delayClock: retries.clock)
        let capture = FakeCapture()
        backend.captureCoordinator = capture
        defer { backend.stop() }
        let device = ap2Device()
        await startAndDiscover(backend, engine, discovery, device)

        let perAppHold = HoldPoint()
        let wsHold = HoldPoint()
        engine.onAddOutputHold = { id, stream in
            guard id == device.outputID else { return }
            if SpyEngine.isWholeSystem(stream) {
                await wsHold.hold()
            } else {
                await perAppHold.hold()
            }
        }
        engine.rebindRefusals = [device.outputID.rawValue]

        // Test 9's interleaving: the session lands astray on stream 1.
        backend.updateAppRoutes([route("com.foo.player", name: "Foo", toDevice: device.id)])
        await pollUntil { perAppHold.entered }
        backend.setOutputSet([device.id])
        await pollUntil { wsHold.entered }
        perAppHold.open()
        await pollUntil { engine.liveStream(of: device.outputID) == 1 }
        wsHold.open()

        // The settle's rebind is refused; its retry waits out the backoff.
        await pollUntil { backend.test_hasPendingRebindRecovery(deviceID: device.id) }
        #expect(engine.liveStream(of: device.outputID) == 1, "precondition: still astray")

        capture.fireDeviceRateRebuild()
        engine.rebindRefusals = []
        retries.fireAll()

        await pollUntil { onAWholeSystemStream(engine, device.outputID) }
        #expect(onAWholeSystemStream(engine, device.outputID),
                "the settle's retry must still move the session home")
    }

    /// Test 10 (defect found in the final adversarial review): an `.unbind`
    /// deferred mid-converge (case 3) is consumed at release by RE-ENQUEUING it —
    /// but when the user DESELECTED while that converge was still in flight, the
    /// restore replay has already re-decided a binding for the device and its
    /// `.bind` sits AHEAD of the re-enqueued unbind in the FIFO (here: parked
    /// inside `ensurePTPTakeover` on the armed activator, so the ordering is
    /// forced, not hoped). The stale unbind would then fire with no claim left
    /// (case 1) and removeOutput-kill the freshly re-engaged per-app session —
    /// and with `streamBindings` still set, every replay guard
    /// (`streamBindings == nil`) skips the device forever: silent stranding.
    /// The consume must DROP the settle (loudly) when the decision layer already
    /// wants the device bound again.
    @Test func staleDeferredUnbindMustNotKillAReengagedRoute() async {
        let activator = ArmableHoldingPTPActivator()
        let (backend, engine, discovery) = makeBackend(
            ptpHelperActivator: activator,
            injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo.player"]))
        defer { backend.stop() }
        let device = ap2Device()
        await startAndDiscover(backend, engine, discovery, device)

        let box = TelemetryLineBox()
        Telemetry._installTestSink { box.append($0) }
        defer { Telemetry._installTestSink(nil) }

        backend.updateAppRoutes([route("com.foo.player", name: "Foo", toDevice: device.id)])
        await pollUntil { onAPerAppStream(engine, device.outputID) }

        // Hold converge's per-app → whole-system rebind open so the demotion's
        // unbind deterministically defers (case 3) and the deselect below lands
        // while the converge is provably still in flight.
        let rebindHold = HoldPoint()
        engine.onRebindBody = { id, streamId in
            if id == device.outputID, SpyEngine.isWholeSystem(streamId) { await rebindHold.hold() }
        }

        backend.setOutputSet([device.id])
        await pollUntil {
            !telemetryLines(box, evt: "unbind_deferred", device: device.id).isEmpty
        }
        #expect(!telemetryLines(box, evt: "unbind_deferred", device: device.id).isEmpty,
                "precondition: the demotion's unbind must have deferred mid-converge")

        // Deselect while the converge is held. The restore replay re-decides the
        // binding and its `.bind` parks inside `ensurePTPTakeover` (armed) —
        // provably queued AHEAD of anything the release later enqueues.
        activator.arm()
        backend.setOutputSet([])
        await pollUntil { activator.holding }
        #expect(activator.holding,
                "precondition: the restored route's bind must be parked pre-gate before the release runs")

        // Let the converge finish: its add-half completes, the loop tears the
        // now-undesired session down, and the release consumes the deferred
        // settle — which must be DROPPED, not re-enqueued behind the parked bind.
        rebindHold.open()
        await pollUntil {
            telemetryLines(box, evt: "unbind_redrive", device: device.id)
                .contains { $0["outcome"] as? String == "dropped_route_reengaged" }
        }
        #expect(telemetryLines(box, evt: "unbind_redrive", device: device.id)
                    .contains { $0["outcome"] as? String == "dropped_route_reengaged" },
                "the release must drop (loudly) a settle whose device the route table re-claimed")

        activator.release()
        await pollUntil { onAPerAppStream(engine, device.outputID) }
        #expect(onAPerAppStream(engine, device.outputID),
                "the re-engaged per-app session must survive — a stale unbind here is silent stranding")
        let ops = engine.ops
        let lastBind = ops.lastIndex { $0.hasPrefix("streamAdd:\(device.outputID.rawValue):") }
        let lastRemove = ops.lastIndex(of: "remove:\(device.outputID.rawValue)")
        #expect(lastBind != nil && (lastRemove == nil || lastRemove! < lastBind!),
                "no remove may follow the re-engaged bind — the stale unbind must never fire")
    }

    /// Turns red if the failed bind stops reporting `airplay:connect_failed` at error level with the device id in its local line.
    /// The failed-bind fallback above must ALSO leave a Telemetry trail — a
    /// silently-swallowed engine failure is invisible to any post-hoc diagnosis.
    /// Uses `Telemetry._installTestSink` (the documented capture seam,
    /// `Telemetry.swift`), same pattern as
    /// `testRebindRecoveryEmitsTelemetryWithIncrementingGenerationAndAttempt`.
    @Test func failedBindLogsTelemetry() async {
        let (backend, engine, discovery) = makeBackend(injectedPerAppCapture: workingPerAppCapture(bundleIDs: ["com.foo"]))
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:93", name: "Telemetry Bind-Fail Speaker")
        await startAndDiscover(backend, engine, discovery, device)
        engine.addFailures = [device.outputID.rawValue]

        let box = TelemetryLineBox()
        Telemetry._installTestSink { box.append($0) }
        defer { Telemetry._installTestSink(nil) }

        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])

        func parsed(_ line: String) -> [String: Any]? {
            guard let data = line.data(using: .utf8),
                  let raw = try? JSONSerialization.jsonObject(with: data),
                  let obj = raw as? [String: Any]
            else { return nil }
            return obj
        }
        func connectFailedLines() -> [[String: Any]] {
            box.snapshot().compactMap(parsed).filter {
                $0["cat"] as? String == "airplay" && $0["evt"] as? String == "airplay:connect_failed"
                    && $0["level"] as? String == "error" && $0["device"] as? String == device.id
            }
        }
        // `Telemetry.log` is non-blocking (its own writer queue), so poll for the
        // line to land rather than reading the box immediately after the
        // `.routedApps` event that's emitted from the same `stateQueue.sync` block
        // — same pattern as
        // `testRebindRecoveryEmitsTelemetryWithIncrementingGenerationAndAttempt`.
        await pollUntil { !connectFailedLines().isEmpty }
        #expect(!connectFailedLines().isEmpty,
                "a failed bind must report an error-level `airplay:connect_failed` line carrying this device")
        #expect(connectFailedLines().first?["op"] as? String == "bind",
                "the logged op must identify this as a bind (not rebind) failure")
    }

    /// T4: `enqueueRebindRecovery`'s Telemetry instrumentation. Fires TWO
    /// recaptures back-to-back on the SAME device with NO `await` between them
    /// — `RebindTriggerTap.fireDeviceChange()` -> `PerAppCaptureCoordinator.
    /// handleDeviceChange` -> `transition`/`onStateChange` ->
    /// `NativeBackend.handlePerAppCaptureHealthChange` ->
    /// `resetAirPlaySessionForRoutedApp` is a fully SYNCHRONOUS call chain on
    /// THIS thread (no suspension point anywhere in it), so the second call's
    /// generation bump only needs to beat gen 1's recovery `Task` — spawned by
    /// the first call, but a freshly-spawned `Task` can start running on
    /// another cooperative-pool thread concurrently, so being synchronous on
    /// THIS thread alone doesn't guarantee the ordering. `engine.opGate` below
    /// holds gen 1's engine ops (on that other thread) until both
    /// fireDeviceChange calls have returned, so the second call is guaranteed
    /// to see gen 1 still in place (its own recovery hasn't resolved and
    /// cleared it yet) — no flaky race. Because both
    /// recovery `Task`s share the `bindTail` FIFO, gen 1's completion (and its
    /// `superseded` outcome) is then a hard PREREQUISITE of gen 2 ever starting
    /// its own first attempt, not a further race to poll for.
    ///
    /// Asserts the emitted `airplay` lines let a reader reconstruct the exact
    /// causal chain end to end:
    ///  - a `session_reset` per recapture, its `gen` MONOTONICALLY INCREASING
    ///    (1, then 2) — a fresh recapture bumps the single-flight generation
    ///    rather than reusing it;
    ///  - gen 1's superseded recovery says so explicitly (`outcome:superseded`)
    ///    instead of silently vanishing;
    ///  - gen 2 (deliberately forced to fail once before recovering, the same
    ///    forced-failure shape `testRebindRecoveryRetriesThenSucceedsWithin
    ///    BoundedAttempts` above uses) shows an INCREMENTING `attempt` number
    ///    (1, then 2) before a terminal `succeeded` outcome.
    /// Uses `Telemetry._installTestSink` (the documented capture seam,
    /// `Telemetry.swift`) rather than touching disk; the sink is removed in a
    /// `defer` so a later test in this same process (swift test --parallel runs
    /// a class's methods serially in one process) never inherits it.
    @Test func rebindRecoveryEmitsTelemetryWithIncrementingGenerationAndAttempt() async throws {
        let tap = RebindTriggerTap()
        let retries = ManualDelayClock()
        let resolver = singleProcessResolver(["com.foo": 4242])
        let perAppCapture = PerAppCaptureCoordinator(
            makeTap: { tap }, processResolver: resolver, muteBehavior: .mutedWhenTapped)
        let engine = SpyEngine()
        let discovery = FakeDiscovery()
        let backend = NativeBackend(
            engineControl: engine, discoverySource: discovery, systemVolume: FakeSystemVolume(),
            ptpHelperActivator: AlwaysReadyPTPHelperActivator(),
            processResolver: resolver, injectedPerAppCapture: perAppCapture,
            maxRebindRecoveryAttempts: 3, rebindRecoveryRetryDelay: 1,
            delayClock: retries.clock,
            aggregateControl: NoOpAggregateControl(),
            handoffWatcherFactory: { onBlockedAttempt in
                AirPlayHandoffWatcher(spawn: NoOpLogStream(), onBlockedAttempt: onBlockedAttempt)
            })
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:89", name: "Telemetry Speaker")
        await startAndDiscover(backend, engine, discovery, device)

        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])
        await pollUntil { engine.streamAddCalls.contains { $0.0 == device.outputID } }

        let box = TelemetryLineBox()
        Telemetry._installTestSink { box.append($0) }
        defer { Telemetry._installTestSink(nil) }

        func parsed(_ line: String) -> [String: Any]? {
            guard let data = line.data(using: .utf8),
                  let raw = try? JSONSerialization.jsonObject(with: data),
                  let obj = raw as? [String: Any]
            else { return nil }
            return obj
        }
        func airplayLines(evt: String) -> [[String: Any]] {
            box.snapshot().compactMap(parsed).filter {
                $0["cat"] as? String == "airplay" && $0["evt"] as? String == evt
                    && $0["device"] as? String == device.id
            }
        }
        func rebindLines(gen: Int) -> [[String: Any]] {
            airplayLines(evt: "rebind").filter { $0["gen"] as? String == "\(gen)" }
        }

        // Both set BEFORE firing anything, so there is no race with the
        // recovery `Task`'s own scheduling: a freshly spawned `Task` can start
        // running on another cooperative-pool thread concurrently — the two
        // `fireDeviceChange()` calls below have no `await` between them, which
        // keeps THIS thread's own chain synchronous, but does not by itself
        // stop gen 1's recovery `Task` from being picked up and racing ahead on
        // a different thread. The gate holds gen 1's engine ops until both calls
        // have returned. `addFailures` set here (rather than after firing)
        // guarantees gen 2's own first attempt actually fails, giving its trail
        // an incrementing attempt number to assert on below.
        let gate = HoldPoint()
        engine.opGate = gate
        engine.addFailures = [device.outputID.rawValue]

        // The per-app tap's device-change hook is installed on the
        // coordinator's own async start path, which is NOT the path the
        // `engine.streamAddCalls` poll above waits on. Wait for it explicitly:
        // `fireDeviceChange()` is a silent no-op until it exists (see
        // `RebindTriggerTap.isArmed`).
        await pollUntil { tap.isArmed }
        #expect(tap.isArmed, "the per-app capture must have installed its device-change hook before a recapture is fired — otherwise fireDeviceChange() does nothing and every assertion below fails against an empty collection")

        // Two recaptures, back-to-back, no `await` in between.
        tap.fireDeviceChange()
        tap.fireDeviceChange()
        gate.open()

        await pollUntil {
            rebindLines(gen: 2).contains { $0["outcome"] as? String == "retry_scheduled" }
        }
        engine.addFailures = []
        // The line is logged just before the retry is scheduled, in the same
        // `stateQueue` block.
        await pollUntil { backend.test_hasPendingRebindRecovery(deviceID: device.id) }
        retries.fireAll()   // gen 2's backoff elapses
        await pollUntil {
            rebindLines(gen: 2).contains { $0["outcome"] as? String == "succeeded" }
        }

        // Monotonically increasing generation: the two `session_reset` triggers,
        // IN THE ORDER THEY WERE LOGGED, went 1 then 2 — never resets, never repeats.
        let resetGens = airplayLines(evt: "session_reset").compactMap { ($0["gen"] as? String).flatMap(Int.init) }
        #expect(resetGens == [1, 2],
                       "session_reset gen must strictly increase across the two recaptures")
        #expect(Set(airplayLines(evt: "session_reset").compactMap { $0["scope"] as? String }) == ["com.foo"],
                       "session_reset must record which routed app (scope) triggered it")

        // Gen 1's single in-flight attempt must recognize it was superseded by
        // gen 2 — this is a prerequisite of gen 2 ever starting (shared
        // `bindTail`), so it is already present by now, not a further race.
        #expect(rebindLines(gen: 1).contains { $0["outcome"] as? String == "superseded" },
                      "gen 1's recovery must say it was superseded, not silently vanish")
        #expect(rebindLines(gen: 1).compactMap { $0["reason"] as? String }.last == "gen_superseded")

        // Incrementing attempt number WITHIN generation 2: attempts 1 and 2 both
        // appear, and attempt numbers never go backwards across the ordered
        // trail for this one generation.
        let gen2Attempts = rebindLines(gen: 2).compactMap { ($0["attempt"] as? String).flatMap(Int.init) }
        #expect(gen2Attempts.contains(1), "attempt 1 must be recorded")
        #expect(gen2Attempts.contains(2), "attempt 2 must be recorded after the forced failure")
        #expect(gen2Attempts == gen2Attempts.sorted(),
                       "attempt numbers must never decrease across the ordered trail for one generation")

        // Every rebind line for gen 2 carries the causal fields the trail
        // depends on: an accurate trigger and a real outcome.
        for obj in rebindLines(gen: 2) {
            #expect(obj["trigger"] as? String == "recapture")
            #expect(obj["outcome"] as? String != nil, "every rebind line must carry an outcome")
        }

        // Gen 2's trail ends in a real terminal outcome, not a lone "scheduled"
        // or "retry_scheduled" line with no resolution.
        #expect(rebindLines(gen: 2).contains { $0["outcome"] as? String == "succeeded" })
    }

    /// `ensurePTPTakeover`'s new `ptp_activate` telemetry (audio-reclaim
    /// instrumentation): fires exactly once per gate run, carrying the
    /// resolved outcome. A `.timingPortsUnavailable` script (same fake +
    /// `willWaitForClock: true` shape as `takeoverStatusTakingOverThenTimesOut`
    /// above) exercises the debounced-wait branch so `will_wait` is asserted
    /// non-trivially too, not just the always-`false` short-circuit case.
    /// Uses `Telemetry._installTestSink` (the documented capture seam,
    /// `Telemetry.swift`), same pattern as `failedBindLogsTelemetry` above.
    @Test func ptpActivateTelemetryFiresOncePerGateRun() async {
        let activator = ScriptedPTPHelperActivator(willWaitForClock: true, outcome: .timingPortsUnavailable)
        let (backend, engine, discovery) = makeBackend(ptpHelperActivator: activator)
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:C0", name: "Ptp Activate Speaker")
        await startAndDiscover(backend, engine, discovery, device)

        let box = TelemetryLineBox()
        Telemetry._installTestSink { box.append($0) }
        defer { Telemetry._installTestSink(nil) }

        backend.setOutputSet([device.id])
        await pollUntil { backend.devices.first { $0.id == device.id }?.connectionState
            == .failed(ConnectionFailure(cause: .timingUnavailable)) }

        func parsed(_ line: String) -> [String: Any]? {
            guard let data = line.data(using: .utf8),
                  let raw = try? JSONSerialization.jsonObject(with: data),
                  let obj = raw as? [String: Any]
            else { return nil }
            return obj
        }
        func ptpActivateLines() -> [[String: Any]] {
            box.snapshot().compactMap(parsed).filter {
                $0["cat"] as? String == "airplay" && $0["evt"] as? String == "ptp_activate"
                    && $0["device"] as? String == device.id
            }
        }
        await pollUntil { !ptpActivateLines().isEmpty }
        let lines = ptpActivateLines()
        #expect(lines.count == 1, "ptp_activate must fire exactly once per gate run")
        #expect(lines.first?["outcome"] as? String == "timingPortsUnavailable")
        #expect(lines.first?["will_wait"] as? String == "true")
        #expect(lines.first?["switch_away"] as? String == "none", "no defaultOutputSwitcher was injected")
        #expect(Int(lines.first?["elapsed_ms"] as? String ?? "") != nil, "elapsed_ms must be an integer")

        // The refusal's `connect_failed` names which gate outcome refused it,
        // so busy timing ports read apart from an unapproved helper.
        await pollUntil { !telemetryLines(box, evt: "airplay:connect_failed", device: device.id).isEmpty }
        let failed = telemetryLines(box, evt: "airplay:connect_failed", device: device.id).first
        #expect(failed?["cause"] as? String == "timingUnavailable")
        #expect(failed?["reason"] as? String == "timingPortsUnavailable")
    }

    /// Turns red if the whole-system converge catch stops sending the engine
    /// error's case name as `reason`, which leaves every non-password,
    /// non-timeout connect failure reading only `cause: unknown` in PostHog.
    @Test func wholeSystemConnectFailureSharesTheEngineErrorAsReason() async {
        let (backend, engine, discovery) = makeBackend()
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:CA", name: "Rejecting Speaker")
        engine.addFailures = [device.outputID.rawValue]
        engine.addFailureError = .operationRejected
        await startAndDiscover(backend, engine, discovery, device)

        let box = TelemetryLineBox()
        Telemetry._installTestSink { box.append($0) }
        defer { Telemetry._installTestSink(nil) }

        backend.setOutputSet([device.id])
        await pollUntil { !telemetryLines(box, evt: "airplay:connect_failed", device: device.id).isEmpty }
        let failed = telemetryLines(box, evt: "airplay:connect_failed", device: device.id).first
        #expect(failed?["cause"] as? String == "unknown")
        #expect(failed?["reason"] as? String == "operationRejected")
    }

    /// Turns red if the arm's `updateDiscovery` catch returns silently: the row
    /// stays on its refusal, no `airplay:connect_failed` line is written, and the
    /// sheet never reacts.
    @Test func perAppOnlyPasswordSpeakerWhoseRetypeCannotBeFedReadsFailedAndLogsIt() async {
        let perApp = workingPerAppCapture(bundleIDs: ["com.foo"])
        let (backend, engine, discovery) = makeBackend(injectedPerAppCapture: perApp)
        defer { backend.stop() }
        let device = ap2Device(id: "AA:BB:CC:DD:EE:C9", name: "Locked Speaker", access: .password)
        let state = { backend.devices.first { $0.id == device.id }?.connectionState }
        let failureCause = { () -> ConnectionFailure.Cause? in
            if case .failed(let f)? = state() { return f.cause }
            return nil
        }
        func submitAndWait(_ password: String) async {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                backend.submitAirPlayPassword(password, for: device.id, source: "mac") { done.resume() }
            }
        }
        await startAndDiscover(backend, engine, discovery, device)
        engine.addFailures = [device.outputID.rawValue]
        engine.addFailureError = .passwordRequired
        engine.onMirroredAddFailure = { _ in
            await pollUntil { state() == .awaitingPassword || failureCause() == .authRequired }
        }
        let binds = { engine.streamAddCalls.filter { $0.0 == device.outputID }.count }
        let isAvailable = { backend.devices.first { $0.id == device.id }?.isAvailable }
        // The binding drops as soon as the pushed failure is applied, while the
        // scripted add is still in flight; waiting on the binding alone let the
        // test retype and retry inside one poll gap of `onMirroredAddFailure`,
        // which then never saw the failure and held the add for 120 s.
        let unbound = {
            engine.opsInFlight(for: device.outputID) == 0
                && backend.stateQueue.sync { backend.streamBindings[device.id] == nil }
        }

        backend.updateAppRoutes([route("com.foo", name: "Foo", toDevice: device.id)])
        await pollUntil { binds() == 1 }
        await pollUntil { perApp.state(for: "com.foo") == .idle && unbound() }

        await submitAndWait("wrong")
        backend.retryOutput(device.id)
        await pollUntil { binds() == 2 }
        await pollUntil { isAvailable() == false && unbound() }
        #expect(failureCause() == .authRequired)
        #expect(isAvailable() == false, "a refused typed password leaves the row unavailable")

        let box = TelemetryLineBox()
        Telemetry._installTestSink { box.append($0) }
        defer { Telemetry._installTestSink(nil) }
        engine.updateDiscoveryError = AirPlayEngineError.sessionFailed
        await submitAndWait("right")
        backend.retryOutput(device.id)
        await pollUntil { failureCause() == .unknown }
        #expect(failureCause() == .unknown)
        #expect(binds() == 2)
        // The telemetry sink is delivered on its own queue, so wait for the line.
        await pollUntil { !telemetryLines(box, evt: "airplay:connect_failed", device: device.id).isEmpty }
        #expect(telemetryLines(box, evt: "airplay:connect_failed", device: device.id).first?["reason"] as? String
                == "sessionFailed")
    }

}

} // extension SerializedSharedState

// MARK: - collect(after:) convenience

/// Subscribe, run `after` (which fires the stimulus once the subscription is
/// live), then collect until `predicate`. `makeEventStream` queues its
/// registration on `stateQueue` before it returns, and every event is emitted
/// there, so the stimulus cannot outrun the subscription.
private func collect(
    from backend: NativeBackend,
    until predicate: @escaping @Sendable ([BackendEvent]) -> Bool,
    after stimulus: @escaping () -> Void
) async -> [BackendEvent] {
    let stream = backend.makeEventStream()
    let box = EventBox()
    let satisfied = LockedBool(false)
    await confirmation("predicate satisfied") { done in
        let task = Task {
            for await event in stream {
                if case .level = event { continue }
                let all = await box.append(event)
                if predicate(all) { done(); satisfied.set(true); break }
            }
        }
        defer { task.cancel() }
        stimulus()
        await SuiteWait.until("the collected events to satisfy the predicate") { satisfied.get() }
    }
    return await box.snapshot()
}

private extension NSLock {
    func withLock<T>(_ body: () -> T) -> T {
        lock(); defer { unlock() }
        return body()
    }
}
