// Copyright (C) 2026 ahh and contributors.

import Foundation
import Testing
@testable import AudioutCore

/// How a decided correction reaches the speaker: which way it moves it, which
/// number it moves, the rate cap that keeps a moving delay inaudible, the gap
/// that lands the rest of it at once, and what the move does to the stored
/// calibration.
@Suite struct DriftCorrectionApplierTests {

    /// The speakers as the SINK actually schedules them, not as the applier
    /// imagines them. Every number here comes from
    /// `BTSyncedSink.delayNanos(forUID:)`'s own formula —
    /// `reference − measuredLatency + trim` — so a test that reads
    /// ``observedErrorMs`` back is reading what the next microphone window
    /// would really measure, and an applier that moves the wrong number, or the
    /// right number the wrong way, cannot agree with it.
    private final class Room: @unchecked Sendable {

        struct Speaker {
            /// The user's nudge. Nothing in this file may move it: it is half
            /// of what `NativeBackend.refreshDriftTrackingLocked` rebuilds the
            /// baselines from.
            var trimMs: Double = 0
            /// What the wizard measured and the sink subtracts.
            var measuredLatencyMs: Double
            /// What the speaker really adds today. This is what drifts — a
            /// reconnect rolls it 20–90 ms — and nothing but the speaker
            /// itself changes it.
            var trueLatencyMs: Double
        }

        /// The room delay every output schedules against: the `reference` term
        /// above, and `room` in `refreshDriftTrackingLocked`.
        static let referenceMs = 500.0

        private let lock = NSLock()
        private var speakers: [String: Speaker]
        private var writes: [(uid: String, ms: Double, persist: Bool)] = []
        private var stale: [String] = []

        init(_ speakers: [String: Speaker]) { self.speakers = speakers }

        // MARK: What the applier is wired to

        func measuredLatencyMs(_ uid: String) -> Double {
            lock.withLock { speakers[uid]?.measuredLatencyMs ?? 0 }
        }

        func write(_ ms: Double, _ uid: String, _ persist: Bool) {
            lock.withLock {
                speakers[uid]?.measuredLatencyMs = ms
                writes.append((uid, ms, persist))
            }
        }

        func recordStale(_ uid: String) { lock.withLock { stale.append(uid) } }

        var allWrites: [(uid: String, ms: Double, persist: Bool)] { lock.withLock { writes } }
        var staleMarks: [String] { lock.withLock { stale } }

        // MARK: What the microphone would hear

        /// The speaker drifts: it starts adding `ms` more latency of its own.
        func drift(_ uid: String, byMs ms: Double) {
            lock.withLock { speakers[uid]?.trueLatencyMs += ms }
        }

        /// When the microphone hears a block that left the fan-out at zero:
        /// the sink's hold plus what the speaker itself adds.
        func arrivalMs(_ uid: String) -> Double {
            lock.withLock {
                guard let s = speakers[uid] else { return 0 }
                return Self.referenceMs - s.measuredLatencyMs + s.trimMs + s.trueLatencyMs
            }
        }

        /// The delay `NativeBackend.refreshDriftTrackingLocked` hands the
        /// sampler for this speaker, recomputed from scratch every time — which
        /// is what a selection change or a user trim write makes it do. The
        /// measured latency is deliberately absent from it.
        func rebuiltBaselineMs(_ uid: String) -> Double {
            lock.withLock { Self.referenceMs + (speakers[uid]?.trimMs ?? 0) }
        }

        /// What the next window measures: how far this speaker sounded off the
        /// baseline, positive for LATER (``PassiveDriftSampler``'s convention).
        func observedErrorMs(_ uid: String) -> Double {
            arrivalMs(uid) - rebuiltBaselineMs(uid)
        }
    }

    /// Program silence answered by call count rather than by the clock, so a
    /// loaded machine cannot decide how far a slew got before the gap.
    private final class Silence: @unchecked Sendable {
        private let lock = NSLock()
        private var asked = 0
        private let silentFromCall: Int
        init(silentFromCall: Int) { self.silentFromCall = silentFromCall }
        func ask() -> Bool {
            lock.withLock {
                asked += 1
                return asked >= silentFromCall
            }
        }
    }

