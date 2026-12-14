// Headless tests for the receiver→sender remote-control stream (speaker-input
// task): the C hook `airplayengine_remote_fire` (shims/engine_bridge.c) → the
// Swift `RemoteEventHub` → `engine.makeRemoteEventStream()`.
//
// SCOPE: BUILD + HEADLESS ONLY. No event loop, no sockets, no "airplay events"
// thread. These call the REAL C fire function directly (the same call
// airplay_events.c / player.c make on a live event) and assert the stream yields
// the correctly mapped `RemoteEvent`. This exercises the genuine FFI + enum
// mapping (`RemoteEventHub.deliver` + `TransportCommand.init(_:)`), not a mock.

import Testing
import Foundation
@testable import AirPlayEngine
import CAirPlayEngine

// `engine.enterHeadlessTestMode()` installs `airplayengine_remote_fire`'s
// hook into a process-global slot (see `shims/engine_bridge.c`) — the same
// class of hazard `SerializedEngineStateSuite.swift` documents for the
// `shims/outputs.c` device registry. Under swift-testing's in-process
// concurrency, two of this suite's tests running at once install/read that
// global hook concurrently, so one test's `airplayengine_remote_fire` call
// can be observed by another test's stream reader (or the hook gets
// clobbered mid-test), which reproduced as an intermittent
// timeout waiting for an event under full-suite runs (never in isolation).
// Nesting into the same `.serialized` parent as the outputs.c-registry
// suites removes the collision — reusing the existing parent rather than a
// second one because a separate `.serialized` suite would still race
// against `SerializedEngineState`'s own children, which only a single
// shared parent actually prevents (see that file's siblings T15/T16 for
// where this was first found, for the libgcrypt global-init case).
extension SerializedEngineState {

@Suite struct RemoteEventStreamTests {

    // MARK: - Volume: an inbound device-volume change maps to .volume(id, level).

    @Test func remoteStreamYieldsVolume() async throws {
        let engine = AirPlayEngine()
        await engine.enterHeadlessTestMode() // installs the remote-control hook
        let reader = RemoteEventReader(engine.makeRemoteEventStream())

        airplayengine_remote_fire(0xABCD, AIRPLAYENGINE_REMOTE_VOLUME, 0.75)

        let event = try await reader.next()
        #expect(event == .volume(OutputID(rawValue: 0xABCD), level: 0.75))

        await engine.stop()
    }

    // MARK: - Volume is clamped into 0...1 (a receiver could report out of range).

    @Test func remoteVolumeIsClamped() async throws {
        let engine = AirPlayEngine()
        await engine.enterHeadlessTestMode()
        let reader = RemoteEventReader(engine.makeRemoteEventStream())

        airplayengine_remote_fire(0x1, AIRPLAYENGINE_REMOTE_VOLUME, 1.5)   // over
        airplayengine_remote_fire(0x2, AIRPLAYENGINE_REMOTE_VOLUME, -0.5)  // under

        let over = try await reader.next()
        let under = try await reader.next()
        #expect(over == .volume(OutputID(rawValue: 0x1), level: 1.0))
        #expect(under == .volume(OutputID(rawValue: 0x2), level: 0.0))

        await engine.stop()
    }

    // MARK: - Transport: each key maps to the matching .transport(command).

    @Test func remoteStreamYieldsTransport() async throws {
        let engine = AirPlayEngine()
        await engine.enterHeadlessTestMode()
        let reader = RemoteEventReader(engine.makeRemoteEventStream())

        airplayengine_remote_fire(0, AIRPLAYENGINE_REMOTE_PLAYPAUSE, -1)
        airplayengine_remote_fire(0, AIRPLAYENGINE_REMOTE_NEXT, -1)
        airplayengine_remote_fire(0, AIRPLAYENGINE_REMOTE_PREVIOUS, -1)

        let playPause = try await reader.next()
        let next = try await reader.next()
        let previous = try await reader.next()
        #expect(playPause == .transport(.playPause))
        #expect(next == .transport(.next))
        #expect(previous == .transport(.previous))

        await engine.stop()
    }

    // MARK: - An UNKNOWN remote event is dropped, not surfaced.
    //
    // Fire UNKNOWN then a known transport; only the known one should arrive, in
    // that order (proving UNKNOWN was swallowed rather than mismapped).
    @Test func unknownRemoteEventIsDropped() async throws {
        let engine = AirPlayEngine()
        await engine.enterHeadlessTestMode()
        let reader = RemoteEventReader(engine.makeRemoteEventStream())

        airplayengine_remote_fire(0, AIRPLAYENGINE_REMOTE_UNKNOWN, -1) // dropped
        airplayengine_remote_fire(0, AIRPLAYENGINE_REMOTE_NEXT, -1)    // delivered

        let first = try await reader.next()
        #expect(first == .transport(.next), "UNKNOWN must be swallowed so .next is first")

        await engine.stop()
    }

