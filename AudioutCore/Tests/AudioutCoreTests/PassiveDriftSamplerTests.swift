import AirPlayEngine
import Foundation
import ProbeKit
import Testing
@testable import AudioutCore

/// Roadmap 085 ticket 03: attribution of correlation peaks to speakers, and the
/// loop that feeds it. Synthetic scenes only — no mic, no devices.
@Suite struct PassiveDriftSamplerTests {

    /// SplitMix64 — a seed pins the scene, so a failure is reproducible.
    private struct SeededRNG: RandomNumberGenerator {
        private var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private static let rate = 16_000.0

    /// Broadband program audio: the one thing music has to be for any of this
    /// to work, and what the correlator's suitability checks demand.
    private static func program(seconds: Double, seed: UInt64 = 7) -> [Float] {
        var rng = SeededRNG(seed: seed)
        return (0..<Int(seconds * rate)).map { _ in Float.random(in: -0.5...0.5, using: &rng) }
    }

    /// What the mic hears: every speaker playing the same program, each at its
    /// own delay.
    private static func capture(of reference: [Float], delaysMs: [Double],
                                tailSeconds: Double = 300.0 / 1_000) -> [Float] {
        var out = [Float](repeating: 0, count: reference.count + Int(tailSeconds * rate))
        for delayMs in delaysMs {
            let delay = Int((delayMs / 1000 * rate).rounded())
            for i in 0..<reference.count where delay + i < out.count {
                out[delay + i] += reference[i] * 0.6
            }
        }
        return out
    }

    private static func sampler(_ baselines: [PassiveDriftSampler.Baseline])
        -> PassiveDriftSampler {
        var sampler = PassiveDriftSampler(baselines: baselines)
        // Narrower than the 120 ms product default so two synthetic speakers
        // 120 ms apart cannot sit inside each other's search window.
        sampler.searchHalfWidthMs = 30
        return sampler
    }

    private static func analyze(_ sampler: inout PassiveDriftSampler,
                                delaysMs: [Double],
                                hostNanos: Int64 = 1_000) -> PassiveDriftSampler.Outcome {
        let reference = program(seconds: 1)
        return sampler.analyze(reference: reference, referenceRate: rate,
                               capture: capture(of: reference, delaysMs: delaysMs),
                               captureRate: rate, hostNanos: hostNanos)
    }

    private static func bluetooth(_ uid: String, _ ms: Double) -> PassiveDriftSampler.Baseline {
        .init(deviceUID: uid, kind: .bluetooth, expectedDelayMs: ms)
    }

    // MARK: -

    /// THE DEFECT. Attribution is the whole reason this ticket exists: if the
    /// moved peak is matched to the wrong baseline, the tracker corrects a
    /// speaker that was in sync and pushes the one that jumped further out.
    @Test func oneMovedPeakIsAttributedToThatSpeakerAlone() throws {
        var sampler = Self.sampler([Self.bluetooth("A", 60), Self.bluetooth("B", 180)])
        let outcome = Self.analyze(&sampler, delaysMs: [60, 200], hostNanos: 42)
        guard case .observations(let observations) = outcome else {
            Issue.record("expected observations, got \(outcome)")
            return
        }
        #expect(observations.count == 2)
        let a = try #require(observations.first { $0.deviceUID == "A" })
        let b = try #require(observations.first { $0.deviceUID == "B" })
        #expect(abs(a.errorMs) < 2, "the speaker that did not move reads ~0")
        #expect(abs(b.errorMs - 20) < 2, "B sounded 20 ms late")
        #expect(b.isBestGuess == false, "one peak moved: the match is unambiguous")
        #expect(b.hostNanos == 42)
    }

    /// THE DEFECT. Two speakers that each moved onto a peak of their own could
    /// equally have moved onto each other's. The assignment is the likeliest
    /// of several, and a correction taken on it without a verify moves both
    /// speakers the wrong way (spec decision 7).
    @Test func twoSpeakersThatBothMovedAreMatchedByGuess() {
        var sampler = Self.sampler([Self.bluetooth("A", 60), Self.bluetooth("B", 180)])
        let outcome = Self.analyze(&sampler, delaysMs: [85, 195])
        guard case .observations(let observations) = outcome else {
            Issue.record("expected observations, got \(outcome)")
            return
        }
        #expect(observations.count == 2)
        #expect(observations.allSatisfy { $0.isBestGuess })
    }

    /// THE DEFECT. A speaker left with no peak at all, because the one nearest
    /// it went to another speaker, is the same ambiguity seen from the other
    /// side: the speaker that DID take that peak may be sitting on the wrong
    /// one.
    @Test func aSpeakerLeftWithNoPeakMakesTheOtherMatchAGuess() {
        var sampler = Self.sampler([Self.bluetooth("A", 60), Self.bluetooth("B", 100)])
        let outcome = Self.analyze(&sampler, delaysMs: [85, 120])
        guard case .observations(let observations) = outcome else {
            Issue.record("expected observations, got \(outcome)")
            return
        }
        #expect(observations.map { $0.deviceUID } == ["B"], "A was left unmatched")
        #expect(observations.first?.isBestGuess == true)
    }

    /// THE DEFECT. A mic that cannot hear the speakers must go quiet, and it
    /// must never emit a delta on the way there — a correction computed from
    /// an unusable window moves a speaker on noise.
    @Test func unusableWindowsDisableTrackingAndNeverEmit() {
        var sampler = Self.sampler([Self.bluetooth("A", 60)])
        let silence = [Float](repeating: 0, count: Int(Self.rate))
        for window in 1...PassiveDriftSampler.blindAfterUnusableWindows {
            let outcome = sampler.analyze(reference: silence, referenceRate: Self.rate,
                                          capture: silence, captureRate: Self.rate,
                                          hostNanos: 0)
            #expect(outcome == .unusable(.referenceTooQuiet))
            #expect(sampler.isBlind == (window == PassiveDriftSampler.blindAfterUnusableWindows))
        }
        #expect(Self.analyze(&sampler, delaysMs: [60]) == .blind,
                "a blind sampler measures nothing until it is re-armed")
        sampler.reArm()
        #expect(sampler.isBlind == false)
    }