    /// Which devices the applier asked for another sampling window of, and
    /// what the speaker's stored latency was at that moment.
    private final class VerifyLog: @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [(uids: [String], latencyMs: Double)] = []
        func record(_ uids: [String], latencyMs: Double = 0) {
            lock.withLock { asked.append((uids, latencyMs)) }
        }
        var all: [(uids: [String], latencyMs: Double)] { lock.withLock { asked } }
    }

    /// A slew clock with no timer: each step queues on the applier's queue
    /// behind the one before, until the applier stops it.
    private final class BackToBackSlew: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        private let queue: DispatchQueue
        private let tick: @Sendable () -> Void

        init(queue: DispatchQueue, tick: @escaping @Sendable () -> Void) {
            self.queue = queue
            self.tick = tick
        }

        static let clock: DriftCorrectionApplier.SlewClock = { _, queue, tick in
            let slew = BackToBackSlew(queue: queue, tick: tick)
            slew.next()
            return { slew.stop() }
        }

        func stop() { lock.withLock { stopped = true } }

        func next() {
            queue.async { [self] in
                guard !lock.withLock({ stopped }) else { return }
                tick()
                next()
            }
        }
    }

    private func applier(_ room: Room, silent: Silence,
                         bluetooth: @escaping @Sendable (String) -> Bool = { _ in true },
                         verify: VerifyLog = VerifyLog(),
                         verifyClock: ManualDelayClock = ManualDelayClock())
        -> DriftCorrectionApplier {
        DriftCorrectionApplier(
            isBluetooth: bluetooth,
            currentLatencyMs: { room.measuredLatencyMs($0) },
            writeLatencyMs: { ms, uid, persist in room.write(ms, uid, persist) },
            markCalibrationStale: { room.recordStale($0) },
            programIsSilent: { silent.ask() },
            scheduleVerify: { verify.record($0) },
            verifyClock: verifyClock.clock,
            slewClock: BackToBackSlew.clock)
    }

    /// Returns once every `handle` sent before it has run: the read is a
    /// `queue.sync` on the applier's serial queue.
    private func drain(_ applier: DriftCorrectionApplier) {
        _ = applier.surfacedCorrectionMs(forDevice: "")
    }

    /// Silent from the first question — every correction lands as one move.
    private var alwaysSilent: Silence { Silence(silentFromCall: 1) }
    /// Never silent — every correction slews.
    private var alwaysPlaying: Silence { Silence(silentFromCall: .max) }

    private func observation(_ uid: String, _ errorMs: Double)
        -> DriftCorrectionPolicy.Observation {
        .init(deviceUID: uid, errorMs: errorMs, hostNanos: 0, isBestGuess: false)
    }

    private func waitFor(
        sourceLocation: SourceLocation = #_sourceLocation,
        _ condition: @escaping () -> Bool
    ) async throws {
        await SuiteWait.until(sourceLocation: sourceLocation, condition)
    }

    // MARK: - Direction

    // THE SIGN PIN. The sink holds each device for `reference −
    // measuredLatency + trim`, so a BIGGER hold plays LATER: a speaker already
    // sounding 20 ms late has to be held 20 ms LESS. The applier gets there by
    // raising the measured latency, which the sink subtracts. The inversion —
    // adding the error to the hold — is what this turns red on, and it is not
    // a cosmetic failure: the speaker ends up 40 ms late, the next window reads
    // +20 again, and the number walks to its clamp.
    @Test func aSpeakerSoundingLateIsHeldLessUntilItIsBackOnItsBaseline() async throws {
        let room = Room(["bt": .init(measuredLatencyMs: 150, trueLatencyMs: 150)])
        #expect(room.observedErrorMs("bt") == 0, "calibrated: nothing to correct yet")
        room.drift("bt", byMs: 20)
        #expect(room.observedErrorMs("bt") == 20, "the speaker now sounds 20 ms late")

        let applier = applier(room, silent: alwaysSilent)
        applier.handle([observation("bt", room.observedErrorMs("bt"))])
        try await waitFor { room.allWrites.count >= 1 }

        #expect(room.observedErrorMs("bt") == 0, "and is back on its baseline")
        #expect(room.measuredLatencyMs("bt") == 170,
                "by storing what the speaker actually adds now, not by nudging it further out")
    }

    // Turns red if a correction survives only until the baselines are next
    // rebuilt — which a selection change, a reconnect or a user trim write all
    // do, several times a session. The applier moves the measured latency
    // precisely because `refreshDriftTrackingLocked` builds its baselines from
    // `room + trim` and not from that: rebuild as often as you like and the
    // corrected speaker still reads clean. Correcting the trim instead passes
    // the test above and fails here, then walks the speaker off the fleet
    // 20 ms per window.
    @Test func aRebuiltBaselineStillReadsACorrectedSpeakerAsClean() async throws {
        let room = Room(["bt": .init(trimMs: 12, measuredLatencyMs: 150, trueLatencyMs: 150)])
        room.drift("bt", byMs: 20)
        let applier = applier(room, silent: alwaysSilent)

        applier.handle([observation("bt", room.observedErrorMs("bt"))])
        try await waitFor { room.allWrites.count >= 1 }

        // Three windows, each one preceded by a full rebuild of the baselines
        // (which is what `rebuiltBaselineMs` recomputes), and each one fed back
        // in as the next window's observation.
        for window in 1...3 {
            let error = room.observedErrorMs("bt")
            #expect(error == 0, "window \(window) must see no error to chase")
            applier.handle([observation("bt", error)])
            drain(applier)
        }
        #expect(room.allWrites.count == 1, "and nothing further is ever moved")
        #expect(room.measuredLatencyMs("bt") == 170)
    }

    // The other direction, which the same inversion breaks the same way: a
    // speaker that has started sounding EARLY is held longer.
    @Test func aSpeakerSoundingEarlyIsHeldLonger() async throws {
        let room = Room(["bt": .init(measuredLatencyMs: 150, trueLatencyMs: 150)])
        room.drift("bt", byMs: -25)
        let applier = applier(room, silent: alwaysSilent)

        applier.handle([observation("bt", room.observedErrorMs("bt"))])
        try await waitFor { room.allWrites.count >= 1 }

        #expect(room.measuredLatencyMs("bt") == 125)
        #expect(room.observedErrorMs("bt") == 0)
    }

    // MARK: - What may be moved, how fast, and what it costs

    // Turns red if a correction can reach an AirPlay or Cast receiver. Those
    // run scheduled delays against the room reference clock and are never
    // adjusted (spec decision 13); moving one would chase the mic instead.
    @Test func onlyABluetoothSpeakerIsEverMoved() async throws {
        let room = Room([
            "bt": .init(measuredLatencyMs: 150, trueLatencyMs: 170),
            "airplay": .init(measuredLatencyMs: 0, trueLatencyMs: 25),
        ])
        let applier = applier(room, silent: alwaysSilent, bluetooth: { $0 == "bt" })
        applier.handle([observation("bt", 20), observation("airplay", 25)])
        // Both observations are handled in one block, so once it has run the
        // AirPlay one has had its chance to write.
        drain(applier)
        #expect(room.allWrites.map(\.uid) == ["bt"])
    }

    // Turns red if a correction made during music lands in one jump, or if the
    // step grows past one millisecond per half second — the ~2 ms per second of
    // music that spec decision 5 calls inaudible.
    @Test func musicMovesTheStoredLatencyOneMillisecondAtATime() async throws {
        let room = Room(["bt": .init(measuredLatencyMs: 150, trueLatencyMs: 162)])
        let applier = applier(room, silent: alwaysPlaying)
        applier.handle([observation("bt", room.observedErrorMs("bt"))])
        try await waitFor { room.measuredLatencyMs("bt") == 162 }
        #expect(room.allWrites.map(\.ms) == Array(stride(from: 151.0, through: 162.0, by: 1)))
        // Only the value that ends the move is written to disk; the steps on
        // the way are the same in-memory scrub the drawer does.
        #expect(room.allWrites.map(\.persist) == Array(repeating: false, count: 11) + [true])
        #expect(room.staleMarks == ["bt"])
        #expect(room.observedErrorMs("bt") == 0)
    }

    // Turns red if a slew interrupted by silence keeps stepping through the
    // gap instead of landing the rest at once, which is the whole reason to
    // prefer a gap: the move is inaudible there.
    @Test func aGapLandsTheRestOfASlewInOneMove() async throws {
        let room = Room(["bt": .init(measuredLatencyMs: 150, trueLatencyMs: 170)])
        // The decision and the first two slew steps see music; the music stops
        // before the third.
        let applier = applier(room, silent: Silence(silentFromCall: 4))
        applier.handle([observation("bt", room.observedErrorMs("bt"))])
        try await waitFor { room.measuredLatencyMs("bt") == 170 }
        let all = room.allWrites
        let last = try #require(all.last)
        let previous = try #require(all.dropLast().last)
        #expect(last.ms - previous.ms > BTSyncTrim.resolutionMs,
                "the remainder should land in one move, not another slew step")
        #expect(last.persist, "the value that ends the move is the one stored")
    }

    // Turns red if `stepSlews` stops telling the policy a slew has landed (the
    // `policy.slewLanded` call is removed), so a gap that interrupts another
    // speaker's slew applies the finished speaker's whole correction again.
    @Test func aGapDoesNotLandAFinishedSlewASecondTime() {
        let room = Room([
            "bt-a": .init(measuredLatencyMs: 100, trueLatencyMs: 112),
            "bt-b": .init(measuredLatencyMs: 100, trueLatencyMs: 140),
        ])
        // Silence is asked once for the decision, once per inline step (two
        // here) and once per manual step: 1 + 2 + 11 = 14 calls of music, and
        // the 15th call is the gap.
        let silent = Silence(silentFromCall: 15)
        let slew = DriftCorrectionApplierSinkTests.RenderLoopSlewClock()
        let applier = DriftCorrectionApplier(
            isBluetooth: { _ in true },
            currentLatencyMs: { room.measuredLatencyMs($0) },
            writeLatencyMs: { ms, uid, persist in room.write(ms, uid, persist) },
            markCalibrationStale: { room.recordStale($0) },
            programIsSilent: { silent.ask() },
            scheduleVerify: { _ in },
            verifyClock: ManualDelayClock().clock,
            slewClock: slew.clock)

        applier.handle([
            observation("bt-a", room.observedErrorMs("bt-a")),
            observation("bt-b", room.observedErrorMs("bt-b")),
        ])
        slew.waitForFirstStep(of: applier)
        for _ in 0..<11 { slew.step() }
        #expect(room.measuredLatencyMs("bt-a") == 112)
        #expect(room.measuredLatencyMs("bt-b") == 112)
        #expect(room.staleMarks == ["bt-a"])

        slew.step()
        #expect(room.measuredLatencyMs("bt-b") == 140)
        #expect(room.measuredLatencyMs("bt-a") == 112)
        #expect(room.staleMarks == ["bt-a", "bt-b"])
        #expect(room.allWrites.filter { $0.uid == "bt-a" && $0.persist }.count == 1)
    }

    // Turns red if slewLanded flips an outstanding entry whose correction is not the slew that finished, so a re-correction started in the same window is dropped at the next gap.
    @Test func aFinishedOldSlewDoesNotMarkTheNewCorrectionLanded() {
        let room = Room([
            "bt-a": .init(measuredLatencyMs: 100, trueLatencyMs: 112),
            "bt-b": .init(measuredLatencyMs: 100, trueLatencyMs: 120),
        ])
        // Calls of music: 1 decision + 1 inline step + 10 manual steps for the
        // first window, then 1 decision + 2 inline steps + 3 manual steps for
        // the second: 18 calls, and the 19th call is the gap.
        let silent = Silence(silentFromCall: 19)
        let slew = DriftCorrectionApplierSinkTests.RenderLoopSlewClock()
        let applier = DriftCorrectionApplier(
            isBluetooth: { _ in true },
            currentLatencyMs: { room.measuredLatencyMs($0) },
            writeLatencyMs: { ms, uid, persist in room.write(ms, uid, persist) },
            markCalibrationStale: { room.recordStale($0) },
            programIsSilent: { silent.ask() },
            scheduleVerify: { _ in },
            verifyClock: ManualDelayClock().clock,
            slewClock: slew.clock)

        applier.handle([observation("bt-a", room.observedErrorMs("bt-a"))])
        slew.waitForFirstStep(of: applier)
        for _ in 0..<10 { slew.step() }
        #expect(room.measuredLatencyMs("bt-a") == 111, "1 ms of the +12 slew is left")
        #expect(room.staleMarks.isEmpty)

        // bt-a drifts again, so this window re-corrects it by +15 while bt-b
        // asks for +20. bt-b's inline step lands bt-a's OLD slew before bt-a's
        // new one has started.
        room.drift("bt-a", byMs: 14)
        applier.handle([
            observation("bt-b", room.observedErrorMs("bt-b")),
            observation("bt-a", room.observedErrorMs("bt-a")),
        ])
        slew.waitForFirstStep(of: applier)
        for _ in 0..<3 { slew.step() }
        #expect(room.measuredLatencyMs("bt-a") == 116, "4 ms of the new +15 slew are in")
        #expect(room.measuredLatencyMs("bt-b") == 105)
        #expect(room.staleMarks == ["bt-a"])

        slew.step()
        #expect(room.measuredLatencyMs("bt-a") == 127, "the gap lands the new slew's remaining 11 ms")
        #expect(room.measuredLatencyMs("bt-b") == 120)
        let lastWrite = room.allWrites.last { $0.uid == "bt-a" }
        #expect(lastWrite?.ms == 127)
        #expect(lastWrite?.persist == true)
        #expect(room.staleMarks == ["bt-a", "bt-a", "bt-b"])
    }

    // MARK: - Verify

    // Turns red if a guessed attribution goes unchecked. The applier used to
    // drop `.scheduleVerify`, which left the next periodic window — three
    // minutes later — as the only thing that could catch a wrong move.
    @Test func everyScheduledVerifyAsksTheTrackerForAnotherWindow() async throws {
        let room = Room([
            "bt-a": .init(measuredLatencyMs: 150, trueLatencyMs: 175),
            "bt-b": .init(measuredLatencyMs: 150, trueLatencyMs: 180),
        ])
        let verify = VerifyLog()
        let verifyClock = ManualDelayClock()
        let applier = applier(room, silent: alwaysSilent, verify: verify, verifyClock: verifyClock)
        applier.handle([
            .init(deviceUID: "bt-a", errorMs: 25, hostNanos: 0, isBestGuess: true),
            .init(deviceUID: "bt-b", errorMs: 30, hostNanos: 0, isBestGuess: true),
        ])
        drain(applier)
        verifyClock.fireAll()
        #expect(verify.all.map { $0.uids } == [["bt-a", "bt-b"]])
        #expect(room.allWrites.isEmpty,
                "and the guess moved nothing while it waited to be checked")
    }

    // Turns red if a verify window is asked for while the correction it has to
    // check is still moving. A slew puts in 2 ms per second of music, so that
    // window would measure a half-applied move and call a good guess wrong.
    @Test func aVerifyWaitsForItsCorrectionToLand() async throws {
        let room = Room(["bt": .init(measuredLatencyMs: 150, trueLatencyMs: 162)])
        let verify = VerifyLog()
        let verifyClock = ManualDelayClock()
        let slew = DriftCorrectionApplierSinkTests.RenderLoopSlewClock()
        let applier = DriftCorrectionApplier(
            isBluetooth: { _ in true },
            currentLatencyMs: { room.measuredLatencyMs($0) },
            writeLatencyMs: { ms, uid, persist in room.write(ms, uid, persist) },
            markCalibrationStale: { room.recordStale($0) },
            programIsSilent: { false },
            scheduleVerify: { verify.record($0, latencyMs: room.measuredLatencyMs("bt")) },
            policy: DriftCorrectionPolicy(verifyMode: .applyThenVerify),
            verifyClock: verifyClock.clock,
            slewClock: slew.clock)

        applier.handle([.init(deviceUID: "bt", errorMs: 12, hostNanos: 0, isBestGuess: true)])
        slew.waitForFirstStep(of: applier)
        #expect(verifyClock.pendingCount == 0, "no verify while the slew is still moving")
        for _ in 0..<300 where room.measuredLatencyMs("bt") != 162 { slew.step() }
        #expect(room.measuredLatencyMs("bt") == 162)
        verifyClock.fireAll()
        #expect(verify.all.map { $0.uids } == [["bt"]])
        #expect(verify.all.first?.latencyMs == 162,
                "the whole slew had landed before the verify was asked for")
    }

    // Turns red if a correction at or above the surfacing line stops reaching
    // the state a surface reads, or if the state sticks after it is cleared.
    // The ≥ 40 ms half of spec decision 6 — the user is told about a move that
    // big, and only about one that big.
    @Test func aLargeCorrectionSurfacesUntilItIsCleared() async throws {
        let room = Room([
            "bt": .init(measuredLatencyMs: 150, trueLatencyMs: 195),
            "quiet": .init(measuredLatencyMs: 150, trueLatencyMs: 162),
        ])
        let applier = applier(room, silent: alwaysSilent)
        applier.handle([observation("bt", 45), observation("quiet", 12)])
        try await waitFor { room.allWrites.count >= 2 }
        #expect(applier.surfacedCorrectionMs(forDevice: "bt") == 45)
        #expect(applier.surfacedCorrectionMs(forDevice: "quiet") == nil)
        applier.clearSurfacedCorrection(forDevice: "bt")
        try await waitFor { applier.surfacedCorrectionMs(forDevice: "bt") == nil }
        #expect(applier.surfacedCorrectionMs(forDevice: "bt") == nil)
    }
}

