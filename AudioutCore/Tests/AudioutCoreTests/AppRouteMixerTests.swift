// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 ahh and contributors.

import Foundation
import Testing
@testable import AudioutCore

/// Hermetic tests for ``AppRouteMixer`` (T5). Every seam is injected — a
/// trivial ``PCMConverting`` (identity, no AVFoundation) — so the
/// destination-set topology AND the sample math run without Core Audio, a real
/// tap, or the engine. These are the highest-stakes tests in the routing plan:
/// a mixing bug is audible garbage.
@Suite struct AppRouteMixerTests {

    // MARK: Doubles

    /// A converter that returns the buffer's first channel bytes verbatim as the
    /// "converted" S16LE PCM. Tests build ``CapturedBuffer``s already in S16LE
    /// stereo so the identity converter's output is exactly the test's input —
    /// keeping the sample-math assertions exact.
    private struct IdentityConverter: PCMConverting {
        func convertToAirPlayPCM(_ buffer: CapturedBuffer) -> Data? {
            buffer.channelData.first
        }
    }

    /// Thread-safe collector for the `@Sendable` mixed-buffer callback.
    private final class Sink: @unchecked Sendable {
        private let lock = NSLock()
        private var buffers: [AppRouteMixer.MixedBuffer] = []
        func append(_ b: AppRouteMixer.MixedBuffer) { lock.lock(); buffers.append(b); lock.unlock() }
        var all: [AppRouteMixer.MixedBuffer] { lock.lock(); defer { lock.unlock() }; return buffers }
        var isEmpty: Bool { all.isEmpty }
        var combined: Data { all.reduce(Data()) { $0 + $1.pcm } }
    }

    /// Thread-safe counter for the `@Sendable` topology callback.
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock(); private var n = 0
        func bump() { lock.lock(); n += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    }

    /// Thread-safe collector for the `@Sendable` per-app level callback.
    private final class LevelSink: @unchecked Sendable {
        private let lock = NSLock()
        private var levels: [(bundleID: String, rms: Float)] = []
        func append(_ bundleID: String, _ rms: Float) {
            lock.lock(); levels.append((bundleID, rms)); lock.unlock()
        }
        var all: [(bundleID: String, rms: Float)] { lock.lock(); defer { lock.unlock() }; return levels }
        var isEmpty: Bool { all.isEmpty }
    }

    private func mixer() -> AppRouteMixer {
        AppRouteMixer(makeConverter: { _ in IdentityConverter() })
    }

