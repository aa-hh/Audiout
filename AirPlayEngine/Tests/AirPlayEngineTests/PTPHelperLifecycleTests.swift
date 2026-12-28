// PLAN-AIRPLAY-COEXISTENCE.md T2 — the ptp-helper's on-demand lifecycle,
// exercised against the REAL built binary as a subprocess.
//
// T2 turns the helper from a RunAtLoad+KeepAlive daemon that owns UDP 319/320
// forever into a demand-started process that gives the ports back: it retries
// the bind while macOS is still letting go of them, and it exits by itself
// once no PTP peer has been active for a while, so launchd releases the ports
// to macOS's own AirPlay. Neither half is observable from inside the test
// process — "did it exit, and with what status?" is a process-level question —
// so these tests launch `.build/<config>/ptp-helper` and watch it.
//
// Unprivileged and hermetic, following PTPHelperIPCTests.swift's conventions:
//   - high test ports only (30319/30320, NEVER 319/320 — no root in tests),
//   - a test-only shm name, so the subprocess never has to shm_unlink() the
//     real root daemon's root-owned /airptp_shm (which would fail, and take
//     the test with it, on any machine where the shipped daemon is
//     installed),
//   - the peer is added over 127.0.0.1 loopback only (firewall rule: an
//     all-interfaces listener is what triggers macOS's "accept incoming
//     connections?" prompt on every `swift test`).
//
// Deliberately NOT covered (needs launchd + a signed build): the
// AUDIOUT_PTP_MACH_SERVICE check-in. `xpc_connection_create_mach_service`
// with the LISTENER flag only works for a name launchd has actually vended to
// the process from its plist's MachServices dictionary, which an
// unprivileged test cannot arrange. The env var is left unset here, which is
// exactly the "no check-in" path the helper must keep supporting.

import Testing
import Foundation
import os
import PTPHelperTestSupport

// Nests under `SerializedLibairptpState` (SerializedLibairptpStateSuite.swift),
// the shared `.serialized` parent for everything that drives `libairptp`'s
// process globals — `airptp_event_port` / `airptp_general_port` /
// `airptp_shm_name`, written by `ptp_test_ports_override()`,
// `ptp_test_shm_name_override()` and (less obviously) by
// `airptp_daemon_find()`, which copies the found daemon's ports into the port
// globals. `.serialized` on this suite alone would NOT do: that only orders
// tests *within* a suite, and the collision that matters is between files —
// this suite's `find()` rewriting the port globals out from under
// `PTPHelperIPCTests`' `peer_add`, and vice versa. Do NOT repeat
// `.serialized` below; it inherits from the parent.

/// High test-only ports, as in `PTPHelperIPCTests.swift`. NEVER 319/320.
/// Not `private`: `PTPYieldBackTests.swift` (T7) reuses these alongside
/// `HelperRun`/`ptpHelperBinaryURL` below to drive the same real subprocess,
/// serialized under the same `SerializedLibairptpState` parent so reusing the
/// fixed high ports/shm name across files is safe (never concurrent).
let ptpLifecycleEventPort: UInt16 = 30319
let ptpLifecycleGeneralPort: UInt16 = 30320

/// Test-only shm name — never the production "/airptp_shm" (see the header).
let ptpLifecycleShmName = "/airptp_shm_lifecycle_test"

extension SerializedLibairptpState {

@Suite(.enabled(
    if: PortBindGate.canBindTestPorts,
    "Could not bind PTP test ports \(ptpLifecycleEventPort)/\(ptpLifecycleGeneralPort); skipping (likely port contention)"
))
final class PTPHelperLifecycleTests {

    deinit {
        // `ptp_test_shm_name_override()` and `airptp_daemon_find()` both write
        // plain C process-globals (libairptp/src/airptp.c) — restore the
        // shipping defaults so nothing leaks into a sibling suite.
        ptp_test_ports_override(319, 320)
        "/airptp_shm".withCString { ptp_test_shm_name_override($0) }
    }