    /// THE DEFECT (spec decision 13). An AirPlay or Cast receiver runs on the
    /// room reference clock and cannot drift, so a peak of one that is off
    /// baseline measures the MIC. Correcting that device would fight the
    /// reference clock, and leaving the offset in would push every Bluetooth
    /// speaker by the amount the mic moved.
    @Test func anAirPlayPeakCalibratesTheMicAndIsNeverCorrected() {
        var sampler = Self.sampler([
            Self.bluetooth("bt", 60),
            .init(deviceUID: "homepod", kind: .homePod, expectedDelayMs: 180),
        ])
        // The mic moved ~5 m further away: every arrival is 15 ms later.
        let outcome = Self.analyze(&sampler, delaysMs: [75, 195])
        guard case .observations(let observations) = outcome else {
            Issue.record("expected observations, got \(outcome)")
            return
        }
        #expect(observations.map(\.deviceUID) == ["bt"], "the anchor is read-only")
        #expect(abs(observations[0].errorMs) < 2,
                "the anchor's own deviation is the mic offset, taken out of the BT error")
        #expect(abs((sampler.baselines.first { $0.deviceUID == "bt" }?.expectedDelayMs ?? 0) - 75) < 2,
                "the mic offset is folded into the baselines")
    }

    /// THE DEFECT (spec decision 8). The Mac has no motion sensor, so a mic
    /// that was moved looks exactly like every speaker jumping at once. Acting
    /// on it would trim every speaker by the mic's displacement and leave the
    /// room genuinely out of sync.
    @Test func everySpeakerShiftedTogetherRebaselinesInsteadOfCorrecting() {
        var sampler = Self.sampler([Self.bluetooth("A", 60), Self.bluetooth("B", 180)])
        let outcome = Self.analyze(&sampler, delaysMs: [75, 195])
        guard case .rebaselined(let shiftMs) = outcome else {
            Issue.record("expected a re-baseline, got \(outcome)")
            return
        }
        #expect(abs(shiftMs - 15) < 2)
        #expect(sampler.baselines.allSatisfy { $0.expectedDelayMs > 70 })
    }

    /// THE DEFECT (live, 2026-09-13): two speakers the user had trimmed into
    /// sync by ear arrive as ONE peak. Nearest-baseline assignment gave it to
    /// one of them and corrected that speaker 11.5 ms out of the sync the
    /// user had just set. A merged arrival is the sync point, not drift.
    @Test func speakersArrivingTogetherAreTakenAsTheSyncPointAndNeverCorrected() {
        var sampler = Self.sampler([Self.bluetooth("A", 60), Self.bluetooth("B", 80)])
        let outcome = Self.analyze(&sampler, delaysMs: [55])
        guard case .merged(let deviceUIDs, let delayMs) = outcome else {
            Issue.record("expected a merged arrival, got \(outcome)")
            return
        }
        #expect(deviceUIDs == ["A", "B"])
        #expect(abs(delayMs - 55) < 2)
        #expect(sampler.baselines.allSatisfy { abs($0.expectedDelayMs - 55) < 2 })
        // The next window measures against the sync point: the same arrival
        // is "aligned", and only a speaker that leaves it is an observation.
        let next = Self.analyze(&sampler, delaysMs: [55])
        #expect(next == .merged(deviceUIDs: ["A", "B"], delayMs: delayMs)
                || next == .observations([]))
    }
}

/// The tracker end to end: the retained program out of ``ReferenceAudioRing``,
/// a mic capture beside it, and the pts arithmetic that has to put the two on
/// one timeline.
@Suite struct PassiveDriftTrackerTests {

    /// A recorder whose `start()` feeds the ring — the tracker arms the ring
    /// just before it, so this is the race-free moment to put program audio in.
    private final class FeedingRecorder: MicProbeRecording, @unchecked Sendable {
        let rate: Double
        let startNanos: Int64
        let scene: @Sendable () -> [Float]
        let feed: @Sendable () -> Void
        init(rate: Double, startNanos: Int64,
             scene: @escaping @Sendable () -> [Float],
             feed: @escaping @Sendable () -> Void) {
            self.rate = rate
            self.startNanos = startNanos
            self.scene = scene
            self.feed = feed
        }
        func start() throws -> Double { feed(); return rate }
        func stop() -> [Float] { scene() }
        var firstSampleHostNanos: Int64? { startNanos }
    }

    private struct WaitTimedOut: Error, CustomStringConvertible {
        let description: String
    }

    /// Wait for something the tracker itself reports rather than for a fixed
    /// stretch of wall clock. The ceiling is a hang-stop: a machine sharing its
    /// cores with three other test runs takes longer and still passes, and only
    /// a tracker that never gets there fails.
    private static func waitUntil(_ what: String, seconds: Double = 30,
                                  _ isDone: () -> Bool) async throws {
        await SuiteWait.until(what, timeout: seconds, isDone)
        guard isDone() else {
            throw WaitTimedOut(
                description: "waited \(seconds) s for \(what) and it never happened")
        }
    }

    /// THE DEFECT. The alignment arithmetic is this side's job per the
    /// correlator's contract: if the reference slice does not start at the
    /// mic's own first sample, or the ring's interleaved S16LE is unpacked
    /// wrongly, every measured delay is biased and every correction is wrong
    /// by the same amount.
    @Test func aDelayedSpeakerInTheRingProducesAnAttributedObservation() async throws {
        let rate = Double(PCMFormat.airplay.sampleRate)
        let startNanos: Int64 = 500 * 1_000_000_000
        let frames = Int(rate)                 // one second of program
        let delayFrames = Int(0.120 * rate)    // heard 120 ms after it was sent

        var state: UInt64 = 99
        var mono = [Float](repeating: 0, count: frames)
        var pcm = Data(count: frames * 2 * MemoryLayout<Int16>.size)
        pcm.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            let samples = buffer.bindMemory(to: Int16.self)
            for frame in 0..<frames {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                let value = Int16(truncatingIfNeeded: Int(state >> 33) % 12_000 - 6_000)
                samples[frame * 2] = value
                samples[frame * 2 + 1] = value
                mono[frame] = Float(value) / 32_768
            }
        }
        var scene = [Float](repeating: 0, count: frames)
        for i in 0..<(frames - delayFrames) { scene[delayFrames + i] = mono[i] * 0.6 }

        let ring = ReferenceAudioRing()
        let observations = UncheckedBox<[DriftCorrectionPolicy.Observation]>([])
        let program = pcm
        let delays = ManualDelayClock()
        let tracker = PassiveDriftTracker(
            ring: ring,
            // The ring retains nothing until the window arms it: feeding from
            // `start()`, which the tracker calls just after arming, puts the
            // program in while the window is open.
            makeRecorder: {
                FeedingRecorder(rate: rate, startNanos: startNanos,
                                scene: { scene },
                                feed: { ring.append(program, pts: timespec(tv_sec: 500, tv_nsec: 0)) })
            },
            permissionIsGranted: { true },
            delayClock: delays.queueHoppingClock,
            onObservations: { observations.value = $0 })
        // Baseline 100 ms; the speaker is heard at 120 ms.
        tracker.setBaselines([PassiveDriftSampler.Baseline(
            deviceUID: "bt", kind: .bluetooth, expectedDelayMs: 100)])

