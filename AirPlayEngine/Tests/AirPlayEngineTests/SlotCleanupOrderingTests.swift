// A9-F4 regression: a TIMED-OUT op's C-slot cleanup must never clobber the NEXT
// op that reuses the same callback slot on the same device.
//
// SCOPE: BUILD + HEADLESS ONLY (no engine thread, no libevent, no real device).
// These tests drive the wrapper's timeout path through the REAL C dispatcher
// (shims/outputs.c) via the headless test seam, exactly like AirPlayEngineAPITests.
//
// WHAT THIS PROVES (and what it can't). The A9-F4 ordering guarantee rests on
// three composed facts documented at `AirPlayEngine.scheduleSlotCleanup`:
//   (1) per-id op serialization (B5.1) — the next same-id op can't arm until the
//       timed-out startOp returns and releases the op gate;
//   (2) the timeout enqueues the slot cleanup STRICTLY BEFORE it resumes the
//       awaiting continuation (so cleanup is ordered before the next op's arm);
//   (3) the engine-thread work queue is FIFO (libevent's order-preserving
//       `event_base_once(tv=NULL)`).
// Facts (1) and (2) are the load-bearing invariants — they hold identically in
// production and headless. In HEADLESS mode `scheduleSlotCleanup` runs the
// cleanup INLINE before the resume (headlessFlag == true), so these tests can
// assert the observable contract deterministically: by the time a timed-out
// addOutput's throw is observed, the leaked slot is ALREADY cleared, and a next
// op reusing that slot resolves normally instead of being clobbered/hung. Fact
// (3)'s libevent FIFO ordering has no engine thread in headless mode and is
// covered by reasoning + libevent's source guarantee, not by these tests.
//
// REGRESSION VALUE: if someone reorders `scheduleSlotCleanup` to run AFTER the
// continuation resumes, or drops the per-id serialization (B5.1), the second op
// below would arm slot 0, then the late cleanup would memset slot 0 out from
// under it — the delivered completion would find no armed callback and the op
// would hang to its own timeout. testReusedSlotAfterTimeoutIsNotClobbered turns
// that into a hard failure.

import Foundation
import Testing
@testable import AirPlayEngine
import CAirPlayEngine

/// Devices whose session callback the fake AirPlay 1 sender below was asked to
/// reset. The fake is `@convention(c)` and cannot capture, so it records here;
/// the suite is serialized, so one test owns it at a time.
private final class SessionCallbackResetLog: @unchecked Sendable {
    private let lock = NSLock()
    private var deviceIDs: [UInt64] = []

    func record(_ deviceID: UInt64) {
        lock.lock(); defer { lock.unlock() }
        deviceIDs.append(deviceID)
    }

    func take() -> [UInt64] {
        lock.lock(); defer { lock.unlock() }
        defer { deviceIDs.removeAll() }
        return deviceIDs
    }
}

private let sessionCallbackResetLog = SessionCallbackResetLog()

private let recordingRaopCbSet: @convention(c) (UnsafeMutablePointer<output_device>?, Int32) -> Void = { device, callbackId in
    guard let device, callbackId == -1 else { return }
    sessionCallbackResetLog.record(device.pointee.id)
}

// `shims/outputs.c`'s device/callback registry is process-global C state, so
// this suite nests into the package's one `.serialized` parent (see
// SerializedEngineStateSuite.swift). Do NOT repeat `.serialized` here.
extension SerializedEngineState {

    // setUp/tearDown were symmetric (both reset the dispatcher + drain the
    // registry), so per the cookbook's §11(a) guidance the reset folds into
    // `init` alone — no `deinit` needed, so this stays a `struct`.
    @Suite struct SlotCleanupOrderingTests {

        init() {
            outputs_dispatcher_reset()
            drainRegistry()
        }

        // MARK: helpers (local copies of the AirPlayEngineAPITests seams)

        @discardableResult
        private func makeRegistryDevice(id: UInt64, state: output_device_state = OUTPUT_STATE_STOPPED) -> UInt64 {
            let dev = UnsafeMutablePointer<output_device>.allocate(capacity: 1)
            dev.initialize(to: output_device())
            dev.pointee.id = id
            let canonical = outputs_device_add(dev, false)!
            canonical.pointee.advertised = 1 // survive the deferred drain
            canonical.pointee.state = state
            return id
        }

        private func drainRegistry() {
            while let head = outputs_list() { outputs_device_remove(head) }
        }

        /// Fire a synthetic backend completion for `id` on slot `cbIdSlot` through the
        /// REAL dispatcher (what the RTSP state machine does at device_start's end).
        private func fireCompletion(id: UInt64, cbIdSlot: Int32, state: output_device_state) {
            outputs_cb(cbIdSlot, id, state)
            outputs_cb_deferred_run()
        }