    /// (i) Demand-started, never used: the helper must not sit on the PTP
    /// ports. With no peer ever registering, the startup grace expires, the
    /// idle window elapses, and it exits **0** — status 0 matters as much as
    /// the exit itself, because the launchd plist runs
    /// `KeepAlive={SuccessfulExit:false}` and a non-zero exit here would be a
    /// respawn storm that never gives the ports back.
    @Test func idleExitsOnItsOwnWhenNoPeerEverAppears() throws {
        guard let binary = ptpHelperBinaryURL else {
            Issue.record("ptp-helper binary not found next to the test bundle; set AUDIOUT_PTP_HELPER_BINARY to point at it")
            return
        }

        let run = try HelperRun(binary: binary, idleSecs: 2, graceSecs: 2)
        defer { run.cleanUp() }

        let status = run.waitForExit(timeout: 15)
        #expect(status == 0, "helper should have idle-exited with status 0, got \(String(describing: status)):\n\(run.log)")
    }

    /// (ii) The idle window must never fire under a live session. A peer added
    /// over loopback stays fresh for `AIRPTP_STALE_SECS` (15 s) without any
    /// refresh, so the helper has to keep running well past the point the
    /// idle window would otherwise have fired — and then exit promptly, 0,
    /// once that peer is removed.
    @Test func staysAliveWhileAPeerIsActiveAndExitsAfterItIsRemoved() throws {
        guard let binary = ptpHelperBinaryURL else {
            Issue.record("ptp-helper binary not found next to the test bundle; set AUDIOUT_PTP_HELPER_BINARY to point at it")
            return
        }

        // A generous grace here is not laziness: it decouples the assertion
        // from how long the subprocess takes to publish its shm on a loaded
        // machine. Once the peer registers, `saw_peer` latches and the grace
        // stops mattering — the 2 s idle window is what the test measures.
        let run = try HelperRun(binary: binary, idleSecs: 2, graceSecs: 8)
        defer { run.cleanUp() }

        ptpLifecycleShmName.withCString { ptp_test_shm_name_override($0) }

        guard let clientHdl = findHelperDaemon(within: 6) else {
            Issue.record("the helper never published a findable clock record:\n\(run.log)")
            return
        }
        defer { ptp_test_end(clientHdl) }

        var peerID: UInt32 = 0
        let addRet = "127.0.0.1".withCString { ptp_test_peer_add(&peerID, $0, clientHdl) }
        #expect(addRet == 0, "airptp_peer_add() over loopback failed: \(String(cString: ptp_test_errmsg_get()))")

        // Comfortably longer than the 2 s idle window: a helper that ignored
        // the live peer would already be gone by now.
        Thread.sleep(forTimeInterval: 4)
        #expect(run.process.isRunning, "helper exited while a peer was still active:\n\(run.log)")

        ptp_test_peer_remove(peerID, clientHdl)

        let status = run.waitForExit(timeout: 10)
        #expect(status == 0, "helper should have idle-exited with status 0 after the peer went away, got \(String(describing: status)):\n\(run.log)")
    }

    /// (iii) T9a — the dead-man's watchdog must not mistake ordinary quiet
    /// operation for a wedge. A watchdog threshold comfortably longer than
    /// the idle+grace window below still lets idle exit fire first; if the
    /// watchdog's heartbeat were somehow not kept fresh by a live (not
    /// wedged) service loop, this would hard-exit 1 instead of idle-exiting
    /// 0.
    @Test func watchdogDoesNotMisfireDuringNormalIdleOperation() throws {
        guard let binary = ptpHelperBinaryURL else {
            Issue.record("ptp-helper binary not found next to the test bundle; set AUDIOUT_PTP_HELPER_BINARY to point at it")
            return
        }

        let run = try HelperRun(binary: binary, idleSecs: 2, graceSecs: 2, watchdogSecs: 8)
        defer { run.cleanUp() }

        let status = run.waitForExit(timeout: 15)
        #expect(status == 0, "helper should have idle-exited with status 0 (not a watchdog hard-exit 1), got \(String(describing: status)):\n\(run.log)")
    }

