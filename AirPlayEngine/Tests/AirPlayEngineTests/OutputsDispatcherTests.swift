// R-A correctness net (T-SHIM-1, item 2).
//
// Exercises the outputs_cb callback-accounting dispatcher (shims/outputs.c) in
// isolation against docs/outputs-dispatcher-contract.md — NO real AirPlay/PTP
// session, no libevent loop. The dispatcher's deferred delivery is driven
// synchronously via outputs_cb_deferred_run() (in production the same drain runs
// off the evbase_player deferred event).
//
// The core property under test: for every device_* op that promises N callbacks
// (N ∈ {0,1} in this cluster), the engine completion hook fires EXACTLY N times
// and the waiter unblocks — under the normal, error/FAILED, password, auth-retry
// (§4c id-hand-off), teardown and defensive-noop paths. Getting the count wrong
// hangs the engine; these tests assert it never does.

import Foundation
import Testing
@testable import AirPlayEngine
import CAirPlayEngine

// MARK: - Observable state for the non-capturing C callbacks
//
// `@convention(c)` function pointers cannot capture Swift state. Under XCTest
// that was papered over by recording into file-scope `var` globals — safe only
// because XCTest gave every test METHOD its own process. swift-testing runs
// tests concurrently inside ONE process, so those globals were a genuine data
// race the moment this file converted. Two different C seams need two different
// answers:
//
//  * `outputs_engine_completion_set(cb, context)` takes a `void *context` that
//    the dispatcher hands straight back to the callback (shims/outputs.h §"Engine
//    completion hook"). The completion hook therefore records into a PER-TEST
//    recorder reached through that context pointer — no shared mutable global at
//    all. This is the preferred fix and it is what the completion path uses.
//
//  * `output_status_cb` — the callback `outputs_callback_add(dev, cb)` registers —
//    is `void (*)(struct output_device *, enum output_device_state)`: NO context
//    parameter, and the device it is handed is deliberately NULL on the teardown
//    path (see `stopRemovesDeadDeviceAndDeliversNull`), so there is nothing to key
//    off either. That one genuinely cannot be made per-instance, so it goes
//    through a lock-guarded file-scope registration slot holding a strong
//    reference to the SAME per-test recorder, installed in `init` and cleared in
//    `deinit` — and the suite nests into `SerializedEngineState` so no two tests
//    can own the slot (or the C registry behind it) at the same time.

/// Per-test recording sink for both C hooks. Locked because the C dispatcher may
/// in principle deliver from whatever thread ran the drain (these tests drive it
/// synchronously, but the box must not be the thing that assumes that).
private final class OutputsCallRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var status: [(devicePresent: Bool, state: Int32)] = []
    private var completions: [(callbackId: Int32, deviceId: UInt64, state: Int32)] = []

    func recordStatus(devicePresent: Bool, state: Int32) {
        lock.lock(); defer { lock.unlock() }
        status.append((devicePresent: devicePresent, state: state))
    }

    func recordCompletion(callbackId: Int32, deviceId: UInt64, state: Int32) {
        lock.lock(); defer { lock.unlock() }
        completions.append((callbackId: callbackId, deviceId: deviceId, state: state))
    }

    var statusCbCalls: [(devicePresent: Bool, state: Int32)] {
        lock.lock(); defer { lock.unlock() }
        return status
    }

    var completionCalls: [(callbackId: Int32, deviceId: UInt64, state: Int32)] {
        lock.lock(); defer { lock.unlock() }
        return completions
    }
}

/// The one unavoidable file-scope slot: `output_status_cb` has no context
/// parameter, so the context-less C callback has to find the active recorder
/// here. Written only by the suite's `init`/`deinit`, and the suite is
/// serialized, so at most one recorder is ever installed.
private final class ActiveStatusRecorderSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var recorder: OutputsCallRecorder?

    func install(_ recorder: OutputsCallRecorder?) {
        lock.lock(); defer { lock.unlock() }
        self.recorder = recorder
    }

    var current: OutputsCallRecorder? {
        lock.lock(); defer { lock.unlock() }
        return recorder
    }
}