        /// Fire slot 0's completion once its REGISTRY waiter is armed (not merely once
        /// the C callback slot is filled — the wrapper arms the C slot before the
        /// registry waiter, and a completion into that window would be dropped).
        private func fireSlot0WhenArmed(
            id: UInt64,
            state: output_device_state,
            engine: AirPlayEngine
        ) async throws {
            await SuiteWait.until("the waiter for device \(String(format: "0x%llX", id)) is armed") {
                engine.waiterIsArmedForTest(callbackId: 0)
            }
            // An actor call runs only after startOp's headless body (arm, issue) has finished.
            if await engine.hasArmedWaiterForTest(callbackId: 0) {
                fireCompletion(id: id, cbIdSlot: 0, state: state)
            }
        }

        /// Whether the C callback register has ANY armed slot for this device.
        private func deviceHasArmedSlot(_ id: UInt64) -> Bool {
            guard let device = outputs_device_get(id) else { return false }
            return outputs_callback_get(device) != nil
        }

        // MARK: - A timed-out op frees its C slot BEFORE startOp returns.
        //
        // Proves facts (1)+(2): in headless mode the slot cleanup runs inline inside
        // `onTimeout` BEFORE the continuation is resumed, so by the time the awaiting
        // `addOutput` observes the `.opTimedOut` throw the leaked slot is already
        // cleared — the cleanup is strictly ordered before startOp returns (and thus
        // before its `defer releaseOp`, and thus before any next op can arm).
        @Test func timedOutOpCleansItsSlotBeforeReturning() async throws {
            let id = OutputID(rawValue: 0xA9F4_0001)
            makeRegistryDevice(id: id.rawValue)

            let engine = AirPlayEngine()
            // N=1 arms a real waiter; never deliver -> only the timeout can resolve
            // it. The timeout is long enough never to fire on its own; the test
            // moves the op's real timer to fire now.
            await engine.enterHeadlessTestMode(issue: { _, _ in 1 }, opTimeout: 60)
            await engine.registerKnownOutputForTest(id)

            let op = Task { () -> Error? in
                do { try await engine.addOutput(id); return nil }
                catch { return error }
            }
            await SuiteWait.until("the op's registry waiter is armed") {
                engine.waiterIsArmedForTest(callbackId: 0)
            }
            // An actor call runs only after startOp's headless body (arm, issue) has finished.
            #expect(await engine.hasArmedWaiterForTest(callbackId: 0))
            #expect(engine.expireOpTimeoutForTest(callbackId: 0), "the armed op must carry a timeout timer")
            let opError = await op.value
            #expect(opError as? AirPlayEngineError == .opTimedOut,
                    "a stalled op must throw opTimedOut (got \(String(describing: opError)))")

            // The load-bearing assertion: the timed-out op's slot is ALREADY cleared
            // the instant its throw is observed. If cleanup were deferred past the
            // resume, this slot would still be armed here.
            #expect(!deviceHasArmedSlot(id.rawValue),
                       "timed-out op must free its callback slot before startOp returns")