        // .reconnect now waits 15 s inside the tracker before its window, so
        // an immediate-window test uses .verify instead.
        tracker.trigger(.verify)
        // Reading a queue-synchronised property waits for the window to open;
        // firing the clock then closes it.
        _ = tracker.isBlind
        delays.fireAll()
        try await Self.waitUntil("an observation") { !observations.value.isEmpty }

        let emitted = try #require(observations.value.first)
        #expect(emitted.deviceUID == "bt")
        #expect(abs(emitted.errorMs - 20) < 2, "120 ms heard against a 100 ms baseline")
        #expect(emitted.hostNanos == startNanos)
    }

    /// THE DEFECT. Going blind cancels the periodic timer; a re-calibration
    /// re-arms the sampler but used to leave the timer dead, so after one blind
    /// spell the tracker only ever sampled on an event trigger — for the rest
    /// of the session.
    @Test func reArmingAfterABlindSpellRestartsPeriodicSampling() async throws {
        let rate = Double(PCMFormat.airplay.sampleRate)
        let startNanos: Int64 = 500 * 1_000_000_000
        let frames = Int(rate)
        let delayFrames = Int(0.120 * rate)

        var state: UInt64 = 99
        var mono = [Float](repeating: 0, count: frames)
        var pcm = Data(count: frames * 2 * MemoryLayout<Int16>.size)
        pcm.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            let samples = buffer.bindMemory(to: Int16.self)
            for frame in 0..<frames {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                let value = Int16(truncatingIfNeeded: Int(state >> 33) % 12_000 - 6_000)
                samples[frame * 2] = value
                samples[frame * 2 + 1] = value
                mono[frame] = Float(value) / 32_768
            }
        }
        var heard = [Float](repeating: 0, count: frames)
        for i in 0..<(frames - delayFrames) { heard[delayFrames + i] = mono[i] * 0.6 }
        let silence = [Float](repeating: 0, count: frames)

        let ring = ReferenceAudioRing()
        let program = pcm
        // The mic hears nothing until the re-arm, so the first windows are
        // unusable and the tracker goes blind.
        let micIsDeaf = UncheckedBox<Bool>(true)
        let observations = UncheckedBox<[DriftCorrectionPolicy.Observation]>([])
        let periodic = HandDrivenPeriodicClock()
        let delays = ManualDelayClock()
        let tracker = PassiveDriftTracker(
            ring: ring,
            intervalSeconds: 100,
            firstWindowSeconds: 10,
            makeRecorder: {
                FeedingRecorder(rate: rate, startNanos: startNanos,
                                scene: { micIsDeaf.value ? silence : heard },
                                feed: { ring.append(program, pts: timespec(tv_sec: 500, tv_nsec: 0)) })
            },
            permissionIsGranted: { true },
            isNearMiss: { _, _ in false },
            periodicClock: periodic.clock,
            delayClock: delays.queueHoppingClock,
            onObservations: { observations.value = $0 })
        let baseline = PassiveDriftSampler.Baseline(
            deviceUID: "bt", kind: .bluetooth, expectedDelayMs: 100)
        tracker.setBaselines([baseline])
        tracker.start()

        // Each window is closed and counted before the next trigger, since a
        // trigger landing on a window in flight is dropped. .verify takes its
        // window immediately; .reconnect waits 15 s.
        for window in 1...PassiveDriftSampler.blindAfterUnusableWindows {
            tracker.trigger(.verify)
            _ = tracker.isBlind
            delays.fireAll()
            try await Self.waitUntil("unusable window \(window)") {
                tracker.consecutiveUnusableWindows >= window
            }
        }
        #expect(tracker.isBlind, "unusable windows should have gone quiet")

        micIsDeaf.value = false
        tracker.setBaselines([baseline])
        _ = tracker.isBlind
        // No trigger from here on: only the periodic timer can open this window.
        periodic.advance(to: 10)
        try #require(delays.pendingCount == 1, "periodic sampling never resumed after the re-arm")
        delays.fireAll()
        try await Self.waitUntil("the periodic window's observation") { !observations.value.isEmpty }
        #expect(observations.value.first?.deviceUID == "bt")
    }

    /// A silent-mic program buffer shared by the cadence tests below: real
    /// program audio in the ring, a mic that never hears it, so every window
    /// comes back unusable without the tracker going blind mid-test.
    private static func silenceProgram(rate: Double) -> (ring: ReferenceAudioRing, program: Data) {
        let frames = Int(rate)
        var state: UInt64 = 99
        var pcm = Data(count: frames * 2 * MemoryLayout<Int16>.size)
        pcm.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            let samples = buffer.bindMemory(to: Int16.self)
            for frame in 0..<frames {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                let value = Int16(truncatingIfNeeded: Int(state >> 33) % 12_000 - 6_000)
                samples[frame * 2] = value
                samples[frame * 2 + 1] = value
            }
        }
        return (ReferenceAudioRing(), pcm)
    }

    /// The periodic timer, stepped by hand: `advance(to:)` runs every fire
    /// due by then on the tracker's queue and returns once they have run, so
    /// a busy suite can never slip a fire in before the test looks.
    private final class HandDrivenPeriodicClock: @unchecked Sendable {
        private let lock = NSLock()
        private var queue: DispatchQueue?
        private var fire: (@Sendable () -> Void)?
        private var nowSeconds = 0.0
        private var nextFireSeconds = 0.0
        private var intervalSeconds = 0.0

        /// What `PassiveDriftTracker(periodicClock:)` takes.
        var clock: PassiveDriftTracker.PeriodicClock {
            { [self] firstSeconds, intervalSeconds, queue, fire in
                lock.withLock {
                    self.queue = queue
                    self.fire = fire
                    self.nextFireSeconds = nowSeconds + firstSeconds
                    self.intervalSeconds = intervalSeconds
                }
                return { [self] in lock.withLock { self.fire = nil } }
            }
        }

        func advance(to seconds: Double) {
            while true {
                let due: (DispatchQueue, @Sendable () -> Void)? = lock.withLock {
                    guard let queue, let fire, nextFireSeconds <= seconds else {
                        nowSeconds = seconds
                        return nil
                    }
                    nowSeconds = nextFireSeconds
                    nextFireSeconds += intervalSeconds
                    return (queue, fire)
                }
                guard let due else { return }
                due.0.sync(execute: due.1)
            }
        }
    }

    /// THE DEFECT. The first window used to land at the periodic interval
    /// itself (decision 18 wants a window soon after start, then far apart),
    /// or the periodic timer kept firing every interval from the start
    /// instead of just once inside the test window.
    @Test func firstWindowRunsAtTheStartDelayThenNothingUntilThePeriodicInterval() async throws {
        let rate = Double(PCMFormat.airplay.sampleRate)
        let startNanos: Int64 = 500 * 1_000_000_000
        let (ring, program) = Self.silenceProgram(rate: rate)
        let silence = [Float](repeating: 0, count: Int(rate))
        let windowCount = UncheckedBox<Int>(0)
        let clock = HandDrivenPeriodicClock()
        let delays = ManualDelayClock()
        let tracker = PassiveDriftTracker(
            ring: ring,
            intervalSeconds: 10,
            firstWindowSeconds: 1,
            makeRecorder: {
                windowCount.value += 1
                return FeedingRecorder(rate: rate, startNanos: startNanos,
                                scene: { silence },
                                feed: { ring.append(program, pts: timespec(tv_sec: 500, tv_nsec: 0)) })
            },
            permissionIsGranted: { true },
            periodicClock: clock.clock,
            delayClock: delays.queueHoppingClock,
            onObservations: { _ in })
        tracker.setBaselines([PassiveDriftSampler.Baseline(
            deviceUID: "bt", kind: .bluetooth, expectedDelayMs: 100)])
        tracker.start()
        // A read goes through the tracker's queue, so it returns only once
        // start() has armed the clock.
        _ = tracker.isBlind

        clock.advance(to: 1)
        #expect(windowCount.value == 1,
                "exactly one window inside the first interval — got \(windowCount.value)")

        // The first window has to finish before another can start; its
        // unusable verdict is the sign it has.
        delays.fireAll()
        try await Self.waitUntil("the first window to finish") {
            tracker.consecutiveUnusableWindows == 1
        }
        clock.advance(to: 10.9)
        #expect(windowCount.value == 1,
                "no second window before the periodic interval — got \(windowCount.value)")

        clock.advance(to: 11)
        #expect(windowCount.value == 2,
                "the second window lands at the periodic interval — got \(windowCount.value)")
    }

    /// THE DEFECT. Every clock step used to take its own window; the rate
    /// limit caps one window per speaker per minute.
    @Test func clockStepsOnOneSpeakerTakeAtMostOneWindowPerMinute() async throws {
        let rate = Double(PCMFormat.airplay.sampleRate)
        let startNanos: Int64 = 500 * 1_000_000_000
        let (ring, program) = Self.silenceProgram(rate: rate)
        let silence = [Float](repeating: 0, count: Int(rate))
        let windowCount = UncheckedBox<Int>(0)
        let now = UncheckedBox<Double>(0)
        let delays = ManualDelayClock()
        let tracker = PassiveDriftTracker(
            ring: ring,
            intervalSeconds: 1000,
            firstWindowSeconds: 1000,
            makeRecorder: {
                windowCount.value += 1
                return FeedingRecorder(rate: rate, startNanos: startNanos,
                                scene: { silence },
                                feed: { ring.append(program, pts: timespec(tv_sec: 500, tv_nsec: 0)) })
            },
            permissionIsGranted: { true },
            now: { now.value },
            delayClock: delays.queueHoppingClock,
            onObservations: { _ in })
        tracker.setBaselines([PassiveDriftSampler.Baseline(
            deviceUID: "bt", kind: .bluetooth, expectedDelayMs: 100)])

        // `trigger` hands the step to the tracker's own queue; reading a
        // queue-synchronised property waits for that queue, so every step is
        // handled — and counted — at the clock value it was sent with. Fixed
        // sleeps here instead made the whole test flake under load.
        func step(_ uid: String, at seconds: Double) {
            now.value = seconds
            tracker.trigger(.clockJump(uid: uid))
            _ = tracker.isBlind
        }
        // A window still in flight skips the next step for its own reason, so
        // each window is closed out before the step that tests the rate limit.
        // The mic hears silence, so every window ends unusable and the
        // tracker's own count says when it is done.
        func waitForWindow(_ count: Int) async throws {
            delays.fireAll()
            try await Self.waitUntil("window \(count) to finish") {
                tracker.consecutiveUnusableWindows >= count
            }
        }

        step("A", at: 0)
        #expect(windowCount.value == 1, "the first step takes a window")
        try await waitForWindow(1)

        step("A", at: 30)
        #expect(windowCount.value == 1, "the t=30 step should have been rate-limited")

        step("A", at: 61)
        #expect(windowCount.value == 2, "60 s after its last window the speaker may take another")
        try await waitForWindow(2)

        step("B", at: 61)
        #expect(windowCount.value == 3, "a different speaker has its own limit")
    }

    /// THE DEFECT. A reconnecting speaker's pacing clock keeps stepping while
    /// the sink re-buffers — up to 42 s on a Sonos Move — and the first of
    /// those steps passed the rate limit, because nothing had used that
    /// speaker's allowance in a minute. That window measured a sink that was
    /// not rendering yet, spent one of the five that blind the mic, and on a
    /// Move the burst marked the link bad as well, so the deliberate reconnect
    /// window landed inside the same burst and was wasted too. Delete the
    /// settling suppression and the first two counts below go to 1 and 2.
    @Test func aReconnectingSpeakersClockStepsWaitForItsSettledWindow() async throws {
        let rate = Double(PCMFormat.airplay.sampleRate)
        let startNanos: Int64 = 500 * 1_000_000_000
        let (ring, program) = Self.silenceProgram(rate: rate)
        let silence = [Float](repeating: 0, count: Int(rate))
        let windowCount = UncheckedBox<Int>(0)
        let now = UncheckedBox<Double>(0)
        // On this clock B's window closes at 4 s and A's settled reconnect
        // window opens at 15 s, after it.
        let delays = ManualDelayClock()
        let tracker = PassiveDriftTracker(
            ring: ring,
            windowSeconds: 4,
            intervalSeconds: 1000,
            firstWindowSeconds: 1000,
            reconnectDelaySeconds: 15,
            makeRecorder: {
                windowCount.value += 1
                return FeedingRecorder(rate: rate, startNanos: startNanos,
                                scene: { silence },
                                feed: { ring.append(program, pts: timespec(tv_sec: 500, tv_nsec: 0)) })
            },
            permissionIsGranted: { true },
            now: { now.value },
            isNearMiss: { _, _ in false },
            delayClock: delays.queueHoppingClock,
            onObservations: { _ in })
        tracker.setBaselines([PassiveDriftSampler.Baseline(
            deviceUID: "bt", kind: .bluetooth, expectedDelayMs: 100)])

        // Reading a queue-synchronised property waits for the trigger already
        // handed to the tracker's queue.
        func send(_ reason: PassiveDriftTracker.Trigger, at seconds: Double) {
            now.value = seconds
            tracker.trigger(reason)
            _ = tracker.isBlind
        }

        send(.reconnect(uid: "A"), at: 0)
        #expect(windowCount.value == 0, "the reconnect window is deliberately delayed")

        send(.clockJump(uid: "A"), at: 1)
        #expect(windowCount.value == 0, "a step from a sink still re-buffering takes no window")

        send(.clockJump(uid: "B"), at: 1)
        #expect(windowCount.value == 1, "another speaker's steps are untouched by A's reconnect")
        delays.advance(by: 4)
        try await Self.waitUntil("B's window to finish") {
            tracker.consecutiveUnusableWindows >= 1
        }

        delays.advance(by: 11)
        try await Self.waitUntil("A's delayed reconnect window") { windowCount.value == 2 }
        // The window opened before the count moved but schedules its close
        // just after; draining the queue lets that land before the clock moves.
        _ = tracker.isBlind
        delays.advance(by: 4)
        try await Self.waitUntil("the reconnect window to finish") {
            tracker.consecutiveUnusableWindows >= 2
        }

        send(.clockJump(uid: "A"), at: 2)
        #expect(windowCount.value == 3, "a step after the settled window is served normally")
    }

    /// Turns red if a reconnect's delayed work item clears `reconnectSettlingUntil` without checking that it is still the deadline that reconnect set.
    /// A speaker reconnects at 0 s and again at 10 s; the first item fires at
    /// 15 s, and the step at 20 s must still take no window (the count goes
    /// 1 to 2 on the old code).
    @Test func aSecondReconnectKeepsItsOwnSettlingWindow() async throws {
        let rate = Double(PCMFormat.airplay.sampleRate)
        let startNanos: Int64 = 500 * 1_000_000_000
        let (ring, program) = Self.silenceProgram(rate: rate)
        let silence = [Float](repeating: 0, count: Int(rate))
        let windowCount = UncheckedBox<Int>(0)
        let now = UncheckedBox<Double>(0)
        let delays = ManualDelayClock()
        let tracker = PassiveDriftTracker(
            ring: ring,
            windowSeconds: 4,
            intervalSeconds: 1000,
            firstWindowSeconds: 1000,
            reconnectDelaySeconds: 15,
            makeRecorder: {
                windowCount.value += 1
                return FeedingRecorder(rate: rate, startNanos: startNanos,
                                scene: { silence },
                                feed: { ring.append(program, pts: timespec(tv_sec: 500, tv_nsec: 0)) })
            },
            permissionIsGranted: { true },
            now: { now.value },
            isNearMiss: { _, _ in false },
            delayClock: delays.queueHoppingClock,
            onObservations: { _ in })
        tracker.setBaselines([PassiveDriftSampler.Baseline(
            deviceUID: "bt", kind: .bluetooth, expectedDelayMs: 100)])

        func send(_ reason: PassiveDriftTracker.Trigger, at seconds: Double) {
            now.value = seconds
            tracker.trigger(reason)
            _ = tracker.isBlind
        }

        send(.reconnect(uid: "A"), at: 0)
        delays.advance(by: 10)
        send(.reconnect(uid: "A"), at: 10)
        #expect(windowCount.value == 0, "both reconnect windows are deliberately delayed")

        now.value = 15
        delays.advance(by: 5)
        try await Self.waitUntil("the first reconnect's delayed window") { windowCount.value == 1 }
        _ = tracker.isBlind
        delays.advance(by: 4)
        try await Self.waitUntil("the first reconnect window to finish") {
            tracker.consecutiveUnusableWindows >= 1
        }

        send(.clockJump(uid: "A"), at: 20)
        #expect(windowCount.value == 1, "a step inside the second reconnect's settling takes no window")

        now.value = 25
        delays.advance(by: 6)
        try await Self.waitUntil("the second reconnect's delayed window") { windowCount.value == 2 }
        _ = tracker.isBlind
        delays.advance(by: 4)
        try await Self.waitUntil("the second reconnect window to finish") {
            tracker.consecutiveUnusableWindows >= 2
        }

        send(.clockJump(uid: "A"), at: 30)
        #expect(windowCount.value == 3, "the second reconnect's own window ends the suppression")
    }

    /// THE DEFECT. The clear used to be measured from the step that declared
    /// the storm rather than from the last step of any kind, so a link stepping
    /// every few seconds — the real bad-link case — cleared on schedule, took an
    /// unusable window, re-stormed, and repeated until the mic went blind. Only
    /// a stretch with no step at all may release the speaker.
    @Test func aBadLinkClearsOnlyAfterTheSpacingWindowWithNoStepAtAll() async throws {
        let rate = Double(PCMFormat.airplay.sampleRate)
        let startNanos: Int64 = 500 * 1_000_000_000
        let (ring, program) = Self.silenceProgram(rate: rate)
        let silence = [Float](repeating: 0, count: Int(rate))
        let windowCount = UncheckedBox<Int>(0)
        let now = UncheckedBox<Double>(0)
        let delays = ManualDelayClock()
        let tracker = PassiveDriftTracker(
            ring: ring,
            intervalSeconds: 1000,
            firstWindowSeconds: 1000,
            clockStepWindowSpacingSeconds: 60,
            clockStepStormCount: 3,
            makeRecorder: {
                windowCount.value += 1
                return FeedingRecorder(rate: rate, startNanos: startNanos,
                                scene: { silence },
                                feed: { ring.append(program, pts: timespec(tv_sec: 500, tv_nsec: 0)) })
            },
            permissionIsGranted: { true },
            now: { now.value },
            isNearMiss: { _, _ in false },
            delayClock: delays.queueHoppingClock,
            onObservations: { _ in })
        tracker.setBaselines([PassiveDriftSampler.Baseline(
            deviceUID: "bt", kind: .bluetooth, expectedDelayMs: 100)])

        // `trigger` hands the step to the tracker's own queue; reading a
        // queue-synchronised property waits for that queue, so every step is
        // handled at the clock value it was sent with.
        func step(at seconds: Double) {
            now.value = seconds
            tracker.trigger(.clockJump(uid: "A"))
            _ = tracker.isBlind
        }

        step(at: 0)
        step(at: 1)
        step(at: 2)
        #expect(windowCount.value == 1, "only the first step of the storm takes a window")

        // The first window has to close before the stepping below, or a wrongly
        // cleared link is skipped for a window in flight and reads as suppressed.
        // The mic hears silence, so that window ends unusable and the tracker's
        // own count says when it is done.
        delays.fireAll()
        try await Self.waitUntil("the storm's first window to finish") {
            tracker.consecutiveUnusableWindows >= 1
        }

        // A link stepping every 5 s for five minutes is never quiet, so it is
        // never released — not even 60 s after the step that declared the storm.
        for seconds in stride(from: 7.0, through: 300.0, by: 5) { step(at: seconds) }
        #expect(windowCount.value == 1, "continuous stepping must never clear the bad link")

        step(at: 365)
        #expect(windowCount.value == 2,
                "60 s with no step at all should have cleared the bad-link classification")
    }

    /// THE DEFECT. The once-a-minute slot was spent before the window ran, so a
    /// step arriving while another window was in flight was logged as skipped
    /// and still silenced that speaker for a minute — the jump it named got no
    /// window at all.
    @Test func aStepSkippedForAWindowInFlightDoesNotSpendTheRateLimitSlot() async throws {
        let rate = Double(PCMFormat.airplay.sampleRate)
        let startNanos: Int64 = 500 * 1_000_000_000
        let (ring, program) = Self.silenceProgram(rate: rate)
        let silence = [Float](repeating: 0, count: Int(rate))
        let windowCount = UncheckedBox<Int>(0)
        let now = UncheckedBox<Double>(0)
        // The verify window stays open until this clock fires.
        let delays = ManualDelayClock()
        let tracker = PassiveDriftTracker(
            ring: ring,
            intervalSeconds: 1000,
            firstWindowSeconds: 1000,
            makeRecorder: {
                windowCount.value += 1
                return FeedingRecorder(rate: rate, startNanos: startNanos,
                                scene: { silence },
                                feed: { ring.append(program, pts: timespec(tv_sec: 500, tv_nsec: 0)) })
            },
            permissionIsGranted: { true },
            now: { now.value },
            isNearMiss: { _, _ in false },
            delayClock: delays.queueHoppingClock,
            onObservations: { _ in })
        tracker.setBaselines([PassiveDriftSampler.Baseline(
            deviceUID: "bt", kind: .bluetooth, expectedDelayMs: 100)])

        // Reading a queue-synchronised property waits for the trigger already
        // handed to the tracker's queue.
        tracker.trigger(.verify)
        _ = tracker.isBlind
        #expect(windowCount.value == 1, "the verify window is in flight")

        tracker.trigger(.clockJump(uid: "A"))
        _ = tracker.isBlind
        #expect(windowCount.value == 1, "a step landing on a window in flight takes none of its own")

        // That window closes when the tracker has recorded its result, and the
        // silent mic guarantees that result is an unusable one.
        delays.fireAll()
        try await Self.waitUntil("the verify window to finish") {
            tracker.consecutiveUnusableWindows >= 1
        }
        now.value = 10
        tracker.trigger(.clockJump(uid: "A"))
        _ = tracker.isBlind
        #expect(windowCount.value == 2,
                "a window that never ran must not consume the once-a-minute slot")
    }

    /// THE DEFECT. `stop()` cancelled the silence poll but kept the silent
    /// spell, and the backend stops and restarts the tracker on every selection
    /// change: music paused for a minute, a speaker deselected and reselected,
    /// and the first poll after the restart read that stale silence as an edge —
    /// a window on a sink rebuilt one second earlier.
    @Test func silenceFromBeforeAStopTakesNoWindowAfterTheNextStart() async throws {
        let rate = Double(PCMFormat.airplay.sampleRate)
        let startNanos: Int64 = 500 * 1_000_000_000
        let (ring, program) = Self.silenceProgram(rate: rate)
        let silence = [Float](repeating: 0, count: Int(rate))
        let windowCount = UncheckedBox<Int>(0)
        let isSilent = UncheckedBox<Bool>(true)
        // Every poll is counted, because the conclusion here is a zero: without
        // proof that a poll ran while the program was silent — and that another
        // ran after the restart — the zero holds for a tracker that never
        // cleared the spell at all.
        let polls = UncheckedBox<Int>(0)
        let now = UncheckedBox<Double>(0)
        let pollClock = HandDrivenPeriodicClock()
        let tracker = PassiveDriftTracker(
            ring: ring,
            intervalSeconds: 1000,
            firstWindowSeconds: 1000,
            silenceEdgeSeconds: 60,
            pollIntervalSeconds: 1,
            makeRecorder: {
                windowCount.value += 1
                return FeedingRecorder(rate: rate, startNanos: startNanos,
                                scene: { silence },
                                feed: { ring.append(program, pts: timespec(tv_sec: 500, tv_nsec: 0)) })
            },
            permissionIsGranted: { true },
            programIsSilent: { polls.value += 1; return isSilent.value },
            now: { now.value },
            silencePollClock: pollClock.clock,
            delayClock: ManualDelayClock().clock,
            onObservations: { _ in })
        tracker.setBaselines([PassiveDriftSampler.Baseline(
            deviceUID: "bt", kind: .bluetooth, expectedDelayMs: 100)])

        // Reading a queue-synchronised property waits for start() to arm the
        // poll; `advance(to:)` returns once the poll it fires has run.
        tracker.start()
        _ = tracker.isBlind
        // A poll taken while the program is silent always leaves the spell's
        // start set, so one such poll IS the precondition.
        pollClock.advance(to: 1)
        #expect(polls.value == 1, "a poll should have recorded the silent spell")
        now.value = 90                                   // a minute and a half of it
        tracker.stop()

        isSilent.value = false
        tracker.start()
        _ = tracker.isBlind
        // A tracker that kept the pre-stop spell takes its window on this poll.
        pollClock.advance(to: 2)
        #expect(polls.value == 2, "the restarted silence poll should have run")
        #expect(windowCount.value == 0,
                "silence measured before the stop is not an edge after the restart")
    }

    /// THE DEFECT. A refused near-miss window used to wait the full periodic
    /// interval before trying again, or a retry counted toward the blind
    /// budget, or a retry itself retried.
    @Test func aNearMissRetriesOnceAfterTheRetryDelayWithoutCountingTowardBlind() async throws {
        let rate = Double(PCMFormat.airplay.sampleRate)
        let startNanos: Int64 = 500 * 1_000_000_000

        let (ringA, programA) = Self.silenceProgram(rate: rate)
        let silence = [Float](repeating: 0, count: Int(rate))
        let windowCountA = UncheckedBox<Int>(0)
        let delaysA = ManualDelayClock()
        let trackerA = PassiveDriftTracker(
            ring: ringA,
            intervalSeconds: 1000,
            firstWindowSeconds: 1000,
            makeRecorder: {
                windowCountA.value += 1
                return FeedingRecorder(rate: rate, startNanos: startNanos,
                                scene: { silence },
                                feed: { ringA.append(programA, pts: timespec(tv_sec: 500, tv_nsec: 0)) })
            },
            permissionIsGranted: { true },
            isNearMiss: { _, _ in true },
            delayClock: delaysA.queueHoppingClock,
            onObservations: { _ in })
        trackerA.setBaselines([PassiveDriftSampler.Baseline(
            deviceUID: "bt", kind: .bluetooth, expectedDelayMs: 100)])

        // Each `fireAll()` hands the due jobs to the tracker's queue, and a
        // queue-synchronised read after it waits for them to run. Firing
        // runs, in turn: the verify window's close, the retry, its close.
        trackerA.trigger(.verify)
        _ = trackerA.isBlind
        delaysA.fireAll()
        _ = trackerA.isBlind
        #expect(delaysA.pendingCount == 1, "a near miss should schedule one retry")
        delaysA.fireAll()
        _ = trackerA.isBlind
        #expect(windowCountA.value == 2, "a near miss should retry once")
        delaysA.fireAll()
        #expect(trackerA.consecutiveUnusableWindows == 1, "the retry must not count toward blind")
        #expect(delaysA.pendingCount == 0, "a retry must never itself retry")
        #expect(windowCountA.value == 2, "a retry must never itself retry")

        let (ringB, programB) = Self.silenceProgram(rate: rate)
        let windowCountB = UncheckedBox<Int>(0)
        let delaysB = ManualDelayClock()
        let trackerB = PassiveDriftTracker(
            ring: ringB,
            intervalSeconds: 1000,
            firstWindowSeconds: 1000,
            makeRecorder: {
                windowCountB.value += 1
                return FeedingRecorder(rate: rate, startNanos: startNanos,
                                scene: { silence },
                                feed: { ringB.append(programB, pts: timespec(tv_sec: 500, tv_nsec: 0)) })
            },
            permissionIsGranted: { true },
            isNearMiss: { _, _ in false },
            delayClock: delaysB.queueHoppingClock,
            onObservations: { _ in })
        trackerB.setBaselines([PassiveDriftSampler.Baseline(
            deviceUID: "bt", kind: .bluetooth, expectedDelayMs: 100)])

        trackerB.trigger(.verify)
        _ = trackerB.isBlind
        delaysB.fireAll()
        // The refusal and any retry it schedules happen in one job on the
        // tracker's queue, so once the count moves the clock holds whatever
        // retry there is.
        try await Self.waitUntil("the refused window to finish") {
            trackerB.consecutiveUnusableWindows >= 1
        }
        #expect(delaysB.pendingCount == 0, "a plain refusal never retries")
        #expect(windowCountB.value == 1, "a plain refusal never retries")
        #expect(trackerB.consecutiveUnusableWindows == 1)
    }

    /// THE DEFECT. ``PassiveDriftSampler/isNearMiss`` names the wrong gates,
    /// or counts whole-tape confidence instead of the three the ticket says
    /// (margin, local score, agreeing bands).
    @Test func aNearMissClearsTwoOfTheThreeGates() {
        let correlator = PassiveDriftCorrelator()
        let clearsMarginAndLocal = DriftPeak(
            delayMs: 0, confidence: 1, localConfidence: 2.4, margin: 1.2, agreeingBands: 1)
        #expect(PassiveDriftSampler.isNearMiss(candidates: [clearsMarginAndLocal], correlator: correlator))

        let clearsOnlyLocal = DriftPeak(
            delayMs: 0, confidence: 1, localConfidence: 2.4, margin: 1.0, agreeingBands: 1)
        #expect(!PassiveDriftSampler.isNearMiss(candidates: [clearsOnlyLocal], correlator: correlator))

        // Whole-tape confidence is excluded on purpose (decision 15): a peak
        // that scores high against the whole tape and clears only one of the
        // three real gates is a plain refusal, not a near miss. With every
        // candidate above scoring 1, an implementation counting confidence as a
        // gate passes them all.
        let loudButOnlyLocal = DriftPeak(
            delayMs: 0, confidence: 10, localConfidence: 2.4, margin: 1.0, agreeingBands: 1)
        #expect(!PassiveDriftSampler.isNearMiss(candidates: [loudButOnlyLocal], correlator: correlator))

        #expect(!PassiveDriftSampler.isNearMiss(candidates: [], correlator: correlator))
    }

    /// THE DEFECT. A short gap between tracks (silence under the 60 s edge)
    /// used to take a window, or a real minute-plus silence ending on audio
    /// never did.
    @Test func silenceOfAMinuteFollowedByAudioTakesAWindow() async throws {
        let rate = Double(PCMFormat.airplay.sampleRate)
        let startNanos: Int64 = 500 * 1_000_000_000
        let (ring, program) = Self.silenceProgram(rate: rate)
        let silence = [Float](repeating: 0, count: Int(rate))
        let windowCount = UncheckedBox<Int>(0)
        let isSilent = UncheckedBox<Bool>(true)
        let polls = UncheckedBox<Int>(0)
        // Both spells here are measured on an injected clock, and the polls
        // are stepped by hand, so no stall can stretch or shrink a spell.
        let now = UncheckedBox<Double>(0)
        let pollClock = HandDrivenPeriodicClock()
        let tracker = PassiveDriftTracker(
            ring: ring,
            intervalSeconds: 1000,
            firstWindowSeconds: 100,
            silenceEdgeSeconds: 60,
            pollIntervalSeconds: 1,
            makeRecorder: {
                windowCount.value += 1
                return FeedingRecorder(rate: rate, startNanos: startNanos,
                                scene: { silence },
                                feed: { ring.append(program, pts: timespec(tv_sec: 500, tv_nsec: 0)) })
            },
            permissionIsGranted: { true },
            programIsSilent: { polls.value += 1; return isSilent.value },
            now: { now.value },
            silencePollClock: pollClock.clock,
            delayClock: ManualDelayClock().clock,
            onObservations: { _ in })
        tracker.setBaselines([PassiveDriftSampler.Baseline(
            deviceUID: "bt", kind: .bluetooth, expectedDelayMs: 100)])
        tracker.start()
        // Reading a queue-synchronised property waits for start() to arm the
        // poll; `advance(to:)` returns once the poll it fires has run.
        _ = tracker.isBlind

        pollClock.advance(to: 1)
        #expect(polls.value == 1, "a poll should have recorded the silent spell")
        now.value = 90                                   // a minute and a half of it
        isSilent.value = false
        pollClock.advance(to: 2)
        #expect(windowCount.value == 1, "silence past the edge followed by audio should take a window")

        tracker.stop()

        let (ring2, program2) = Self.silenceProgram(rate: rate)
        let windowCount2 = UncheckedBox<Int>(0)
        let isSilent2 = UncheckedBox<Bool>(true)
        let polls2 = UncheckedBox<Int>(0)
        let now2 = UncheckedBox<Double>(0)
        let pollClock2 = HandDrivenPeriodicClock()
        let tracker2 = PassiveDriftTracker(
            ring: ring2,
            intervalSeconds: 1000,
            firstWindowSeconds: 100,
            silenceEdgeSeconds: 60,
            pollIntervalSeconds: 1,
            makeRecorder: {
                windowCount2.value += 1
                return FeedingRecorder(rate: rate, startNanos: startNanos,
                                scene: { silence },
                                feed: { ring2.append(program2, pts: timespec(tv_sec: 500, tv_nsec: 0)) })
            },
            permissionIsGranted: { true },
            programIsSilent: { polls2.value += 1; return isSilent2.value },
            now: { now2.value },
            silencePollClock: pollClock2.clock,
            delayClock: ManualDelayClock().clock,
            onObservations: { _ in })
        tracker2.setBaselines([PassiveDriftSampler.Baseline(
            deviceUID: "bt", kind: .bluetooth, expectedDelayMs: 100)])
        tracker2.start()
        _ = tracker2.isBlind

        pollClock2.advance(to: 1)
        #expect(polls2.value == 1, "a poll should have recorded the short gap")
        now2.value = 30            // half a minute of silence, short of the edge
        isSilent2.value = false
        // A poll on the audible program offers the tracker the edge this gap
        // is too short for.
        pollClock2.advance(to: 2)
        #expect(polls2.value == 2, "a poll should have followed the short gap")
        #expect(windowCount2.value == 0, "a gap short of the edge is not a silence-to-audio event")
    }
}