private let activeStatusRecorder = ActiveStatusRecorderSlot()

// output_status_cb: void (*)(struct output_device*, enum output_device_state)
private let recordingStatusCb: @convention(c) (
    UnsafeMutablePointer<output_device>?, output_device_state
) -> Void = { device, state in
    activeStatusRecorder.current?.recordStatus(devicePresent: device != nil, state: state.rawValue)
}

// A distinct second status cb, to prove per-device registration is independent.
private let otherStatusCb: @convention(c) (
    UnsafeMutablePointer<output_device>?, output_device_state
) -> Void = { _, _ in }

// outputs_engine_completion_cb: (int, uint64_t, state, void* ctx) -> void
private let recordingCompletionCb: @convention(c) (
    Int32, UInt64, output_device_state, UnsafeMutableRawPointer?
) -> Void = { callbackId, deviceId, state, context in
    guard let context else { return }
    Unmanaged<OutputsCallRecorder>.fromOpaque(context)
        .takeUnretainedValue()
        .recordCompletion(callbackId: callbackId, deviceId: deviceId, state: state.rawValue)
}

/// Which sender a flush or callback reset reached. The fakes below are
/// `@convention(c)` and cannot capture, so they record here; the suite is
/// serialized, so one test owns it at a time.
private final class SenderCallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [String] = []

    func record(_ call: String) {
        lock.lock(); defer { lock.unlock() }
        calls.append(call)
    }

    func take() -> [String] {
        lock.lock(); defer { lock.unlock() }
        defer { calls.removeAll() }
        return calls
    }
}

private let senderCallLog = SenderCallLog()

private let fakeAirplayFlush: @convention(c) (UnsafeMutablePointer<output_device>?, Int32) -> Int32 = { _, _ in
    senderCallLog.record("airplay.flush"); return 1
}
private let fakeRaopFlush: @convention(c) (UnsafeMutablePointer<output_device>?, Int32) -> Int32 = { _, _ in
    senderCallLog.record("raop.flush"); return 1
}
private let fakeAirplayCbSet: @convention(c) (UnsafeMutablePointer<output_device>?, Int32) -> Void = { _, _ in
    senderCallLog.record("airplay.cb_set")
}
private let fakeRaopCbSet: @convention(c) (UnsafeMutablePointer<output_device>?, Int32) -> Void = { _, _ in
    senderCallLog.record("raop.cb_set")
}
private let fakeRaopStart: @convention(c) (UnsafeMutablePointer<output_device>?, Int32) -> Int32 = { _, _ in
    senderCallLog.record("raop.start"); return 1
}

// `shims/outputs.c`'s device/callback registry is process-global C state, so
// this suite nests into the package's one `.serialized` parent (see
// SerializedEngineStateSuite.swift). Do NOT repeat `.serialized` here.
extension SerializedEngineState {

    // A `final class`, not a `struct`: the per-test teardown below must actually
    // run (it frees heap devices and NULLs the C hooks), and `deinit` is illegal
    // on a struct.
    @Suite final class OutputsDispatcherTests {

        /// Fresh per test — swift-testing instantiates the suite once per `@Test`.
        private let recorder = OutputsCallRecorder()

        init() {
            // Clean registry + hook for each case. (Also drains any device list from
            // a prior case that left devices registered.)
            outputs_dispatcher_reset()
            drainRegistry()
            outputs_engine_completion_set(
                recordingCompletionCb,
                Unmanaged.passUnretained(recorder).toOpaque()
            )
            activeStatusRecorder.install(recorder)
        }

        deinit {
            // Tear the C hooks down FIRST. Swift runs `deinit` before releasing the
            // instance's stored properties, so clearing the dispatcher here
            // guarantees the raw context pointer it held can never outlive the
            // `recorder` object it points at.
            outputs_dispatcher_reset()   // NULLs the completion hook *and* its context
            activeStatusRecorder.install(nil)
            drainRegistry()
        }

        // MARK: - Helpers