    // MARK: - After stop(), the stream finishes and no further events are delivered.

    @Test func streamFinishesOnStop() async throws {
        let engine = AirPlayEngine()
        await engine.enterHeadlessTestMode()
        let reader = RemoteEventReader(engine.makeRemoteEventStream())

        await engine.stop() // uninstalls the hook + finishes live streams

        // A fire after teardown reaches no hub (shared cleared) — nothing delivered.
        airplayengine_remote_fire(0, AIRPLAYENGINE_REMOTE_PLAYPAUSE, -1)
        await #expect(throws: (any Error).self) {
            try await reader.next()
        }
    }

    // MARK: - The event channel (sender/airplay_events.c), fed through its test seam.
    //
    // `airplay_events_test_feed` runs the real reassembly, parse and dispatch
    // on plaintext, as if decrypted from one socket read, and returns how many
    // complete messages were answered.

    private static let sentinel = RemoteEvent.transport(.previous)

    /// An RTSP POST /command carrying a binary plist, the shape a HomePod sends.
    private func command(_ value: String, _ extra: [String: Any] = [:]) -> [UInt8] {
        var dict: [String: Any] = ["type": "sendMediaRemoteCommand", "value": value]
        dict.merge(extra) { $1 }
        return post(dict)
    }

    private func post(_ dict: [String: Any]) -> [UInt8] {
        let body = try! PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
        let head = "POST /command RTSP/1.0\r\nCSeq: 7\r\nContent-Type: application/x-apple-binary-plist\r\nContent-Length: \(body.count)\r\n\r\n"
        return Array(head.utf8) + Array(body)
    }

    private func feed(_ bytes: ArraySlice<UInt8>, device: UInt64 = 0) -> Int32 {
        Array(bytes).withUnsafeBufferPointer { airplay_events_test_feed(device, $0.baseAddress, $0.count) }
    }

    /// Fires the sentinel, then returns every event delivered before it.
    private func eventsBeforeSentinel(_ reader: RemoteEventReader) async throws -> [RemoteEvent] {
        airplayengine_remote_fire(0, AIRPLAYENGINE_REMOTE_PREVIOUS, -1)
        var events: [RemoteEvent] = []
        while true {
            let event = try await reader.next()
            if event == Self.sentinel { return events }
            events.append(event)
        }
    }

    private func monotonicNanos() -> UInt64 {
        var t = timespec()
        clock_gettime(CLOCK_MONOTONIC, &t)
        return UInt64(t.tv_sec) * 1_000_000_000 + UInt64(t.tv_nsec)
    }

    // Turns red if incoming_cb parses each read on its own again (the HomePod's
    // 920 + 45 byte Siri command then fires nothing), or drains the whole buffer
    // after one message so a second message read with it goes unanswered.
    @Test func eventSplitAcrossReadsIsHandledOnce() async throws {
        let engine = AirPlayEngine()
        await engine.enterHeadlessTestMode()
        airplay_events_test_reset()
        let reader = RemoteEventReader(engine.makeRemoteEventStream())

        // About 1 KB, like the Siri command a HomePod sends as 920 + 45 bytes.
        let first = command("nitm", ["padding": String(repeating: "x", count: 800)])
        let bytes = first + command("nitm")
        let split = first.count - 45
        let cut = first.count + 40 // the rest of the first message, the second's head

        #expect(feed(bytes[..<split]) == 0, "half a message must wait, not be parsed")
        #expect(feed(bytes[split..<cut]) == 1)
        #expect(feed(bytes[cut...]) == 1)
        #expect(try await eventsBeforeSentinel(reader) == [.transport(.next), .transport(.next)])

        airplay_events_test_reset()
        await engine.stop()
    }