    /// (iv) The watchdog's positive case: a wedged PTP thread with a published
    /// peer count above 0 must end in a hard exit 1. The PTP thread logs every
    /// packet to stderr, so a full, unread stderr pipe blocks it inside a log
    /// write. "Added peer id" is logged after the count is published, so
    /// filling the pipe once that line shows up leaves the count stuck at 1
    /// and idle exit unable to fire.
    // Turns red if the service loop goes back to refreshing the heartbeat on
    // every poll regardless of the PTP thread's tick, or if the watchdog's trip
    // path writes to stderr before `_exit`.
    @Test func watchdogHardExitsWhenThePTPThreadWedgesWithAnActivePeer() async throws {
        guard let binary = ptpHelperBinaryURL else {
            Issue.record("ptp-helper binary not found next to the test bundle; set AUDIOUT_PTP_HELPER_BINARY to point at it")
            return
        }

        // Closed only after `cleanUp()` below: a closed read end would kill
        // the helper with SIGPIPE.
        let pipe = Pipe()
        defer {
            try? pipe.fileHandleForWriting.close()
            try? pipe.fileHandleForReading.close()
        }
        // The watchdog's `_exit` skips libairptp's own shm_unlink, and the dead
        // helper's record stays findable for 15 s after its last stamp.
        defer { _ = shm_unlink(ptpLifecycleShmName) }
        let readFD = pipe.fileHandleForReading.fileDescriptor
        let readFlags = fcntl(readFD, F_GETFL)
        _ = fcntl(readFD, F_SETFL, readFlags | O_NONBLOCK)

        // The write FileHandle, not the Pipe: Process closes its copy of a
        // Pipe's write end, and the fill below needs that end open.
        let run = try HelperRun(
            binary: binary, idleSecs: 2, graceSecs: 30, watchdogSecs: 3,
            standardError: pipe.fileHandleForWriting)
        defer { run.cleanUp() }

        ptpLifecycleShmName.withCString { ptp_test_shm_name_override($0) }

        guard let clientHdl = findHelperDaemon(within: 6) else {
            Issue.record("the helper never published a findable clock record")
            return
        }
        defer { ptp_test_end(clientHdl) }

        var peerID: UInt32 = 0
        let addRet = "127.0.0.1".withCString { ptp_test_peer_add(&peerID, $0, clientHdl) }
        #expect(addRet == 0, "airptp_peer_add() over loopback failed: \(String(cString: ptp_test_errmsg_get()))")

        var helperStderr = ""
        await SuiteWait.until("the helper to log the added peer") {
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = read(readFD, &chunk, chunk.count)
                guard count > 0 else { break }
                helperStderr += String(decoding: chunk[..<count], as: UTF8.self)
            }
            return helperStderr.contains("Added peer id")
        }
        guard helperStderr.contains("Added peer id") else { return }

        // O_NONBLOCK lives on the open file description the helper's stderr
        // shares, so it must come off again: the helper's next write has to
        // block, not fail.
        let writeFD = pipe.fileHandleForWriting.fileDescriptor
        let writeFlags = fcntl(writeFD, F_GETFL)
        _ = fcntl(writeFD, F_SETFL, writeFlags | O_NONBLOCK)
        var byte = UInt8(ascii: "x")
        while write(writeFD, &byte, 1) == 1 {}
        let fillErrno = errno
        _ = fcntl(writeFD, F_SETFL, writeFlags)
        #expect(fillErrno == EAGAIN, "the stderr pipe should have filled up, got errno \(fillErrno)")

        let status = run.waitForExit(timeout: 60)
        #expect(status == 1, "the watchdog should have hard-exited the wedged helper with status 1, got \(String(describing: status)):\n\(helperStderr)")
    }

    /// Polls `airptp_daemon_find()` until the subprocess has published its
    /// clock record. The helper binds, starts and publishes asynchronously
    /// relative to `Process.run()`, so there is nothing to synchronize on but
    /// the shm itself.
    private func findHelperDaemon(within seconds: TimeInterval) -> OpaquePointer? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let hdl = ptp_test_daemon_find() { return hdl }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return ptp_test_daemon_find()
    }
}

} // extension SerializedLibairptpState

// MARK: - Locating the built helper

/// `.build/<config>/AirPlayEngineTests.xctest` sits next to
/// `.build/<config>/ptp-helper` (`swift build --build-tests` builds the
/// executable products too), so the test bundle's own directory is the
/// lookup. `AUDIOUT_PTP_HELPER_BINARY` overrides it for anyone running the
/// suite against a bundled/installed copy. Not `private` — `PTPYieldBackTests`
/// (T7) reuses this lookup; see the reuse note on `ptpLifecycleEventPort`.
let ptpHelperBinaryURL: URL? = {
    let env = ProcessInfo.processInfo.environment["AUDIOUT_PTP_HELPER_BINARY"]
    if let env, !env.isEmpty { return URL(fileURLWithPath: env) }

    let candidate = Bundle(for: SerializedLibairptpState.PTPHelperLifecycleTests.self)
        .bundleURL
        .deletingLastPathComponent()
        .appendingPathComponent("ptp-helper")
    return FileManager.default.isExecutableFile(atPath: candidate.path) ? candidate : nil
}()