        /// Allocate a heap device, add it to the registry, return the canonical ptr.
        /// `advertised`/`session` control whether the deferred drain keeps it (a
        /// stopped/failed device with neither is removed+freed by the drain, exactly
        /// like OwnTone). We default advertised=true so the device survives delivery
        /// and the test can re-inspect it.
        @discardableResult
        private func makeDevice(id: UInt64, advertised: Bool = true, session: Bool = false)
            -> UnsafeMutablePointer<output_device>
        {
            let dev = UnsafeMutablePointer<output_device>.allocate(capacity: 1)
            dev.initialize(to: output_device())
            dev.pointee.id = id
            // Ownership transfers to the registry (freed by outputs_device_free).
            // NOTE: outputs_device_add (T-SHIM-2 real merge) always marks the device
            // advertised=1 — that's the real lifecycle (a device that just appeared
            // via discovery IS advertised; it only becomes advertised=0 later via
            // player_device_remove). So set the advertised/session flags AFTER the
            // add, to model the state the drain actually sees.
            let canonical = outputs_device_add(dev, false)!
            canonical.pointee.advertised = advertised ? 1 : 0
            canonical.pointee.session = session ? UnsafeMutableRawPointer(bitPattern: 0x1) : nil
            return canonical
        }

        /// Remove every device currently in the registry (frees them).
        private func drainRegistry() {
            while let head = outputs_list() {
                outputs_device_remove(head)
            }
        }

        // MARK: - Normal path: device_start promises N=1, one callback completes it.

        @Test func normalStartOneCallbackCompletes() {
            let deviceId: UInt64 = 0xAABB
            makeDevice(id: deviceId)
            let dev = outputs_device_get(deviceId)!

            // Issuer arms the waiter (this is what player/engine does right before
            // calling airplay_device_start, which returns N=1).
            let cbId = outputs_callback_add(dev, recordingStatusCb)
            #expect(cbId >= 0, "callback_add must yield a valid id")

            // Backend reports STREAMING once (the terminal completion for start).
            outputs_cb(cbId, deviceId, OUTPUT_STATE_STREAMING)

            // Nothing delivered until the deferred pass runs (re-entrancy safety).
            #expect(recorder.completionCalls.count == 0, "delivery must be deferred, not inline")

            outputs_cb_deferred_run()

            // Exactly one completion, carrying the right id/device/state.
            #expect(recorder.completionCalls.count == 1)
            #expect(recorder.completionCalls.first?.callbackId == cbId)
            #expect(recorder.completionCalls.first?.deviceId == deviceId)
            #expect(recorder.completionCalls.first?.state == OUTPUT_STATE_STREAMING.rawValue)

            // Status cb also fired once, with a live device, and device->state updated.
            #expect(recorder.statusCbCalls.count == 1)
            #expect(recorder.statusCbCalls.first?.devicePresent == true)
            #expect(outputs_device_get(deviceId)?.pointee.state.rawValue
                    == OUTPUT_STATE_STREAMING.rawValue)

            // The slot is spent: a second drain delivers nothing (no double-count).
            outputs_cb_deferred_run()
            #expect(recorder.completionCalls.count == 1, "id must fire exactly once")
        }