/// The applier driven against the REAL Bluetooth sink, rendering real samples
/// (roadmap 085 ticket 05, "done when"): a correction is a live seek of a
/// playing delay line, and what has to hold is that the audio coming out the
/// other side carries no click and skips nothing.
///
/// The sink is driven directly with synthetic cycle times, the
/// `BTSyncedSinkTests` harness style — no engine, no device, no sound.
@Suite struct DriftCorrectionApplierSinkTests {

    static let sampleRate = 48_000.0
    static let nsPerFrame = 1_000_000_000.0 / sampleRate
    static let anchorSec = 1_000
    static let anchorNanos = Int64(anchorSec) * 1_000_000_000
    static let framesPerCycle = 512
    /// 400 ms of hold, not the 100 ms the other sink suites use: a forward seek
    /// is clamped to stay ``BTDeviceSink/seekSafetyMarginMs`` (100 ms) short of
    /// the write pointer, so a shorter hold would clamp every correction here
    /// to nothing and the assertions would pass on audio that never moved.
    static let presentationDelayMs = 400

    /// A manager holding one device, anchored on `signal`.
    ///
    /// The caller MUST keep the manager alive for the whole test: its `deinit`
    /// stops every sink, which clears the anchor.
    static func anchored(on signal: [Float], uid: String = "dev-a") throws
        -> (BTSyncedSink, BTDeviceSink) {
        let manager = BTSyncedSink(
            renderSampleRate: sampleRate, channelCount: 1,
            presentationDelayMs: { presentationDelayMs })
        manager.setComposition(BTGroupComposition(airPlayPresent: true, macLocalPresent: false))
        manager.setDevices([.init(deviceID: 0, uid: uid)])
        signal.withUnsafeBufferPointer { buf in
            manager.enqueue(
                interleavedFrames: buf.baseAddress!, frameCount: signal.count,
                pts: timespec(tv_sec: anchorSec, tv_nsec: 0))
        }
        return (manager, try #require(manager.sinkForTesting(uid: uid)))
    }

    /// The applier wired to a real sink: what it writes is the device's stored
    /// measured latency, which the manager splices live (`setOffsetMs`).
    static func applier(on manager: BTSyncedSink, silent: @escaping @Sendable () -> Bool,
                        slewClock: @escaping DriftCorrectionApplier.SlewClock
                            = DriftCorrectionApplier.dispatchSlewClock)
        -> DriftCorrectionApplier {
        DriftCorrectionApplier(
            isBluetooth: { _ in true },
            currentLatencyMs: { Double(manager.offsetMs(forDeviceUID: $0)) },
            writeLatencyMs: { ms, uid, _ in manager.setOffsetMs(Int(ms), forDeviceUID: uid) },
            markCalibrationStale: { _ in },
            programIsSilent: silent,
            scheduleVerify: { _ in },
            slewClock: slewClock)
    }

    /// The applier's slew clock, stepped by the render loop instead of by
    /// time.
    ///
    /// A real timer fires a step on the applier's own queue whenever it comes
    /// round, including part-way through a `renderInterleaved` call. The seek
    /// takes the sink's state lock and holds it, and the render path only
    /// TRIES that lock — a cycle that finds it held returns silence, and a
    /// silent 512-frame chunk spliced into a sine is a full-amplitude step.
    /// Music never meets this: playback renders a cycle every 10.7 ms and
    /// steps twice a second, while these tests render one cycle per step.
    /// Running each step through `queue.sync` between two renders removes the
    /// overlap rather than tolerating it.
    fileprivate final class RenderLoopSlewClock: @unchecked Sendable {

        private let lock = NSLock()
        private var queue: DispatchQueue?
        private var tick: (@Sendable () -> Void)?

        /// What `DriftCorrectionApplier(slewClock:)` takes.
        var clock: DriftCorrectionApplier.SlewClock {
            { [self] _, queue, tick in
                lock.withLock {
                    self.queue = queue
                    self.tick = tick
                }
                return { [self] in lock.withLock { self.tick = nil } }
            }
        }

        /// Wait for the applier to arm the clock, and then for the step it
        /// takes inline while arming it. Both happen inside `handle`'s block on
        /// the applier's serial queue, and a `queue.sync` read queues behind it.
        func waitForFirstStep(of applier: DriftCorrectionApplier) {
            _ = applier.surfacedCorrectionMs(forDevice: "")
            if lock.withLock({ queue }) == nil {
                Issue.record("the applier never armed its slew clock")
            }
        }

        /// One step, finished before the caller renders again.
        func step() {
            let (queue, tick) = lock.withLock { (self.queue, self.tick) }
            guard let queue, let tick else { return }
            queue.sync(execute: tick)
        }
    }

    /// One 512-frame render cycle, `cycle` cycles after the anchor.
    static func render(_ sink: BTDeviceSink, cycle: Int) -> [Float] {
        var out = [Float](repeating: 0, count: framesPerCycle)
        let start = anchorNanos + Int64((Double(cycle * framesPerCycle) * nsPerFrame).rounded())
        out.withUnsafeMutableBufferPointer {
            _ = sink.renderInterleaved(
                into: $0, frameCount: framesPerCycle, cycleStartMonotonicNanos: start)
        }
        return out
    }

    /// Render from the anchor until the delay line releases, and return the
    /// cycle number that follows the first audible one.
    static func renderUntilAudible(_ sink: BTDeviceSink) throws -> Int {
        for cycle in 0..<200 where render(sink, cycle: cycle).contains(where: { $0 != 0 }) {
            return cycle + 1
        }
        Issue.record("the sink never released")
        return 0
    }

    static func maxStep(_ samples: [Float]) -> Float {
        zip(samples, samples.dropFirst()).map { abs($1 - $0) }.max() ?? 0
    }

    // (i) THE GAP MOVE. A correction taken in a playback gap is one move of the
    // whole error, and the ring is still anchored and released while it
    // happens — so what lands is a live seek, and the only thing between it and
    // an audible click is the delay line's crossfade. Turns red if a whole
    // correction ever reaches the output as a step bigger than the programme
    // material's own, which is what a raw splice sounds like.
    @Test func aWholeCorrectionTakenInAGapLeavesNoClickInTheOutput() throws {
        let sine = (0..<400_000).map {
            Float(sin(2 * Double.pi * 1_000 * Double($0) / Self.sampleRate))
        }
        let (manager, sink) = try Self.anchored(on: sine)
        defer { manager.stop() }
        let applier = Self.applier(on: manager, silent: { true })

        var cycle = try Self.renderUntilAudible(sink)
        for _ in 0..<10 { _ = Self.render(sink, cycle: cycle); cycle += 1 }
        // The cycle the seek splices into has to be in `out`, or the step
        // across the splice is the one thing here nothing measures.
        var out = Self.render(sink, cycle: cycle)
        cycle += 1

        applier.handle([.init(deviceUID: "dev-a", errorMs: 20, hostNanos: 0, isBestGuess: false)])
        // A gap correction arms no clock, so it is not the seam above that
        // keeps it clear of a render — this read is. The whole move happens
        // inside `handle`'s block on the applier's own serial queue, and a
        // `queue.sync` read of applier state queues behind it.
        _ = applier.surfacedCorrectionMs(forDevice: "dev-a")
        for _ in 0..<20 {
            out += Self.render(sink, cycle: cycle)
            cycle += 1
        }

        #expect(manager.offsetMs(forDeviceUID: "dev-a") == 20,
                "one move of the whole 20 ms, not a slew")
        // The equal-power pair can sum to √2 where the two sides correlate, and
        // the fade envelope adds a few percent — the same ceiling
        // `BTSyncedSinkTests` splice assertions use. A real click is a step of
        // order the full amplitude, some fifteen times a 1 kHz sine's own.
        #expect(Self.maxStep(out) <= Self.maxStep(sine) * 1.5,
                "step \(Self.maxStep(out)) vs source \(Self.maxStep(sine))")
    }

    /// Drive a whole slew: twelve one-millisecond seeks arriving mid-playback
    /// while the sink renders, one between each pair of render cycles.
    /// Returns everything rendered from the first audible cycle on.
    static func renderThroughASlew(errorMs: Double, on signal: [Float]) throws -> [Float] {
        let (manager, sink) = try anchored(on: signal)
        defer { manager.stop() }
        let clock = RenderLoopSlewClock()
        let applier = applier(on: manager, silent: { false }, slewClock: clock.clock)

        var cycle = try renderUntilAudible(sink)
        var out = render(sink, cycle: cycle)
        cycle += 1

        applier.handle(
            [.init(deviceUID: "dev-a", errorMs: errorMs, hostNanos: 0, isBestGuess: false)])
        clock.waitForFirstStep(of: applier)
        // A step is written to the sink, not to the ring, so it is the render
        // ABOVE the next step that consumes it — which is why the loop renders
        // first and steps second. The 300-iteration bound is a hang-stop, not
        // a deadline: at one step a pass, twelve of them end it.
        for _ in 0..<300 {
            out += render(sink, cycle: cycle)
            cycle += 1
            if manager.offsetMs(forDeviceUID: "dev-a") == Int(errorMs) { break }
            clock.step()
        }
        #expect(manager.offsetMs(forDeviceUID: "dev-a") == Int(errorMs), "the slew completed")
        return out
    }

    // (ii) THE SLEW, HEARD. A dozen seeks land in the middle of the programme,
    // one between each pair of render cycles, each with its own crossfade —
    // and each fade is over inside the cycle that starts it, the fade being
    // 5 ms (240 frames) against a 512-frame cycle. Turns red if any of that
    // reaches the output as a step bigger than the programme material's own —
    // the same ceiling and the same reasoning as the gap move above, applied to
    // the case the slew exists for.
    @Test func aSlewLeavesNoStepBiggerThanTheProgrammesOwn() throws {
        let sine = (0..<400_000).map {
            Float(sin(2 * Double.pi * 1_000 * Double($0) / Self.sampleRate))
        }
        let out = try Self.renderThroughASlew(errorMs: 12, on: sine)
        #expect(Self.maxStep(out) <= Self.maxStep(sine) * 1.5,
                "step \(Self.maxStep(out)) vs source \(Self.maxStep(sine))")
    }

    // (ii) THE SLEW, COUNTED. The signal's value IS its own position, so the
    // output says exactly how far the timeline travelled: one frame per frame
    // played, plus the 576 frames (12 ms at 48 kHz) the correction took out of
    // it. Turns red if a step seeks the wrong way, or lands twice, or is eaten
    // by a clamp — all of which leave the arithmetic short or long.
    //
    // Per-SAMPLE ordering is deliberately not asserted here, and cannot be: the
    // crossfade is equal-power, so mid-fade the two sides sum to as much as √2,
    // and on a ramp — whose samples are large numbers, not a zero-mean
    // waveform — that bulge dwarfs the 48-frame step and reads as the output
    // going backwards. The test above is where continuity is judged, on
    // material the fade was designed for.
    @Test func aSlewTakesExactlyTheCorrectionOutOfTheTimeline() throws {
        let ramp = (0..<400_000).map { Float($0 + 1) }
        let out = try Self.renderThroughASlew(errorMs: 12, on: ramp)
        let played = Double(out.count)
        let first = try #require(out.first)
        let last = try #require(out.last)
        let advanced = Double(last - first)
        // A render cycle of margin rather than an exact match: what this is
        // here to catch — a step seeking the wrong way, landing twice, or
        // eaten by a clamp — is off by a whole 48-frame step at the least.
        #expect(abs(advanced - (played - 1) - 576) <= Double(Self.framesPerCycle),
                "advanced \(advanced) over \(played) samples played")
    }
}