/// A box for a value two queues touch in a test.
private final class UncheckedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

/// What one drift window sends to PostHog. Nested under
/// ``SerializedSharedState`` because `Analytics.install(_:consent:)` is
/// process-global.
extension SerializedSharedState {

@Suite struct PassiveDriftSamplerAnalyticsTests {

    private static let uidA = "C4-38-75-0E-BF-4A:output"
    private static let uidB = "00-1A-7D-DA-71-13:output"

    /// `PassiveDriftTrackerTests` run in parallel with this suite and their
    /// windows reach this sink too. `Analytics` calls the sink on the
    /// caller's thread, so an event a test sent synchronously is the one
    /// captured on that test's own thread.
    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(name: String, properties: [String: String], thread: Thread)] = []
        func append(_ name: String, _ properties: [String: String]) {
            lock.withLock { items.append((name, properties, Thread.current)) }
        }
        func named(_ name: String, onThread thread: Thread? = nil) -> [[String: String]] {
            lock.withLock {
                items.filter { $0.name == name && (thread == nil || $0.thread === thread) }
                    .map(\.properties)
            }
        }
    }

    /// Installs a recording sink; the caller uninstalls it with
    /// `Analytics.install(nil, consent: false)`.
    private func recording() -> Events {
        let events = Events()
        Analytics.install(Analytics.Sink(capture: { events.append($0, $1) },
                                         captureError: { _, _ in },
                                         consentChanged: { _ in }), consent: true)
        return events
    }

    /// Every value these events may carry; anything else is a leak.
    private static let fencedValues: Set<String> = [
        "aligned", "observations", "merged", "rebaselined", "unusable", "blind",
        "periodic", "clock_jump", "reconnect", "audio_mode_change", "silence_to_audio",
        "verify", "retry",
        "reference_too_quiet", "reference_too_narrowband", "reference_too_periodic",
        "slices_too_short", "no_convincing_peak",
        "0-9", "10-39", "40-99", "100+", "true", "false",
        "window_in_flight", "no_baselines", "no_mic_permission", "mic_start_failed",
        "empty_capture", "no_mic_timestamp", "reference_not_aligned", "clock_step_storm",
    ]

    private func expectFenced(_ properties: [String: String],
                              sourceLocation: SourceLocation = #_sourceLocation) {
        for (key, value) in properties {
            if key == "speaker_count" {
                #expect(Int(value).map { (0...16).contains($0) } == true,
                        "speaker_count=\(value)", sourceLocation: sourceLocation)
            } else {
                #expect(Self.fencedValues.contains(value), "\(key)=\(value)",
                        sourceLocation: sourceLocation)
            }
        }
    }

    private func baselines(withAnchor: Bool) -> [PassiveDriftSampler.Baseline] {
        [.init(deviceUID: Self.uidA, kind: .bluetooth, expectedDelayMs: 160),
         .init(deviceUID: Self.uidB, kind: .bluetooth, expectedDelayMs: 210)]
            + (withAnchor ? [.init(deviceUID: "airplay-den", kind: .homePod, expectedDelayMs: 90)] : [])
    }

    // Turns red if an accepted window stops reporting its worst error as a
    // bucket, counts the AirPlay anchor as a Bluetooth speaker, or lets a raw
    // millisecond figure or device id through.
    @Test func anAcceptedWindowReportsItsWorstErrorAsABucket() {
        let events = recording()
        defer { Analytics.install(nil, consent: false) }
        PassiveDriftTracker.logWindow(
            .observations([
                .init(deviceUID: Self.uidA, errorMs: -25, hostNanos: 1, isBestGuess: false),
                .init(deviceUID: Self.uidB, errorMs: 3, hostNanos: 1, isBestGuess: false),
            ]),
            peaks: [], candidates: [], baselines: baselines(withAnchor: true),
            hostNanos: 1, reason: .clockJump(uid: Self.uidA))
        let sent = events.named("bt_sync:drift_window_ended", onThread: Thread.current)
        #expect(sent == [[
            "result": "observations", "trigger": "clock_jump",
            "error_ms_bucket": "10-39", "speaker_count": "2", "has_reference": "true",
        ]])
        sent.forEach { expectFenced($0) }
    }

    // Turns red if a refused window loses its refusal reason, or carries an
    // error bucket it never measured.
    @Test func aTooQuietWindowReportsItsRefusalAndNoError() {
        let events = recording()
        defer { Analytics.install(nil, consent: false) }
        PassiveDriftTracker.logWindow(
            .unusable(.referenceTooQuiet), peaks: [], candidates: [],
            baselines: baselines(withAnchor: false), hostNanos: 1, reason: .periodic)
        let sent = events.named("bt_sync:drift_window_ended", onThread: Thread.current)
        #expect(sent == [[
            "result": "unusable", "trigger": "periodic",
            "refusal": "reference_too_quiet", "speaker_count": "2", "has_reference": "false",
        ]])
        sent.forEach { expectFenced($0) }
    }

    // Turns red if a window the tracker could not take goes unreported, which
    // is what left a two-hour session unable to tell a tracker that never ran
    // from one that ran and found nothing.
    @Test func aWindowWithNoMicPermissionReportsTheSkip() async {
        let events = recording()
        defer { Analytics.install(nil, consent: false) }
        let tracker = PassiveDriftTracker(
            ring: ReferenceAudioRing(),
            permissionIsGranted: { false },
            onObservations: { _ in })
        tracker.setBaselines(baselines(withAnchor: false))
        tracker.trigger(.verify)
        // This skip runs on the tracker's queue, not this test's thread; no
        // other tracker in the suite is denied the mic, so the reason is
        // what tells this test's skip apart.
        let mine = { events.named("bt_sync:drift_window_skipped")
            .filter { $0["reason"] == "no_mic_permission" } }
        await SuiteWait.until("the skip is captured") { !mine().isEmpty }
        #expect(mine() == [["reason": "no_mic_permission"]])
        mine().forEach { expectFenced($0) }
    }
}

} // extension SerializedSharedState