    /// Build an S16LE interleaved-stereo ``CapturedBuffer`` from L/R sample
    /// pairs, tagged at a whole-second pts (so its first frame lands on a clean
    /// frame index the tests can predict).
    private func s16Buffer(frames pairs: [(Int16, Int16)], atSecond sec: Int) -> CapturedBuffer {
        var data = Data(count: pairs.count * 4)
        data.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            var i = 0
            for (l, r) in pairs {
                let lb = UInt16(bitPattern: l), rb = UInt16(bitPattern: r)
                raw[i] = UInt8(lb & 0xFF); raw[i + 1] = UInt8(lb >> 8)
                raw[i + 2] = UInt8(rb & 0xFF); raw[i + 3] = UInt8(rb >> 8)
                i += 4
            }
        }
        return CapturedBuffer(channelData: [data], frameCount: pairs.count,
                              pts: timespec(tv_sec: sec, tv_nsec: 0))
    }

    /// Build an S16LE interleaved-stereo ``CapturedBuffer`` of `count` identical
    /// `(value, value)` frames whose first frame lands at the ABSOLUTE output
    /// frame index `frame` (pts = ``AppRouteMixer/timestamp(ofFrame:)``). Lets a
    /// test place a buffer at a precise sub-second frame offset — the realistic
    /// case two independently-clocked taps produce (unlike the whole-second
    /// helper above, whose buffers always align exactly on a 44100-frame grid).
    private func s16BufferAtFrame(value: Int16, count: Int, atFrame frame: Int64) -> CapturedBuffer {
        let buf = s16Buffer(frames: Array(repeating: (value, value), count: count), atSecond: 0)
        return CapturedBuffer(channelData: buf.channelData, frameCount: count,
                              pts: AppRouteMixer.timestamp(ofFrame: frame))
    }

    /// Decode interleaved S16LE `Data` back to L/R pairs for assertions.
    private func pairs(_ data: Data) -> [(Int16, Int16)] {
        var out: [(Int16, Int16)] = []
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var i = 0
            while i + 3 < raw.count {
                let l = Int16(bitPattern: UInt16(raw[i]) | (UInt16(raw[i + 1]) << 8))
                let r = Int16(bitPattern: UInt16(raw[i + 2]) | (UInt16(raw[i + 3]) << 8))
                out.append((l, r)); i += 4
            }
        }
        return out
    }

    /// One app routed to one device at `volume`, in the mixer's own input
    /// vocabulary. `nil` stands for a route the backend resolves to nothing
    /// (`.currentDevice`/`.noRedirect`) — no devices, so no stream.
    private func route(_ bundle: String, to deviceID: String?, volume: Int = 100)
        -> AppRouteMixer.RoutedApp {
        AppRouteMixer.RoutedApp(
            bundleID: bundle,
            deviceGains: deviceID.map { [$0: volume] } ?? [:])
    }

    /// One app routed to several devices, each at its own gain — what a group
    /// route with differing per-speaker levels resolves to.
    private func route(_ bundle: String, gains: [String: Int]) -> AppRouteMixer.RoutedApp {
        AppRouteMixer.RoutedApp(bundleID: bundle, deviceGains: gains)
    }

    /// The single stream `bundle` feeds, or `nil` when it feeds none.
    private func streamID(_ mixer: AppRouteMixer, for bundle: String) -> Int? {
        mixer.streamIDs(for: bundle).first
    }

    private func capturing(_ format: TapFormat = TapFormat(
        sampleRate: 44100, channels: 2, bitsPerSample: 16, isFloat: false, isInterleaved: true)
    ) -> PerAppCaptureCoordinator.State { .capturing(format) }

    // MARK: - 1. Destination-set computation

    @Test func disjointRoutesProduceSeparateSets() {
        let m = mixer()
        m.updateRoutes([route("a", to: "dev1"), route("b", to: "dev2")])
        let sets = m.destinationSets
        #expect(sets.count == 2)
        #expect(Set(sets.flatMap { $0.deviceIDs }) == ["dev1", "dev2"])
        #expect(sets.allSatisfy { $0.bundleIDs.count == 1 && $0.deviceIDs.count == 1 })
    }

    /// `.noRedirect` and `.currentDevice` are mixer-equivalent: neither ever
    /// participates in a destination set, and neither gets a stream id.
    @Test func noRedirectAndCurrentDeviceAreBothExcludedFromMixerTopology() {
        let m = mixer()
        m.updateRoutes([
            route("com.spotify.client", to: "kitchen"),
            route("us.zoom.xos", to: nil),      // .noRedirect — resolves to nothing
            route("com.apple.Music", to: nil),  // .currentDevice — likewise
        ])
        let sets = m.destinationSets
        #expect(sets.count == 1)
        #expect(sets[0].bundleIDs == ["com.spotify.client"],
                       "neither .noRedirect nor .currentDevice ever joins a destination set")
        #expect(streamID(m, for: "us.zoom.xos") == nil)
        #expect(streamID(m, for: "com.apple.Music") == nil)
    }

    @Test func devicesWithIdenticalMembershipShareOneStream() {
        let m = mixer()
        m.updateRoutes([
            route("a", to: "dev1"), route("b", to: "dev1"),
            route("a", to: "dev2"), route("b", to: "dev2"),
        ])
        let sets = m.destinationSets
        #expect(sets.count == 1)
        #expect(sets[0].bundleIDs == ["a", "b"])
        #expect(sets[0].deviceIDs == ["dev1", "dev2"])
    }

    @Test func overlappingButUnequalMembershipStayDistinct() {
        let m = mixer()
        m.updateRoutes([
            route("a", to: "dev1"), route("b", to: "dev1"),
            route("b", to: "dev2"),
        ])
        let sets = m.destinationSets.sorted { $0.bundleIDs.count > $1.bundleIDs.count }
        #expect(sets.count == 2)
        #expect(sets[0].bundleIDs == ["a", "b"])
        #expect(sets[0].deviceIDs == ["dev1"])
        #expect(sets[1].bundleIDs == ["b"])
        #expect(sets[1].deviceIDs == ["dev2"])
    }

    @Test func noRoutesProducesZeroSets() {
        let m = mixer()
        m.updateRoutes([route("a", to: nil), route("b", to: nil)])
        #expect(m.destinationSets.isEmpty)
    }

    @Test func streamIDsStartAtOne() {
        let m = mixer()
        m.updateRoutes([route("a", to: "dev1")])
        #expect(m.destinationSets.map { $0.streamID } == [1])
    }

    // MARK: - 2. Stream_id stability

    @Test func sameSignatureKeepsStreamIDAcrossRecompute() {
        let m = mixer()
        m.updateRoutes([route("a", to: "dev1"), route("b", to: "dev2")])
        let firstA = streamID(m, for: "a")
        let firstB = streamID(m, for: "b")

        m.updateRoutes([route("a", to: "dev1", volume: 50), route("b", to: "dev2")])
        #expect(streamID(m, for: "a") == firstA)
        #expect(streamID(m, for: "b") == firstB)
    }

    @Test func changedMembershipGetsDifferentStreamID() {
        let m = mixer()
        m.updateRoutes([route("a", to: "dev1")])
        let original = streamID(m, for: "a")!

        m.updateRoutes([route("a", to: "dev1"), route("b", to: "dev1")])
        let changed = m.destinationSets.first { $0.bundleIDs == ["a", "b"] }!.streamID
        #expect(changed != original, "a new membership must not reuse the old set's id blindly")
        #expect(m.destinationSets.first { $0.bundleIDs == ["a"] } == nil)
    }

    @Test func unchangedSetKeepsIDWhenAnotherSetChanges() {
        let m = mixer()
        m.updateRoutes([route("a", to: "dev1"), route("b", to: "dev2")])
        let bID = m.destinationSets.first { $0.bundleIDs == ["b"] }!.streamID

        m.updateRoutes([route("a", to: "dev1"), route("c", to: "dev1"), route("b", to: "dev2")])
        let bIDAfter = m.destinationSets.first { $0.bundleIDs == ["b"] }!.streamID
        #expect(bID == bIDAfter, "an unrelated set must not be reassigned")
    }

    @Test func topologyCallbackFiresOnlyOnRealChange() {
        let m = mixer()
        let count = Counter()
        m.onDestinationSetsChanged = { _ in count.bump() }

        m.updateRoutes([route("a", to: "dev1")])             // change -> fire
        m.updateRoutes([route("a", to: "dev1")])             // identical -> no fire
        m.updateRoutes([route("a", to: "dev2")])             // device change -> fire
        #expect(count.value == 2)
    }

    /// A gain change publishes (the sets carry the gain each stream is mixed
    /// at), but keeps every stream id — so the backend's binding diff comes out
    /// empty and no receiver is rebound for what is only a mixer-level change.
    @Test func gainOnlyChangePublishesWithoutMovingStreamIDs() {
        let m = mixer()
        let count = Counter()
        m.updateRoutes([route("a", to: "dev1")])
        let before = streamID(m, for: "a")
        m.onDestinationSetsChanged = { _ in count.bump() }

        m.updateRoutes([route("a", to: "dev1", volume: 20)])

        #expect(count.value == 1, "the new gain has to reach the published topology")
        #expect(streamID(m, for: "a") == before, "a gain change must not force a rebind")
    }

    // MARK: - 3. Summing correctness + clipping

    @Test func twoAppsToSameDeviceSumSampleAccurately() {
        let m = mixer()
        let sink = Sink()
        m.onMixedBuffer = { sink.append($0) }

        m.updateRoutes([route("a", to: "dev1"), route("b", to: "dev1")])
        m.handleStateChange(bundleID: "a", state: capturing())
        m.handleStateChange(bundleID: "b", state: capturing())

        m.handleBuffer(bundleID: "a", buffer: s16Buffer(frames: [(100, 200), (300, 400)], atSecond: 1))
        m.handleBuffer(bundleID: "b", buffer: s16Buffer(frames: [(10, 20), (30, 40)], atSecond: 1))
        m.flush()

        let all = pairs(sink.combined)
        #expect(all.count == 2)
        #expect(all[0].0 == 110); #expect(all[0].1 == 220)
        #expect(all[1].0 == 330); #expect(all[1].1 == 440)
        #expect(sink.all.allSatisfy { $0.streamID == streamID(m, for: "a") })
    }

    /// Regression for Bug T1 ("two apps routed -> audio extremely compressed or
    /// slowed down"). Two apps sharing one stream deliver 500-frame buffers
    /// covering the SAME real-time ranges, interleaved so app "a" always drains a
    /// stream's head (advancing `startFrame` past the 441-frame hold window)
    /// before app "b" delivers its contribution for that same range. The mixer
    /// MUST NOT re-emit already-sent frames at a rewound pts: doing so
    /// over-delivers frames (playback slows) and hands the receiver overlapping
    /// RTP timestamps (audible corruption). A single stream driven by real time
    /// must emit exactly one real-time's worth of frames with contiguous,
    /// never-rewound presentation timestamps.
    @Test func twoInterleavedAppsNeitherOverDeliverNorRewindPTS() {
        let m = mixer()
        let sink = Sink()
        m.onMixedBuffer = { sink.append($0) }

        m.updateRoutes([route("a", to: "dev1"), route("b", to: "dev1")])
        m.handleStateChange(bundleID: "a", state: capturing())
        m.handleStateChange(bundleID: "b", state: capturing())

        let bufFrames = 500                   // > holdFrames (441): each buffer drains a head
        let stride = Int64(bufFrames)
        let start: Int64 = 44_100
        let iterations = 10
        var frame = start
        for _ in 0..<iterations {
            // "a" arrives first and drains; "b" then contributes the same range.
            m.handleBuffer(bundleID: "a", buffer: s16BufferAtFrame(value: 100, count: bufFrames, atFrame: frame))
            m.handleBuffer(bundleID: "b", buffer: s16BufferAtFrame(value: 10, count: bufFrames, atFrame: frame))
            frame += stride
        }
        m.flush()

        // 1. Presentation timestamps must be contiguous and strictly forward —
        //    no emission may start before the previous one ended (that is the
        //    duplicate/rewound-pts corruption).
        var expectedNextFrame: Int64?
        for emitted in sink.all {
            let startFrame = AppRouteMixer.frameIndex(of: emitted.pts)
            if let expected = expectedNextFrame {
                #expect(startFrame == expected,
                               "emissions must be contiguous; a rewound/overlapping pts is receiver corruption")
            }
            expectedNextFrame = startFrame + Int64(emitted.frameCount)
        }

        // 2. Exactly one real-time span of frames (no over-delivery == no slow-down).
        let totalEmitted = sink.all.reduce(0) { $0 + $1.frameCount }
        let realSpan = Int(frame - start)     // iterations * bufFrames
        #expect(totalEmitted == realSpan,
                       "two mixed apps must emit exactly one real-time's worth of frames, not more")
    }

    /// Turns red if a buffer arriving more than the gap limit past a shared stream's pending end is zero-filled across the gap instead of ending the run (drainBeforeGap removed from mixUnderTimelineLock).
    /// Both capture taps sleep while nothing plays, so two mixed apps resuming
    /// after a 60 s pause must not produce one multi-million-frame silent buffer.
    @Test func deliveryGapFlushesHeldTailInsteadOfZeroFilling() {
        let m = mixer()
        let sink = Sink()
        m.onMixedBuffer = { sink.append($0) }

        m.updateRoutes([route("a", to: "dev1"), route("b", to: "dev1")])
        m.handleStateChange(bundleID: "a", state: capturing())
        m.handleStateChange(bundleID: "b", state: capturing())

        let bufFrames = 512
        var frame: Int64 = 441_000
        for _ in 0..<10 {
            m.handleBuffer(bundleID: "a", buffer: s16BufferAtFrame(value: 100, count: bufFrames, atFrame: frame))
            m.handleBuffer(bundleID: "b", buffer: s16BufferAtFrame(value: 10, count: bufFrames, atFrame: frame))
            frame += Int64(bufFrames)
        }
        frame += 60 * 44_100
        let resumedFrame = frame
        m.handleBuffer(bundleID: "a", buffer: s16BufferAtFrame(value: 100, count: bufFrames, atFrame: frame))
        m.handleBuffer(bundleID: "b", buffer: s16BufferAtFrame(value: 10, count: bufFrames, atFrame: frame))
        m.flush()

        let largest = sink.all.map(\.frameCount).max() ?? 0
        #expect(largest <= 44_100, "a delivery gap must never become one giant zero-filled buffer")
        let totalEmitted = sink.all.reduce(0) { $0 + $1.frameCount }
        #expect(totalEmitted == 11 * bufFrames)
        let resumedEmitted = sink.all
            .filter { AppRouteMixer.frameIndex(of: $0.pts) >= resumedFrame }
            .reduce(0) { $0 + $1.frameCount }
        #expect(resumedEmitted == bufFrames)
    }

    /// Turns red if the gap drain lets the resumed run be extended before its first frame (drainBeforeGap no longer leaves hasEmitted set), which re-emits an already-sent range at a rewound pts.
    /// A member that lags the resumed run must lose its pre-head frames, as it
    /// does inside a continuous run.
    @Test func laggingAppAfterGapNeverRewindsPTS() {
        let m = mixer()
        let sink = Sink()
        m.onMixedBuffer = { sink.append($0) }

        m.updateRoutes([route("a", to: "dev1"), route("b", to: "dev1")])
        m.handleStateChange(bundleID: "a", state: capturing())
        m.handleStateChange(bundleID: "b", state: capturing())

        var f: Int64 = 441_000
        for _ in 0..<4 {
            m.handleBuffer(bundleID: "a", buffer: s16BufferAtFrame(value: 100, count: 441, atFrame: f))
            m.handleBuffer(bundleID: "b", buffer: s16BufferAtFrame(value: 10, count: 441, atFrame: f - 220))
            f += 441
        }
        m.handleBuffer(bundleID: "a", buffer: s16BufferAtFrame(value: 100, count: 441, atFrame: f + 44_100))
        m.handleBuffer(bundleID: "b", buffer: s16BufferAtFrame(value: 10, count: 441, atFrame: f - 220))
        m.handleBuffer(bundleID: "a", buffer: s16BufferAtFrame(value: 100, count: 441, atFrame: f + 44_100 + 441))
        m.flush()

        var expectedNextFrame: Int64?
        for emitted in sink.all {
            let startFrame = AppRouteMixer.frameIndex(of: emitted.pts)
            if let expected = expectedNextFrame {
                #expect(startFrame >= expected,
                               "no emission may start before the previous one ended")
            }
            expectedNextFrame = startFrame + Int64(emitted.frameCount)
        }
        let largest = sink.all.map(\.frameCount).max() ?? 0
        #expect(largest <= 441)
        let totalEmitted = sink.all.reduce(0) { $0 + $1.frameCount }
        #expect(totalEmitted == 2_866)
    }

    /// Turns red if drainBeforeGap ends the run for a hole shorter than the gap limit, so a single lost tap buffer drops samples instead of keeping the emitted count equal to the pts span.
    @Test func singleLostBufferIsStillZeroFilled() {
        let m = mixer()
        let sink = Sink()
        m.onMixedBuffer = { sink.append($0) }

        m.updateRoutes([route("a", to: "dev1"), route("b", to: "dev1")])
        m.handleStateChange(bundleID: "a", state: capturing())
        m.handleStateChange(bundleID: "b", state: capturing())

        let bufFrames = 512
        var frame: Int64 = 441_000
        for slot in 0..<10 {
            if slot != 5 {
                m.handleBuffer(bundleID: "a", buffer: s16BufferAtFrame(value: 100, count: bufFrames, atFrame: frame))
                m.handleBuffer(bundleID: "b", buffer: s16BufferAtFrame(value: 10, count: bufFrames, atFrame: frame))
            }
            frame += Int64(bufFrames)
        }
        m.flush()

        let totalEmitted = sink.all.reduce(0) { $0 + $1.frameCount }
        #expect(totalEmitted == 10 * bufFrames, "a one-buffer hole must be zero-filled, not dropped")
        var expectedNextFrame: Int64?
        for emitted in sink.all {
            let startFrame = AppRouteMixer.frameIndex(of: emitted.pts)
            if let expected = expectedNextFrame {
                #expect(startFrame >= expected,
                               "no emission may start before the previous one ended")
            }
            expectedNextFrame = startFrame + Int64(emitted.frameCount)
        }
    }

    @Test func clippingEngagesAtBoundaryWithoutWrapping() {
        let m = mixer()
        let sink = Sink()
        m.onMixedBuffer = { sink.append($0) }

        m.updateRoutes([route("a", to: "dev1"), route("b", to: "dev1")])
        m.handleStateChange(bundleID: "a", state: capturing())
        m.handleStateChange(bundleID: "b", state: capturing())

        m.handleBuffer(bundleID: "a", buffer: s16Buffer(frames: [(30000, -30000)], atSecond: 1))
        m.handleBuffer(bundleID: "b", buffer: s16Buffer(frames: [(30000, -30000)], atSecond: 1))
        m.flush()

        let all = pairs(sink.combined)
        #expect(all[0].0 == 32767, "positive overflow clamps to Int16.max")
        #expect(all[0].1 == -32768, "negative overflow clamps to Int16.min")
    }

    @Test func staticClipHelperBoundaries() {
        #expect(AppRouteMixer.clip(40000) == 32767)
        #expect(AppRouteMixer.clip(-40000) == -32768)
        #expect(AppRouteMixer.clip(0) == 0)
        #expect(AppRouteMixer.clip(32767) == 32767)
        #expect(AppRouteMixer.clip(-32768) == -32768)
    }

    // MARK: - 3b. Group routes: per-device gain

    /// A group whose speakers all sit at the same level is still ONE encode.
    @Test func groupMembersAtEqualGainShareOneStream() {
        let m = mixer()
        m.updateRoutes([route("a", gains: ["kitchen": 70, "hall": 70])])
        let sets = m.destinationSets
        #expect(sets.count == 1)
        #expect(sets[0].deviceIDs == ["kitchen", "hall"])
        #expect(sets[0].contributors == [.init(bundleID: "a", gain: 70)])
    }

    /// Two speakers in the same group at different levels can't share a mixed
    /// buffer — one stream each, and the app feeds both.
    @Test func groupMembersAtDifferentGainsSplitIntoOwnStreams() {
        let m = mixer()
        m.updateRoutes([route("a", gains: ["kitchen": 70, "hall": 40])])
        let sets = m.destinationSets
        #expect(sets.count == 2)
        #expect(Set(sets.flatMap { $0.deviceIDs }) == ["kitchen", "hall"])
        #expect(m.streamIDs(for: "a").count == 2)
    }

    /// Each of those streams carries the app at its OWN speaker's level.
    @Test func eachGroupStreamAppliesItsOwnGain() {
        let m = mixer()
        let sink = Sink()
        m.onMixedBuffer = { sink.append($0) }

        m.updateRoutes([route("a", gains: ["kitchen": 50, "hall": 100])])
        m.handleStateChange(bundleID: "a", state: capturing())
        let quiet = m.destinationSets.first { $0.deviceIDs == ["kitchen"] }!.streamID

        m.handleBuffer(bundleID: "a", buffer: s16Buffer(frames: [(1000, 1000)], atSecond: 1))
        m.flush()

        let byStream = Dictionary(grouping: sink.all, by: \.streamID)
        #expect(byStream.count == 2, "one buffer in, one buffer out per fed speaker")
        #expect(pairs(byStream[quiet]!.map(\.pcm).reduce(Data(), +))[0].0 == 500)
        let loud = byStream.first { $0.key != quiet }!.value
        #expect(pairs(loud.map(\.pcm).reduce(Data(), +))[0].0 == 1000)
    }

    /// The composition rule: the app's own slider times that speaker's level
    /// inside the group. The group's master volume is deliberately not in it.
    @Test func composedGainMultipliesRouteVolumeByMemberVolume() {
        #expect(AppRouteMixer.composedGain(routeVolume: 100, memberVolume: 100) == 100)
        #expect(AppRouteMixer.composedGain(routeVolume: 50, memberVolume: 100) == 50)
        #expect(AppRouteMixer.composedGain(routeVolume: 100, memberVolume: 40) == 40)
        #expect(AppRouteMixer.composedGain(routeVolume: 50, memberVolume: 50) == 25)
        #expect(AppRouteMixer.composedGain(routeVolume: 0, memberVolume: 100) == 0)
        #expect(AppRouteMixer.composedGain(routeVolume: 200, memberVolume: 200) == 100,
                "an out-of-range level can never amplify")
    }

    // MARK: - 4. Per-app volume scaling

    @Test func volumeScalesAppContributionBeforeSumming() {
        let m = mixer()
        let sink = Sink()
        m.onMixedBuffer = { sink.append($0) }

        // a at 50% (1000 -> 500), b at 100% (2000). Sum = 2500.
        m.updateRoutes([route("a", to: "dev1", volume: 50), route("b", to: "dev1", volume: 100)])
        m.handleStateChange(bundleID: "a", state: capturing())
        m.handleStateChange(bundleID: "b", state: capturing())

        m.handleBuffer(bundleID: "a", buffer: s16Buffer(frames: [(1000, 1000)], atSecond: 1))
        m.handleBuffer(bundleID: "b", buffer: s16Buffer(frames: [(2000, 2000)], atSecond: 1))
        m.flush()

        let all = pairs(sink.combined)
        #expect(all[0].0 == 2500)
        #expect(all[0].1 == 2500)
    }

    @Test func zeroVolumeContributesSilence() {
        let m = mixer()
        let sink = Sink()
        m.onMixedBuffer = { sink.append($0) }

        m.updateRoutes([route("a", to: "dev1", volume: 0), route("b", to: "dev1", volume: 100)])
        m.handleStateChange(bundleID: "a", state: capturing())
        m.handleStateChange(bundleID: "b", state: capturing())
        m.handleBuffer(bundleID: "a", buffer: s16Buffer(frames: [(9999, 9999)], atSecond: 1))
        m.handleBuffer(bundleID: "b", buffer: s16Buffer(frames: [(1234, 5678)], atSecond: 1))
        m.flush()

        let all = pairs(sink.combined)
        #expect(all[0].0 == 1234, "muted app adds nothing")
        #expect(all[0].1 == 5678)
    }

    @Test func staticScaledSamplesRoundsToNearest() {
        var data = Data(count: 2)
        data.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            let bits = UInt16(bitPattern: 3)
            raw[0] = UInt8(bits & 0xFF); raw[1] = UInt8(bits >> 8)
        }
        #expect(AppRouteMixer.scaledStereoSamples(data, volumePercent: 50) == [2]) // 1.5 -> 2
        #expect(AppRouteMixer.scaledStereoSamples(data, volumePercent: 100) == [3])
        #expect(AppRouteMixer.scaledStereoSamples(data, volumePercent: 0) == [0])
    }

    // MARK: - 5. Composite plan scenario (Spotify -> Kitchen, Zoom local)

    @Test func spotifyRoutedZoomLocalYieldsExactlyOneSetWithoutZoom() {
        let m = mixer()
        let sink = Sink()
        m.onMixedBuffer = { sink.append($0) }

        m.updateRoutes([
            route("com.spotify.client", to: "kitchen"),
            route("us.zoom.xos", to: nil),   // .currentDevice
        ])

        let sets = m.destinationSets
        #expect(sets.count == 1)
        #expect(sets[0].bundleIDs == ["com.spotify.client"])
        #expect(sets[0].deviceIDs == ["kitchen"])
        #expect(streamID(m, for: "us.zoom.xos") == nil)

        // Even a defensive Zoom buffer (never happens — no tap) produces nothing.
        m.handleStateChange(bundleID: "com.spotify.client", state: capturing())
        m.handleStateChange(bundleID: "us.zoom.xos", state: capturing())
        m.handleBuffer(bundleID: "us.zoom.xos", buffer: s16Buffer(frames: [(500, 500)], atSecond: 1))
        m.handleBuffer(bundleID: "com.spotify.client", buffer: s16Buffer(frames: [(500, 500)], atSecond: 1))
        m.flush()

        #expect(sink.all.allSatisfy { $0.streamID == sets[0].streamID })
        let all = pairs(sink.combined)
        #expect(all.count == 1)
        #expect(all[0].0 == 500)
        #expect(all[0].1 == 500)
    }

    // MARK: - pts alignment + emission behaviour

    @Test func singleStreamPassesBuffersThroughVerbatimWithOwnPTS() {
        let m = mixer()
        let sink = Sink()
        m.onMixedBuffer = { sink.append($0) }

        m.updateRoutes([route("a", to: "dev1")])
        m.handleStateChange(bundleID: "a", state: capturing())

        // A single-contributor stream passes each converted buffer STRAIGHT
        // through with its own capture pts — no wall-clock re-gridding, so NO
        // synthetic silence gap between buffers (that re-gridding was the
        // drift/warble bug). Two buffers a second apart yield two separate
        // one-frame emissions, each keeping its own pts — NOT a 44101-frame
        // gap-filled stream.
        m.handleBuffer(bundleID: "a", buffer: s16Buffer(frames: [(111, 111)], atSecond: 1))
        m.handleBuffer(bundleID: "a", buffer: s16Buffer(frames: [(222, 222)], atSecond: 2))

        #expect(sink.all.count == 2, "each buffer passes straight through")
        #expect(pairs(sink.all[0].pcm).map(\.0) == [111])
        #expect(pairs(sink.all[1].pcm).map(\.0) == [222])
        #expect(sink.all[0].pts.tv_sec == 1, "buffer keeps its own capture pts")
        #expect(sink.all[1].pts.tv_sec == 2)
        #expect(pairs(sink.combined).count == 2, "no synthetic silence gap")
    }

    @Test func singleStreamEmitsImmediatelyWithNoHoldWindow() {
        let m = mixer()
        let sink = Sink()
        m.onMixedBuffer = { sink.append($0) }
        m.updateRoutes([route("a", to: "dev1")])
        m.handleStateChange(bundleID: "a", state: capturing())

        // Pass-through: a single-contributor stream emits each buffer IMMEDIATELY
        // — the hold window only applies to the 2+-app summing path, so the
        // common single-redirect case carries no added latency.
        m.handleBuffer(bundleID: "a", buffer: s16Buffer(frames: [(1, 1), (2, 2)], atSecond: 1))
        #expect(pairs(sink.combined).count == 2, "single-stream buffer emits immediately")
    }

    @Test func frameIndexRoundTrips() {
        let ts = timespec(tv_sec: 3, tv_nsec: 500_000_000)
        let frame = AppRouteMixer.frameIndex(of: ts)
        #expect(frame == Int64(3 * 44100 + 22050))
        let back = AppRouteMixer.timestamp(ofFrame: frame)
        #expect(back.tv_sec == 3)
        // sub-frame rounding: use max-minus-min pattern for integer nanoseconds
        let expected = 500_000_000
        #expect(max(back.tv_nsec, expected) - min(back.tv_nsec, expected) <= 30_000, "sub-frame rounding")
    }

    // MARK: - Robustness: no converter / not routed

    @Test func bufferDroppedWhenNoConverterYet() {
        let m = mixer()
        let sink = Sink()
        m.onMixedBuffer = { sink.append($0) }
        m.updateRoutes([route("a", to: "dev1")])
        // No handleStateChange(.capturing) -> no converter learned yet.
        m.handleBuffer(bundleID: "a", buffer: s16Buffer(frames: [(1, 1)], atSecond: 1))
        m.flush()
        #expect(sink.isEmpty, "a buffer before format is known is dropped, not crashed")
    }

    @Test func stopClearsConverterSoLaterBuffersDrop() {
        let m = mixer()
        let sink = Sink()
        m.onMixedBuffer = { sink.append($0) }
        m.updateRoutes([route("a", to: "dev1")])
        m.handleStateChange(bundleID: "a", state: capturing())
        m.handleStateChange(bundleID: "a", state: .idle)   // stopped
        m.handleBuffer(bundleID: "a", buffer: s16Buffer(frames: [(7, 7)], atSecond: 1))
        m.flush()
        #expect(sink.isEmpty)
    }

    /// Lets a test hold the mixer's state queue inside `makeConverter`: while
    /// the gate is closed the converter build signals `entered` and parks on
    /// `release`, so the queue stays held for as long as the test wants.
    private final class ConverterGate: @unchecked Sendable {
        private let lock = NSLock()
        private var isOpen = true
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        func close() { lock.lock(); isOpen = false; lock.unlock() }
        func passThrough() {
            lock.lock(); let open = isOpen; lock.unlock()
            guard !open else { return }
            entered.signal()
            release.wait()
        }
    }

    /// Set once from a background queue, read by the test's wait.
    private final class DoneFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return done }
        func set() { lock.lock(); done = true; lock.unlock() }
    }

    /// Turns red if `handleBuffer` takes the mixer's state queue again, because
    /// a state or route edit holding that queue then parks the tap delivery
    /// thread for the edit's whole duration.
    @Test func handleBufferDoesNotParkBehindAStateEditHoldingTheQueue() {
        let gate = ConverterGate()
        let m = AppRouteMixer(makeConverter: { _ in
            gate.passThrough()
            return IdentityConverter()
        })
        let sink = Sink()
        m.updateRoutes([route("a", to: "dev1")])
        m.handleStateChange(bundleID: "a", state: capturing())
        m.onMixedBuffer = { sink.append($0) }

        // From here the converter build for "b" holds the state queue.
        gate.close()
        let capturingState = capturing()
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            m.handleStateChange(bundleID: "b", state: capturingState)
            finished.signal()
        }
        gate.entered.wait()

        let buffer = s16Buffer(frames: [(7, 7)], atSecond: 1)
        let returned = DoneFlag()
        DispatchQueue.global().async {
            m.handleBuffer(bundleID: "a", buffer: buffer)
            returned.set()
        }
        // The gate stays closed until this returns, so a delivery that waits
        // on the state queue never returns and the wait fails at its ceiling.
        SuiteWait.untilOnRunLoop("delivery returns while a converter build holds the state queue") {
            returned.isSet
        }

        gate.release.signal()
        finished.wait()
        #expect(sink.all.count == 1, "the buffer was mixed from the last published snapshot")
    }

    // MARK: - 6. Per-app POST-volume metering (T2)

    /// Single-contributor helper: routes "a" alone to "dev1" at `volume`,
    /// feeds one fixed buffer, and returns the RMS reported to `onAppLevel`.
    /// `setMeteringActive` is submitted to the mixer's serial queue before
    /// `handleBuffer` is (both from this same thread), so by FIFO ordering on
    /// that serial queue the flag is guaranteed live before the buffer lands.
    private func singleContributorLevel(forVolume volume: Int) -> Float {
        let m = mixer()
        let levels = LevelSink()
        m.onAppLevel = { levels.append($0, $1) }
        m.setMeteringActive(true)

        m.updateRoutes([route("a", to: "dev1", volume: volume)])
        m.handleStateChange(bundleID: "a", state: capturing())
        m.handleBuffer(bundleID: "a", buffer: s16Buffer(frames: [(16000, -16000), (12000, -12000)], atSecond: 1))

        return levels.all.last!.rms
    }

    @Test func meteringOnFiresPlausibleSourceRMSForSingleContributor() {
        let level = singleContributorLevel(forVolume: 100)
        #expect(level > 0, "a non-silent buffer must report a non-zero RMS")
        #expect(level <= 1.0, "RMS is normalized to 0...1")
    }

    /// Proves the reported level is a SOURCE/program level (PRE-volume): the app's
    /// routing-volume slider must NOT change it, so a low slider can't leave the
    /// bar stuck near-empty while the source is loud (ahh's meter feedback).
    @Test func meteringReportsSourceLevelIndependentOfRoutingVolume() {
        let fullVolume = singleContributorLevel(forVolume: 100)
        let halfVolume = singleContributorLevel(forVolume: 50)
        let mutedVolume = singleContributorLevel(forVolume: 0)

        #expect(abs(halfVolume - fullVolume) <= 0.0001,
            "halving the routing volume must NOT change the reported source RMS")
        #expect(abs(mutedVolume - fullVolume) <= 0.0001,
            "even a 0% routing volume still reports the app's true source level")
    }

    @Test func meteringOffNeverFiresAppLevel() {
        let m = mixer()
        let levels = LevelSink()
        m.onAppLevel = { levels.append($0, $1) }
        // Metering defaults to off; setMeteringActive is never called.
        m.updateRoutes([route("a", to: "dev1")])
        m.handleStateChange(bundleID: "a", state: capturing())
        m.handleBuffer(bundleID: "a", buffer: s16Buffer(frames: [(16000, 16000)], atSecond: 1))
        m.flush()
        #expect(levels.isEmpty, "onAppLevel must not fire while metering is inactive (default state)")
    }

    /// Two apps sharing one device's stream (the multi-contributor path) must each
    /// report THEIR OWN source RMS, not a value derived from the summed mix -- a
    /// loud "a" and a quiet "b" (distinct source buffers) must yield distinct
    /// levels keyed to their own bundle IDs.
    @Test func meteringOnMultiContributorFiresPerAppNotMixedSum() {
        let m = mixer()
        let levels = LevelSink()
        m.onAppLevel = { levels.append($0, $1) }
        m.setMeteringActive(true)

        m.updateRoutes([route("a", to: "dev1", volume: 100), route("b", to: "dev1", volume: 100)])
        m.handleStateChange(bundleID: "a", state: capturing())
        m.handleStateChange(bundleID: "b", state: capturing())

        m.handleBuffer(bundleID: "a", buffer: s16Buffer(frames: [(20000, 20000)], atSecond: 1))
        m.handleBuffer(bundleID: "b", buffer: s16Buffer(frames: [(1000, 1000)], atSecond: 1))

        let recorded = levels.all
        #expect(recorded.count == 2, "each app's own buffer must fire its own onAppLevel call")
        let aLevel = recorded.first { $0.bundleID == "a" }!.rms
        let bLevel = recorded.first { $0.bundleID == "b" }!.rms
        #expect(aLevel > bLevel,
            "the louder app's OWN source RMS must be reported per bundle ID -- if levels came from the summed accumulator instead of each app's own buffer, both would report the same value")
    }
}