// MARK: - Subprocess wrapper

/// One `ptp-helper` subprocess, launched with the T2 timing knobs turned
/// down to test scale. Not `private` — `PTPYieldBackTests` (T7) reuses this
/// wrapper rather than duplicating a second subprocess harness; see the reuse
/// note on `ptpLifecycleEventPort`.
final class HelperRun {
    let process = Process()
    private let logURL: URL
    /// Set, then signalled, by `terminationHandler`, which Foundation calls on
    /// its own queue, so no wait here depends on which thread called `run()`
    /// (PTPYieldBackTests is async and resumes on any thread). Replaces an
    /// unbounded `waitUntilExit()` in `cleanUp`, the one wait in this chain
    /// with no ceiling.
    private let status = OSAllocatedUnfairLock<Int32?>(initialState: nil)
    private let exited = DispatchSemaphore(value: 0)

    /// stderr goes to a file rather than a `Pipe`: the helper's libairptp
    /// callbacks log freely, and an undrained pipe buffer would deadlock the
    /// subprocess mid-test. A file also survives to be quoted in a failure
    /// message.
    /// `watchdogSecs` is nil by default (AUDIOUT_PTP_WATCHDOG_SECS unset,
    /// so main.c's own default applies) - only PTPHelperLifecycleTests'
    /// watchdog tests need to turn the threshold down to test scale.
    /// A caller-supplied `standardError` replaces the log file, and `log` is
    /// then empty.
    init(
        binary: URL, idleSecs: Int, graceSecs: Int, watchdogSecs: Int? = nil,
        standardError: FileHandle? = nil
    ) throws {
        logURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ptp-helper-lifecycle-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)

        process.executableURL = binary
        // A wholesale environment, so AUDIOUT_PTP_MACH_SERVICE is
        // definitively unset (the "no launchd, no check-in" path) whatever the
        // test runner inherited.
        var environment = [
            "AUDIOUT_PTP_PORTS": "\(ptpLifecycleEventPort),\(ptpLifecycleGeneralPort)",
            "AUDIOUT_PTP_SHM_NAME": ptpLifecycleShmName,
            "AUDIOUT_PTP_IDLE_SECS": "\(idleSecs)",
            "AUDIOUT_PTP_IDLE_GRACE_SECS": "\(graceSecs)",
            // The suite gate already proved the ports are free, so don't burn
            // the shipping 10 s budget before reporting a surprise.
            "AUDIOUT_PTP_BIND_RETRY_SECS": "2",
        ]
        if let watchdogSecs {
            environment["AUDIOUT_PTP_WATCHDOG_SECS"] = "\(watchdogSecs)"
        }
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = try standardError ?? FileHandle(forWritingTo: logURL)
        let status = status, exited = exited
        process.terminationHandler = { p in
            status.withLock { $0 = p.terminationStatus }
            exited.signal()
        }

        try process.run()
    }

    var log: String { (try? String(contentsOf: logURL, encoding: .utf8)) ?? "<no helper log>" }

    /// Waits up to `timeout` for the subprocess to exit on its own. Returns
    /// its status, or `nil` if it was still running when the timeout expired —
    /// "did not exit" is a distinct failure from "exited non-zero".
    func waitForExit(timeout: TimeInterval) -> Int32? {
        waitForTermination(timeout: timeout)
        return status.withLock { $0 }
    }

    /// Every wait here has a ceiling: SIGTERM, then SIGKILL, then give up and
    /// record it, so a helper whose exit never reports fails one test instead
    /// of hanging the run.
    func cleanUp() {
        if status.withLock({ $0 }) == nil {
            process.terminate()
            waitForTermination(timeout: 10)
        }
        if status.withLock({ $0 }) == nil {
            kill(process.processIdentifier, SIGKILL)
            waitForTermination(timeout: 10)
            if status.withLock({ $0 }) == nil {
                Issue.record("ptp-helper pid \(process.processIdentifier) never reported its exit after SIGTERM and SIGKILL:\n\(log)")
            }
        }
        try? FileManager.default.removeItem(at: logURL)
    }

    private func waitForTermination(timeout: TimeInterval) {
        guard status.withLock({ $0 }) == nil else { return }
        _ = exited.wait(timeout: .now() + timeout) // real-time-ok: hang ceiling on a separate process's exit
    }
}