            await engine.stop()
        }

        // MARK: - The NEXT op reusing the timed-out op's slot is NOT clobbered.
        //
        // A on `id` times out (cleanup clears slot 0). B on the SAME `id` then reuses
        // slot 0, its completion is delivered, and it resolves STREAMING. A late/mis-
        // ordered cleanup would have wiped B's freshly-armed slot 0, so its delivered
        // completion would find no waiter and B would hang to its own timeout instead.
        @Test func reusedSlotAfterTimeoutIsNotClobbered() async throws {
            let id = OutputID(rawValue: 0xA9F4_0002)
            makeRegistryDevice(id: id.rawValue)

            let engine = AirPlayEngine()
            await engine.enterHeadlessTestMode(issue: { _, _ in 1 }, opTimeout: 60)
            await engine.registerKnownOutputForTest(id)

            // Op A: never delivered -> its timer is moved to fire now. Its cleanup
            // clears slot 0.
            let opA = Task { () -> Error? in
                do { try await engine.addOutput(id); return nil }
                catch { return error }
            }
            await SuiteWait.until("op A's registry waiter is armed") {
                engine.waiterIsArmedForTest(callbackId: 0)
            }
            // An actor call runs only after startOp's headless body (arm, issue) has finished.
            #expect(await engine.hasArmedWaiterForTest(callbackId: 0))
            #expect(engine.expireOpTimeoutForTest(callbackId: 0), "op A must carry a timeout timer")
            let opAError = await opA.value
            #expect(opAError as? AirPlayEngineError == .opTimedOut,
                    "op A must time out (got \(String(describing: opAError)))")
            #expect(!deviceHasArmedSlot(id.rawValue),
                       "op A's slot must be cleared before op B arms")

            // Op B: same id, reuses slot 0, delivered promptly -> must succeed.
            async let opB: Void = engine.addOutput(id)
            try await fireSlot0WhenArmed(id: id.rawValue, state: OUTPUT_STATE_STREAMING, engine: engine)
            do {
                try await opB
            } catch {
                Issue.record("op B reusing the timed-out slot must resolve, not fail/hang: \(error)")
            }

            let state = await engine.stateOf(id)
            #expect(state == .streaming,
                       "op B on the reused slot must complete normally (not clobbered by A's cleanup)")

            await engine.stop()
        }

        // MARK: - A cleanup the engine thread reaches late leaves ANOTHER device's op alone.
        //
        // On the engine thread a timed-out op's late report can free its slot, and
        // another device's queued op can take that slot, before the queued cleanup
        // runs. Headless cleanup runs inline, so the test runs A's cleanup a second
        // time once op B holds the slot.
        //
        // Turns red if the cleanup clears the callback slot without checking that
        // no waiter is armed for it, or stops resetting the timed-out device's
        // session callback when it leaves the slot alone.
        @Test func lateCleanupLeavesAnotherDevicesOpOnTheReusedSlot() async throws {
            let idA = OutputID(rawValue: 0xA9F4_0003)
            let idB = OutputID(rawValue: 0xA9F4_0004)
            makeRegistryDevice(id: idA.rawValue)
            makeRegistryDevice(id: idB.rawValue)

            let engine = AirPlayEngine()
            await engine.enterHeadlessTestMode(issue: { _, _ in 1 }, opTimeout: 60)
            await engine.registerKnownOutputForTest(idA)
            await engine.registerKnownOutputForTest(idB)

            // Op A times out and its inline cleanup frees slot 0, which is the
            // state A's late report leaves on the engine thread.
            let opA = Task { () -> Error? in
                do { try await engine.addOutput(idA); return nil }
                catch { return error }
            }
            await SuiteWait.until("op A's registry waiter is armed") {
                engine.waiterIsArmedForTest(callbackId: 0)
            }
            // An actor call runs only after startOp's headless body (arm, issue) has finished.
            #expect(await engine.hasArmedWaiterForTest(callbackId: 0))
            #expect(engine.expireOpTimeoutForTest(callbackId: 0), "op A must carry a timeout timer")
            let opAError = await opA.value
            #expect(opAError as? AirPlayEngineError == .opTimedOut,
                    "op A must time out (got \(String(describing: opAError)))")

            // Op B, on another device, takes the freed slot 0.
            let opB = Task { () -> Error? in
                do { try await engine.addOutput(idB); return nil }
                catch { return error }
            }
            await SuiteWait.until("op B's registry waiter is armed") {
                engine.waiterIsArmedForTest(callbackId: 0)
            }
            // An actor call runs only after startOp's headless body (arm, issue) has finished.
            #expect(await engine.hasArmedWaiterForTest(callbackId: 0))
            #expect(deviceHasArmedSlot(idB.rawValue), "op B must hold a callback slot")

            // A's cleanup arrives now. A still has its session: a dummy pointer,
            // which the recording fake never touches.
            let deviceA = outputs_device_get(idA.rawValue)!
            deviceA.pointee.type = OUTPUT_TYPE_RAOP
            deviceA.pointee.session = UnsafeMutableRawPointer(bitPattern: 0x1)
            let savedCbSet = output_raop.device_cb_set
            output_raop.device_cb_set = recordingRaopCbSet
            _ = sessionCallbackResetLog.take()
            engine.runSlotCleanupForTest(callbackId: 0, id: idA)
            output_raop.device_cb_set = savedCbSet
            deviceA.pointee.session = nil

            #expect(sessionCallbackResetLog.take() == [idA.rawValue],
                    "the late cleanup must reset the timed-out device's session callback and no other")
            let slotKept = deviceHasArmedSlot(idB.rawValue)
            #expect(slotKept, "op A's late cleanup must not clear the slot op B holds")
            if slotKept {
                fireCompletion(id: idB.rawValue, cbIdSlot: 0, state: OUTPUT_STATE_STREAMING)
            } else {
                // No report can reach op B through a cleared slot, so its timer ends it.
                _ = engine.expireOpTimeoutForTest(callbackId: 0)
            }
            let opBError = await opB.value
            #expect(opBError == nil,
                    "op B must resolve from its own completion (got \(String(describing: opBError)))")
            let state = await engine.stateOf(idB)
            #expect(state == .streaming)

            await engine.stop()
        }
    }
}