    // Turns red if rtsp_parse stops mapping dvlc (it fell to UNKNOWN and was
    // dropped silently), or reads only one of the top-level / params places.
    @Test func dvlcFiresTheSpeakersOwnVolume() async throws {
        let engine = AirPlayEngine()
        await engine.enterHeadlessTestMode()
        airplay_events_test_reset()
        let reader = RemoteEventReader(engine.makeRemoteEventStream())

        #expect(feed(command("dvlc", ["params": ["volume": 0.25]])[...], device: 0x77) == 1)
        #expect(feed(command("dvlc", ["volume": 1])[...], device: 0x77) == 1)
        #expect(try await eventsBeforeSentinel(reader) == [
            .volume(OutputID(rawValue: 0x77), level: 0.25),
            .volume(OutputID(rawValue: 0x77), level: 1.0),
        ])

        airplay_events_test_reset()
        await engine.stop()
    }

    // Turns red if play or paus go back to toggling regardless of state (a
    // HomePod's "pause" would then start playback on an idle Mac), or plps is
    // ignored again.
    @Test(arguments: [
        (false, "play", true),
        (true, "play", false),
        (false, "paus", false),
        (true, "paus", true),
        (false, "plps", true),
        (true, "plps", true),
    ])
    func transportCommandFollowsPlayingState(playing: Bool, value: String, fires: Bool) async throws {
        let engine = AirPlayEngine()
        await engine.enterHeadlessTestMode()
        airplay_events_test_reset()
        let reader = RemoteEventReader(engine.makeRemoteEventStream())
        outputs_host_audible_ns_set_for_test(playing ? monotonicNanos() : 0)

        #expect(feed(command(value)[...]) == 1)
        #expect(try await eventsBeforeSentinel(reader) == (fires ? [.transport(.playPause)] : []))

        outputs_host_audible_ns_set_for_test(0)
        airplay_events_test_reset()
        await engine.stop()
    }

    // Turns red if a message the engine does not use (a non-command plist, a
    // message with no plist body) goes unanswered again; Apple senders always
    // answer, or the device may treat the channel as dead.
    @Test func unknownEventsAreAnswered() async throws {
        let engine = AirPlayEngine()
        await engine.enterHeadlessTestMode()
        airplay_events_test_reset()
        let reader = RemoteEventReader(engine.makeRemoteEventStream())

        #expect(feed(post(["type": "updateInfo"])[...]) == 1)
        #expect(feed(Array("GET_PARAMETER /x RTSP/1.0\r\nCSeq: 3\r\n\r\n".utf8)[...]) == 1)
        #expect(feed(command("zzzz")[...]) == 1)
        #expect(try await eventsBeforeSentinel(reader) == [])

        airplay_events_test_reset()
        await engine.stop()
    }

    // Turns red if player_get_status goes back to always reporting stopped, if
    // the host write path stops stamping loud audio (or stamps quiet audio, or
    // only checks the first sample), or the 1.5 s window changes.
    @Test func playerStatusFollowsAudibleHostWrites() async {
        let engine = AirPlayEngine()
        await engine.enterHeadlessTestMode()
        outputs_host_audible_ns_set_for_test(0)
        let pts = timespec(tv_sec: 0, tv_nsec: 0)

        // 352 stereo frames at +/-66, the loudest that still counts as silence.
        var samples = [Int16](repeating: 0, count: 704)
        for i in samples.indices { samples[i] = i.isMultiple(of: 2) ? 66 : -66 }
        engine.write(pcm: samples.withUnsafeBytes { Data($0) }, pts: pts)
        #expect(outputs_host_audible_ns() == 0)
        var status = player_status()
        player_get_status(&status)
        #expect(status.status == PLAY_STOPPED)

        samples[samples.count - 1] = 67 // one loud sample, at the very end
        engine.write(pcm: samples.withUnsafeBytes { Data($0) }, pts: pts)
        let stamp = outputs_host_audible_ns()
        #expect(stamp != 0)
        player_get_status(&status)
        #expect(status.status == PLAY_PLAYING)
        #expect(player_status_at_for_test(stamp + 1_400_000_000) == Int32(PLAY_PLAYING.rawValue))
        #expect(player_status_at_for_test(stamp + 1_600_000_000) == Int32(PLAY_STOPPED.rawValue))

        outputs_host_audible_ns_set_for_test(0)
        await engine.stop()
    }
}

} // extension SerializedEngineState

/// Drains an `AsyncStream<RemoteEvent>` into a locked FIFO on a background task
/// and exposes `next()`, which returns the next event or throws once the stream
/// has finished with none left. A stream that neither delivers nor finishes
/// fails at `SuiteWait`'s ceiling.
private final class RemoteEventReader: @unchecked Sendable {
    private let task: Task<Void, Never>
    private let sink: Sink

    init(_ stream: AsyncStream<RemoteEvent>) {
        let sink = Sink()
        self.sink = sink
        self.task = Task {
            for await event in stream { sink.append(event) }
            sink.finish()
        }
    }

    private final class Sink: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [RemoteEvent] = []
        private var finished = false
        func append(_ e: RemoteEvent) { lock.lock(); items.append(e); lock.unlock() }
        func finish() { lock.lock(); finished = true; lock.unlock() }
        var isFinished: Bool { lock.lock(); defer { lock.unlock() }; return finished }
        func popFirst() -> RemoteEvent? {
            lock.lock(); defer { lock.unlock() }
            return items.isEmpty ? nil : items.removeFirst()
        }
    }

    func next() async throws -> RemoteEvent {
        var element: RemoteEvent?
        await SuiteWait.until("a remote event arrives or the stream finishes") {
            // Read `finished` before popping: every append lands before
            // `finish()`, so a finished stream with an empty queue has nothing
            // left to deliver.
            let done = sink.isFinished
            element = element ?? sink.popFirst()
            return element != nil || done
        }
        guard let element else { throw RemoteEventStreamFinished() }
        return element
    }

    deinit { task.cancel() }
}

private struct RemoteEventStreamFinished: Error {}