        // MARK: - REAL AP2 device_start terminal is CONNECTED (2026-07-16 first-light).
        //
        // Against a real AirPlay 2 buffered receiver (Sonos Move), the vendored sender
        // reports device_start's single completion as OUTPUT_STATE_CONNECTED (state=2)
        // — AIRPLAY_SEQ_START_PLAYBACK.on_success == session_connected (airplay.c:3620,
        // 1338). This is the exact callback observed on hardware. Assert it flows
        // through the engine hook once, carrying CONNECTED, so the async waiter can
        // resolve. (The Swift-side terminal classification of .connected is covered in
        // AirPlayEngineAPITests.outputStateTerminalClassification.)
        @Test func airPlay2StartReportsConnected() {
            let deviceId: UInt64 = 0x542A1B79089E // the real Sonos Move device id
            // A live device_start has an attached session; keep it advertised so the
            // drain doesn't drop it (the CONNECTED report is NOT a teardown).
            makeDevice(id: deviceId, advertised: true, session: true)
            let dev = outputs_device_get(deviceId)!
            let cbId = outputs_callback_add(dev, recordingStatusCb)

            // The single completion the RTSP state machine fires at end of
            // START_PLAYBACK (session_connected -> session_status -> outputs_cb).
            outputs_cb(cbId, deviceId, OUTPUT_STATE_CONNECTED)
            outputs_cb_deferred_run()

            #expect(recorder.completionCalls.count == 1,
                    "CONNECTED is device_start's sole terminal — must fire once")
            #expect(recorder.completionCalls.first?.callbackId == cbId)
            #expect(recorder.completionCalls.first?.deviceId == deviceId)
            #expect(recorder.completionCalls.first?.state == OUTPUT_STATE_CONNECTED.rawValue)
            // device->state advanced to CONNECTED; device survives (session live).
            #expect(outputs_device_get(deviceId)?.pointee.state.rawValue
                    == OUTPUT_STATE_CONNECTED.rawValue)
        }

        // MARK: - Failure-after-connect: once CONNECTED spent the id (session_status
        // set callback_id=-1), the later RTSP-close failure fires outputs_cb(-1,…),
        // which is a defensive no-op. This is the OTHER half of the first-light hang:
        // if the CONNECTED completion is dropped upstream, the failure CANNOT recover
        // the waiter. Assert the -1 report delivers nothing (the waiter must be
        // released by the CONNECTED report, not this one).
        @Test func failureAfterConnectIsNoOpOnSpentId() {
            let deviceId: UInt64 = 0x542A1B79089E
            makeDevice(id: deviceId, advertised: true, session: true)
            let dev = outputs_device_get(deviceId)!
            let cbId = outputs_callback_add(dev, recordingStatusCb)

            // 1) CONNECTED fires and is delivered — the id is now spent.
            outputs_cb(cbId, deviceId, OUTPUT_STATE_CONNECTED)
            outputs_cb_deferred_run()
            #expect(recorder.completionCalls.count == 1)

            // 2) The receiver later closes RTSP; session_status runs with callback_id
            //    already -1 (spent). outputs_cb(-1,…) must be ignored — no second
            //    completion, no crash.
            outputs_cb(-1, deviceId, OUTPUT_STATE_FAILED)
            outputs_cb_deferred_run()
            #expect(recorder.completionCalls.count == 1,
                    "spent id (-1) must not deliver a second completion")
        }

        // MARK: - Error path: FAILED still unblocks (never hangs).

        @Test func errorPathFailedStillCompletes() {
            let deviceId: UInt64 = 0xC0FFEE
            makeDevice(id: deviceId)
            let dev = outputs_device_get(deviceId)!
            let cbId = outputs_callback_add(dev, recordingStatusCb)

            outputs_cb(cbId, deviceId, OUTPUT_STATE_FAILED)
            outputs_cb_deferred_run()

            #expect(recorder.completionCalls.count == 1, "error path must unblock the waiter")
            #expect(recorder.completionCalls.first?.state == OUTPUT_STATE_FAILED.rawValue)
        }

        // MARK: - Password path: AUTH -> PASSWORD is a terminal report, fires once.

        @Test func passwordPathCompletesOnce() {
            let deviceId: UInt64 = 0x50
            makeDevice(id: deviceId)
            let dev = outputs_device_get(deviceId)!
            let cbId = outputs_callback_add(dev, recordingStatusCb)

            outputs_cb(cbId, deviceId, OUTPUT_STATE_PASSWORD)
            outputs_cb_deferred_run()

            #expect(recorder.completionCalls.count == 1)
            #expect(recorder.completionCalls.first?.state == OUTPUT_STATE_PASSWORD.rawValue)
        }

        // MARK: - §4c auth-retry / ipv6->ipv4: same callback_id survives a session
        // teardown and is re-used by a new session; still exactly ONE completion.

        @Test func authRetryIdHandoffFiresExactlyOnce() {
            let deviceId: UInt64 = 0x6A6A
            makeDevice(id: deviceId)
            let dev = outputs_device_get(deviceId)!

            // Original device_start arms callback_id.
            let cbId = outputs_callback_add(dev, recordingStatusCb)

            // start_retry (airplay.c:2990) tears down the old session WITHOUT firing
            // (callback_id was moved out first) and starts a NEW session re-using the
            // SAME id. Critically, session teardown must NOT clear the pending slot —
            // so we deliberately do NOT call outputs_callback_remove here. The new
            // session simply carries `cbId` forward and eventually reports once.
            #expect(outputs_callback_get(dev) != nil,
                    "pending slot must survive session teardown (contract §4c)")

            // New session reaches STREAMING and reports once against the same id.
            outputs_cb(cbId, deviceId, OUTPUT_STATE_STREAMING)
            outputs_cb_deferred_run()

            #expect(recorder.completionCalls.count == 1,
                    "id survives retry -> exactly one completion")
            #expect(recorder.completionCalls.first?.callbackId == cbId)
        }

        // MARK: - Replace-on-add: a new op on the same device overwrites the old
        // registration (one pending callback per device).

        @Test func replaceOnAddSameDevice() {
            let deviceId: UInt64 = 0x77
            makeDevice(id: deviceId)
            let dev = outputs_device_get(deviceId)!

            let firstId = outputs_callback_add(dev, otherStatusCb)
            let secondId = outputs_callback_add(dev, recordingStatusCb)
            #expect(firstId == secondId,
                    "replace-on-add reuses the freed slot for the same device")

            outputs_cb(secondId, deviceId, OUTPUT_STATE_CONNECTED)
            outputs_cb_deferred_run()

            // Only the surviving (second) registration delivers, once.
            #expect(recorder.completionCalls.count == 1)
            #expect(recorder.statusCbCalls.count == 1)
        }

        // MARK: - N=0 flush (not streaming): issuer registers NO waiter, so nothing
        // is ever delivered and nothing hangs.

        @Test func zeroCallbackOpRegistersNoWaiter() {
            let deviceId: UInt64 = 0x99
            makeDevice(id: deviceId)

            // device_flush returned 0 -> the issuer must NOT arm a waiter. We model
            // that by simply not calling outputs_callback_add. A drain delivers nothing.
            outputs_cb_deferred_run()

            #expect(recorder.completionCalls.count == 0, "N=0 op must never produce a completion")
        }

        // MARK: - Defensive no-ops: illegal ids are ignored, never hang/crash.

        @Test func defensiveIllegalIdsAreNoOps() {
            let deviceId: UInt64 = 0x11
            makeDevice(id: deviceId)

            // Negative id (the "no callback promised" sentinel airplay.c clears to -1).
            outputs_cb(-1, deviceId, OUTPUT_STATE_STREAMING)
            // Out-of-range id (>= OUTPUTS_MAX_CALLBACKS == 64).
            outputs_cb(64, deviceId, OUTPUT_STATE_STREAMING)
            outputs_cb(9999, deviceId, OUTPUT_STATE_STREAMING)
            // In-range but empty slot (no callback_add was done for it).
            outputs_cb(5, deviceId, OUTPUT_STATE_STREAMING)

            outputs_cb_deferred_run()
            #expect(recorder.completionCalls.count == 0,
                    "illegal ids must be ignored, not delivered")
        }

        // MARK: - Teardown/stop: stopped device with no advertise/session is removed
        // by the drain (device delivered as NULL), still exactly one completion.

        @Test func stopRemovesDeadDeviceAndDeliversNull() {
            let deviceId: UInt64 = 0xDEAD
            // advertised=false, session=nil -> the drain drops it from the registry.
            makeDevice(id: deviceId, advertised: false, session: false)
            let dev = outputs_device_get(deviceId)!
            let cbId = outputs_callback_add(dev, recordingStatusCb)

            outputs_cb(cbId, deviceId, OUTPUT_STATE_STOPPED)
            outputs_cb_deferred_run()

            #expect(recorder.completionCalls.count == 1)
            #expect(recorder.completionCalls.first?.state == OUTPUT_STATE_STOPPED.rawValue)
            // Status cb saw a NULL device (it left the building).
            #expect(recorder.statusCbCalls.first?.devicePresent == false)
            // And it's gone from the registry.
            #expect(outputs_device_get(deviceId) == nil)
        }

        // MARK: - Multiple independent devices in flight: each fires once, no cross-talk.

        @Test func multipleDevicesEachCompleteOnce() {
            let ids: [UInt64] = [0x1, 0x2, 0x3]
            var cbIds: [Int32] = []
            for id in ids {
                makeDevice(id: id)
                let dev = outputs_device_get(id)!
                cbIds.append(outputs_callback_add(dev, recordingStatusCb))
            }
            // All distinct slots.
            #expect(Set(cbIds).count == ids.count)

            for (i, id) in ids.enumerated() {
                outputs_cb(cbIds[i], id, OUTPUT_STATE_STREAMING)
            }
            outputs_cb_deferred_run()

            #expect(recorder.completionCalls.count == ids.count)
            #expect(Set(recorder.completionCalls.map { $0.deviceId }) == Set(ids))
        }

        // MARK: - removeOutput TOCTOU guard (crash fix, A2)
        //
        // A receiver-side RTSP drop frees the airplay_session and NULLs
        // device->session (shims/outputs.c outputs_device_session_remove) while the
        // device stays registered (FAILED, not yet .stopped). removeOutput's issue
        // closure must not call the vendored device_stop against a NULL session
        // (airplay_device_stop dereferences it unconditionally -> EXC_BAD_ACCESS).
        // startOp swaps in issueOverride under test, so the guard predicate is
        // extracted to `AirPlayEngine.stopSessionIsLive` and exercised directly here.

        @Test func stopSessionIsLiveFalseWhenSessionIsNull() {
            let dev = makeDevice(id: 0xCAFE, session: false)
            #expect(!AirPlayEngine.stopSessionIsLive(dev))
        }

        @Test func stopSessionIsLiveTrueWhenSessionIsSet() {
            let dev = makeDevice(id: 0xCAFE + 1, session: true)
            #expect(AirPlayEngine.stopSessionIsLive(dev))
        }

        // MARK: - Flush and callback reset reach the sender that owns the device
        //
        // The session pointer is opaque: an airplay_session for an AirPlay 2
        // device, a raop_session for AirPlay 1. Only the owning sender may cast
        // it. The real senders are swapped for recording fakes, which never
        // touch the dummy session pointer.

        private func withFakeSenders(_ body: () -> Void) {
            let savedAirplay = (output_airplay.device_flush, output_airplay.device_cb_set)
            let savedRaop = (output_raop.device_flush, output_raop.device_cb_set)
            output_airplay.device_flush = fakeAirplayFlush
            output_airplay.device_cb_set = fakeAirplayCbSet
            output_raop.device_flush = fakeRaopFlush
            output_raop.device_cb_set = fakeRaopCbSet
            _ = senderCallLog.take()
            defer {
                (output_airplay.device_flush, output_airplay.device_cb_set) = savedAirplay
                (output_raop.device_flush, output_raop.device_cb_set) = savedRaop
            }
            body()
        }

        /// The defect this turns red: `flushOutput` called the AirPlay 2 sender's
        /// flush for every device, which read an AirPlay 1 speaker's raop_session
        /// as an airplay_session and crashed in payload_make_flush (SIGSEGV,
        /// 1.2.0 through 1.4.1).
        @Test func flushReachesTheSenderThatOwnsTheDevice() {
            let raop = addListing(id: 0xF1A1, type: OUTPUT_TYPE_RAOP)
            let airplay = addListing(id: 0xF1A2, type: OUTPUT_TYPE_AIRPLAY)
            raop.pointee.session = UnsafeMutableRawPointer(bitPattern: 0x1)
            airplay.pointee.session = UnsafeMutableRawPointer(bitPattern: 0x1)
            defer { raop.pointee.session = nil; airplay.pointee.session = nil }

            withFakeSenders {
                #expect(AirPlayEngine.issueFlush(raop, 3) == 1)
                #expect(senderCallLog.take() == ["raop.flush"])
                #expect(AirPlayEngine.issueFlush(airplay, 4) == 1)
                #expect(senderCallLog.take() == ["airplay.flush"])
            }
        }

        /// The defect this turns red: a timed-out op's cleanup reset the session
        /// callback through the AirPlay 2 sender for every device, writing into
        /// an AirPlay 1 speaker's raop_session as if it were an airplay_session.
        @Test func callbackResetReachesTheSenderThatOwnsTheDevice() {
            let raop = addListing(id: 0xF1A3, type: OUTPUT_TYPE_RAOP)
            let idle = addListing(id: 0xF1A4, type: OUTPUT_TYPE_RAOP)
            raop.pointee.session = UnsafeMutableRawPointer(bitPattern: 0x1)
            defer { raop.pointee.session = nil }

            withFakeSenders {
                AirPlayEngine.clearSessionCallback(raop)
                #expect(senderCallLog.take() == ["raop.cb_set"])
                // No session: nothing to reset, and no sender is called.
                AirPlayEngine.clearSessionCallback(idle)
                #expect(senderCallLog.take().isEmpty)
                #expect(AirPlayEngine.issueFlush(idle, 5) == 0)
                #expect(senderCallLog.take().isEmpty)
            }
        }

        /// The defect this turns red: a retry after a start timed out called the
        /// sender's start again, which put a second session on top of the one
        /// still connecting.
        @Test func startJoinsTheSessionATimedOutStartLeft() {
            let leftover = addListing(id: 0xF1A5, type: OUTPUT_TYPE_RAOP)
            let idle = addListing(id: 0xF1A6, type: OUTPUT_TYPE_RAOP)
            leftover.pointee.session = UnsafeMutableRawPointer(bitPattern: 0x1)
            defer { leftover.pointee.session = nil }
            let savedStart = output_raop.device_start
            output_raop.device_start = fakeRaopStart
            defer { output_raop.device_start = savedStart }

            withFakeSenders {
                #expect(AirPlayEngine.issueStart(leftover, 6) == 1)
                #expect(senderCallLog.take() == ["raop.cb_set"])
                // No session: the sender starts one.
                #expect(AirPlayEngine.issueStart(idle, 7) == 1)
                #expect(senderCallLog.take() == ["raop.start"])
            }
        }

        // MARK: - A speaker advertising both AirPlay 2 and AirPlay 1
        //
        // Discovery feeds both listings under one id; outputs_device_add keeps
        // AirPlay 2 (PREFER_AIRPLAY2) whichever arrives first, never swaps a device
        // with a live session, and player_device_remove ignores the other
        // protocol's listing going away.

        @discardableResult
        private func addListing(id: UInt64, type: output_types, address: String? = nil)
            -> UnsafeMutablePointer<output_device>
        {
            let dev = UnsafeMutablePointer<output_device>.allocate(capacity: 1)
            dev.initialize(to: output_device())
            dev.pointee.id = id
            dev.pointee.type = type
            if let address { dev.pointee.v4_address = strdup(address); dev.pointee.v4_port = 7000 }
            return outputs_device_add(dev, false)!
        }

        /// The defect this turns red: the AirPlay 1 listing arriving first kept the
        /// speaker on AirPlay 1 for the whole run (the merge rule was dropped).
        @Test func airPlay2ListingReplacesEarlierAirPlay1() {
            let first = addListing(id: 0xD0A1, type: OUTPUT_TYPE_RAOP)
            // What the host wrote onto the AirPlay 1 entry must survive the swap
            // (a per-app bind sets stream_id before device_start).
            first.pointee.stream_id = 7
            first.pointee.volume = 42
            first.pointee.auth_key = strdup("pairing-key")
            let kept = addListing(id: 0xD0A1, type: OUTPUT_TYPE_AIRPLAY)
            #expect(kept.pointee.type == OUTPUT_TYPE_AIRPLAY)
            #expect(outputs_device_get(0xD0A1)?.pointee.type == OUTPUT_TYPE_AIRPLAY)
            #expect(kept.pointee.stream_id == 7)
            #expect(kept.pointee.volume == 42)
            #expect(kept.pointee.auth_key.map { String(cString: $0) } == "pairing-key")
        }

        /// The defect this turns red: a later AirPlay 1 listing overrode AirPlay 2.
        @Test func airPlay1ListingIsIgnoredAfterAirPlay2() {
            addListing(id: 0xD0A2, type: OUTPUT_TYPE_AIRPLAY)
            let kept = addListing(id: 0xD0A2, type: OUTPUT_TYPE_RAOP)
            #expect(kept.pointee.type == OUTPUT_TYPE_AIRPLAY)
        }

        /// The defect this turns red: swapping a playing AirPlay 1 device for its
        /// AirPlay 2 listing freed the live session out from under the sender.
        @Test func playingDeviceKeepsItsBackend() {
            let playing = addListing(id: 0xD0A3, type: OUTPUT_TYPE_RAOP)
            playing.pointee.session = UnsafeMutableRawPointer(bitPattern: 0x1)
            let kept = addListing(id: 0xD0A3, type: OUTPUT_TYPE_AIRPLAY)
            #expect(kept == playing)
            #expect(kept.pointee.type == OUTPUT_TYPE_RAOP)
            #expect(kept.pointee.held_upgrade?.pointee.type == OUTPUT_TYPE_AIRPLAY)
            // Still playing: nothing is swapped yet.
            #expect(outputs_device_apply_held_upgrade(0xD0A3) == playing)
            playing.pointee.session = nil
        }

        /// The defect this turns red: a speaker whose AirPlay 2 listing arrived
        /// mid-session stayed on AirPlay 1 for good, since discovery never feeds
        /// an unchanged listing again.
        @Test func heldAirPlay2ListingAppliesAfterSession() {
            let playing = addListing(id: 0xD0A5, type: OUTPUT_TYPE_RAOP)
            playing.pointee.session = UnsafeMutableRawPointer(bitPattern: 0x1)
            addListing(id: 0xD0A5, type: OUTPUT_TYPE_AIRPLAY)
            playing.pointee.session = nil
            let after = outputs_device_apply_held_upgrade(0xD0A5)
            #expect(after?.pointee.type == OUTPUT_TYPE_AIRPLAY)
            #expect(after?.pointee.held_upgrade == nil)
        }

        /// The defect this turns red: a held AirPlay 2 listing whose speaker then
        /// stopped advertising AirPlay 2 was still swapped in at the next start.
        @Test func heldListingDroppedWhenItsProtocolGoes() {
            let playing = addListing(id: 0xD0A6, type: OUTPUT_TYPE_RAOP)
            playing.pointee.session = UnsafeMutableRawPointer(bitPattern: 0x1)
            addListing(id: 0xD0A6, type: OUTPUT_TYPE_AIRPLAY)
            outputs_device_drop_held_upgrade(0xD0A6)
            #expect(playing.pointee.held_upgrade == nil)
            playing.pointee.session = nil
            #expect(outputs_device_apply_held_upgrade(0xD0A6)?.pointee.type == OUTPUT_TYPE_RAOP)
        }

        /// The defect this turns red: the AirPlay 1 listing going away cleared the
        /// address of the AirPlay 2 entry kept under the same id.
        @Test func otherProtocolRemovalKeepsAddress() {
            addListing(id: 0xD0A4, type: OUTPUT_TYPE_AIRPLAY, address: "192.0.2.4")
            let gone = UnsafeMutablePointer<output_device>.allocate(capacity: 1)
            gone.initialize(to: output_device())
            gone.pointee.id = 0xD0A4
            gone.pointee.type = OUTPUT_TYPE_RAOP
            gone.pointee.v4_port = 1
            #expect(player_device_remove(gone) == 0)
            let kept = outputs_device_get(0xD0A4)
            #expect(kept?.pointee.v4_address.map { String(cString: $0) } == "192.0.2.4")
        }
    }
}