/// `bt_sync:drift_corrected` against the shared doc's promise: sent after the
/// move lands, never before. Nested under ``SerializedSharedState`` because
/// `Analytics.install(_:consent:)` is process-global.
extension SerializedSharedState {

@Suite struct DriftCorrectionApplierAnalyticsTests {

    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(String, [String: String])] = []
        func append(_ name: String, _ properties: [String: String]) {
            lock.withLock { items.append((name, properties)) }
        }
        /// The applier suites above run in parallel with this one and their
        /// corrections land in this sink too. None of them moves 100 ms or
        /// more, so that bucket is this test's alone.
        var mine: [[String: String]] {
            lock.withLock {
                items.filter { $0.0 == "bt_sync:drift_corrected" && $0.1["magnitude_ms_bucket"] == "100+" }
                    .map(\.1)
            }
        }
    }

    private final class Latency: @unchecked Sendable {
        private let lock = NSLock()
        private var ms = 150.0
        var value: Double {
            get { lock.withLock { ms } }
            set { lock.withLock { ms = newValue } }
        }
    }

    // Turns red if the slew's event goes out when the slew STARTS rather than
    // when it lands. Stepped by hand, so no timing decides the result.
    @Test func aSlewReportsItsCorrectionOnlyOnceItHasLanded() {
        let events = Events()
        Analytics.install(Analytics.Sink(capture: { events.append($0, $1) },
                                         captureError: { _, _ in },
                                         consentChanged: { _ in }), consent: true)
        defer { Analytics.install(nil, consent: false) }

        let latency = Latency()
        let clock = DriftCorrectionApplierSinkTests.RenderLoopSlewClock()
        let applier = DriftCorrectionApplier(
            isBluetooth: { _ in true },
            currentLatencyMs: { _ in latency.value },
            writeLatencyMs: { ms, _, _ in latency.value = ms },
            markCalibrationStale: { _ in },
            programIsSilent: { false },
            scheduleVerify: { _ in },
            slewClock: clock.clock)

        applier.handle([.init(deviceUID: "C4-38-75-0E-BF-4A:output", errorMs: 120,
                              hostNanos: 0, isBestGuess: false)])
        clock.waitForFirstStep(of: applier)
        for _ in 0..<118 { clock.step() }
        #expect(latency.value == 269, "one step short of the whole 120 ms")
        #expect(events.mine.isEmpty, "the slew has not landed yet")

        clock.step()
        #expect(latency.value == 270)
        #expect(events.mine == [[
            "action": "correct", "placement": "slew",
            "magnitude_ms_bucket": "100+", "surfaced": "true",
        ]])
    }
}

} // extension SerializedSharedState
