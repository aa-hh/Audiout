// AirPlayEngine — the neutral Swift API over the vendored, license-labeled C
// AirPlay 2 sender cluster (CAirPlayEngine). T-API-1.
//
// The session API described in build-notes §6 and seam-map §2/§8. Design goals:
//   - One owned engine thread + libevent base (seam-map §8, risk R-B). Every C
//     entry point is marshaled onto it via EngineThread.run/enqueue.
//   - The C async-completion dispatcher (shims/outputs.c) is bridged to
//     async/await via CompletionRegistry (keyed by callback_id).
//   - Discovery is app-owned (Q5): the app feeds resolved DeviceDescriptors;
//     the engine drives the vendored sender's own discovery callback.
//   - NativeBackend (T-BACKEND-1) implements the app's OutputBackend protocol on
//     top — addOutput/removeOutput/setVolume/write/stop are the primitives it
//     needs.
//
// SPEC.md §4: no OwnTone naming appears in any public symbol here.

import Foundation
import CAirPlayEngine
import os

/// The engine's configuration, applied to the vendored `conffile` shim before
/// `airplay_init` runs. Strings are retained by the engine for its lifetime
/// (the C side does NOT copy them — build-notes §6 item 3).
public struct EngineConfig: Sendable {
    /// Client name advertised to receivers (`library.name`).
    public var clientName: String
    /// The RTSP `User-Agent` string.
    public var userAgent: String
    /// PTP/timing bind address, or nil to bind to any interface.
    public var bindAddress: String?
    /// Whether to advertise/accept IPv6 (needed for link-local PTP peers).
    public var enableIPv6: Bool
    /// Timing service UDP port (0 = ephemeral).
    public var timingPort: Int
    /// Control service UDP port (0 = ephemeral).
    public var controlPort: Int
    /// The sender-side start buffer in milliseconds — OwnTone's
    /// `general.start_buffer_ms`, served to the vendored sender via the
    /// `outputs_buffer_duration_ms_get()` shim. The sender schedules every
    /// captured sample to play `startBufferMs − 250 ms` after its `pts`
    /// (`airplay.c` `master_session_make`/`timestamp_set`: the receiver is told,
    /// via sync packets, to hold exactly that much audio before playout; the
    /// remaining 250 ms is `AIRPLAY_AUDIO_LATENCY_MS`, the receiver-side minimum
    /// advertised as `latencyMin` in SETUP). This is the DOMINANT deterministic
    /// term of click-to-sound latency AND the receiver's entire jitter/multi-room
    /// buffer — lower it for snappier response, raise it for resilience on lossy
    /// networks. Clamped by the shim to 300...5000 ms (values ≤ 250 would make
    /// the vendored sender reject every session). Applied at `start()`, before
    /// `airplay_init`; changing it later has no effect on live sessions.
    /// Default matches OwnTone's 2250 ms. See docs/latency-analysis.md.
    public var startBufferMs: Int

    /// Mirrors the vendored sender's `AIRPLAY_AUDIO_LATENCY_MS`
    /// (`sender/airplay.c:94`, applied at `airplay.c:1229` as
    /// `output_buffer_samples = (buffer_duration_ms − AIRPLAY_AUDIO_LATENCY_MS) *
    /// sample_rate / 1000`) — the fixed receiver-side minimum latency baked into
    /// every AirPlay 2 session. Not configurable from the Swift side; kept here
    /// as a named constant so `presentationDelayMs` below isn't a bare `250`
    /// duplicated from the C source (T-ENGINE-DELAY, R4).
    public static let airplayAudioLatencyMs = 250

    /// The effective presentation delay — how long after a sample's `pts` it
    /// actually plays out — derived from `startBufferMs` the SAME way the
    /// vendored sender derives `output_buffer_samples` (`airplay.c:1229`):
    /// `startBufferMs − airplayAudioLatencyMs`. A future local-output sink
    /// should read this (or ``AirPlayEngine/currentPresentationDelayMs()`` for
    /// the live, possibly-adjusted value) rather than hardcoding its own copy
    /// of the 250 ms constant.
    public var presentationDelayMs: Int {
        startBufferMs - EngineConfig.airplayAudioLatencyMs
    }

    /// A per-install stable value that seeds the device id / PTP clock-id hash
    /// (`libhash`), so two installs on one LAN with the same `clientName`
    /// advertise distinct ids (first-light backlog #5.1). Callers should pass
    /// something stable across launches but unique per install — e.g. a
    /// persisted random token or the host UUID (`IOPlatformUUID` /
    /// `gethostuuid`) — NOT a value that changes every run, or the AirPlay
    /// device id / PTP clock id will churn on every launch. Defaults to a
    /// fresh random seed generated once per `EngineConfig` value, so simply
    /// not overriding it still avoids collisions between installs as long as
    /// callers don't re-construct the config with a fresh default each launch.
    public var installSeed: UInt64

    public init(
        clientName: String = "AirPlayEngine",
        userAgent: String = "AirPlay/980.71.1",
        bindAddress: String? = nil,
        enableIPv6: Bool = true,
        timingPort: Int = 0,
        controlPort: Int = 0,
        startBufferMs: Int = 2250,
        installSeed: UInt64 = SystemRandomNumberGenerator.freshInstallSeed()
    ) {
        self.clientName = clientName
        self.userAgent = userAgent
        self.bindAddress = bindAddress
        self.enableIPv6 = enableIPv6
        self.timingPort = timingPort
        self.controlPort = controlPort
        self.startBufferMs = startBufferMs
        self.installSeed = installSeed
    }
}

extension SystemRandomNumberGenerator {
    /// Generates a random 64-bit seed for ``EngineConfig/installSeed``. Not
    /// itself persisted — callers that want stability across relaunches
    /// (the common case) should persist a per-install token themselves (e.g.
    /// in `UserDefaults` or Keychain) and pass it in explicitly; this default
    /// only guarantees two *concurrently constructed* engines won't collide.
    public static func freshInstallSeed() -> UInt64 {
        var rng = SystemRandomNumberGenerator()
        return rng.next()
    }
}

/// What ``AirPlayEngine/addOutput(_:streamId:)`` actually did. An already-live
/// device takes a SILENT idempotent no-op — without this result it is
/// indistinguishable from a real bind (architecture review, defect B).
///
/// A caller that needs the device on a specific stream must check this:
/// `.alreadyBound(streamId:)` with a stream other than the one requested means
/// the C session did NOT move, and PCM written to the requested stream will never
/// reach this device. ``AirPlayEngine/rebindOutput(_:toStreamId:)`` is the fix.
public enum OutputBindResult: Sendable, Equatable {
    /// `device_start` was issued; the device is bound to the requested stream.
    case bound
    /// The device already had a live session, so `device_start` was NOT re-issued
    /// and the binding did not move. The payload is the stream the live session is
    /// actually on — equal to the requested one for an honest re-add (a converge
    /// re-adding an unchanged device), DIFFERENT when the caller's assumption is
    /// wrong.
    case alreadyBound(streamId: UInt32)
}

/// The Swift-facing AirPlay 2 audio sender engine.
///
/// Lifecycle: `init(config:)` -> `start()` (creates the engine thread, wires the
/// dispatcher, runs `airplay_init`) -> feed discovery + drive sessions -> `stop()`.
///
/// Concurrency: this is an `actor` so its Swift-visible state (config strings,
/// known outputs) is serialized; all *C* work is additionally marshaled onto the
/// single engine thread (R-B) by `EngineThread`.
public actor AirPlayEngine {

    // MARK: Stored state

    private let config: EngineConfig
    // C2: the engine thread is (re)created per `start()` — a single Thread can't
    // be restarted — and held in a nonisolated, swappable slot the hot `write`
    // path can read without an actor hop. `nil` before the first start / after
    // stop.
    private nonisolated let engineThreadHolder = EngineThreadHolder()
    private nonisolated let completions = CompletionRegistry()
    private let stateHub = StateStreamHub()
    private let remoteHub = RemoteEventHub()

    private var started = false
    // C2: set BEFORE the first suspension point in `start()`, so two concurrent
    // `start()` calls can't both pass `guard !started` and each spin up a thread
    // (the second `Thread.start()` would abort). Cleared when start finishes or
    // fails.
    private var starting = false

    // B5.1: OutputIDs with an op (addOutput/removeOutput/setVolume) currently
    // in flight, plus the FIFO of tasks waiting to run the next op on that id.
    // A second op on an id awaits the first — belt-and-suspenders with
    // NativeBackend's per-output volume serialization AND the C dispatcher's
    // "one pending callback per device" contract: two overlapping ops on one
    // device would otherwise clobber each other's completion waiter (a permanent
    // hang + a false timeout on the other). Coexists with (never deadlocks) the
    // app-layer guard: every op resolves within the bounded op timeout, so a
    // waiter can block at most that long behind an in-flight op on the same id.
    private var opsInFlight: Set<OutputID> = []
    /// Outputs the host asked to stop and has not asked to start since. A
    /// listing that arrives for one of these never restarts it.
    private var hostStopped: Set<OutputID> = []
    private var opWaiters: [OutputID: [CheckedContinuation<Void, Never>]] = [:]
    // Test-only nonisolated copy of `opWaiters[id]?.count`, so a `SuiteWait.until`
    // condition can see an op parked at the gate without awaiting the actor.
    // `acquireOp`/`releaseOp` keep it current.
    private nonisolated let opWaiterCounts = OSAllocatedUnfairLock<[OutputID: Int]>(initialState: [:])
    // A nonisolated mirror of `started` the hot write path can read without an
    // actor hop. Kept in lock-step with `started`.
    private nonisolated let startedFlag = AtomicBool(false)
    // A nonisolated mirror of `headlessMode` (T2). `write`/`write(streamId:)`
    // are `nonisolated` so they cannot read the actor-isolated `issueOverride`/
    // `headlessMode` directly (the pattern `applyVolumeOnDevice`/`liveDeviceState`
    // use, since those ARE actor-isolated methods) — this atomic is the same
    // cross-isolation trick as `startedFlag`, letting the hot write path decide
    // "run inline" vs "hand off to the engine thread" without an actor hop.
    // Kept in lock-step with `headlessMode`.
    private nonisolated let headlessFlag = AtomicBool(false)

    // Retained C strings handed to conffile (not copied by the C side).
    private var clientNameC: UnsafeMutablePointer<CChar>?
    private var userAgentC: UnsafeMutablePointer<CChar>?
    private var bindAddressC: UnsafeMutablePointer<CChar>?

    /// Outputs the app has added, by id. The vendored registry owns the actual
    /// `output_device`; we keep just the id and last-known state.
    ///
    /// KEPT IN SYNC WITH OUT-OF-BAND TRANSITIONS (first-light hardening #5 fix):
    /// `startOp` completions are not the only writer. A private subscriber
    /// (`stateReconcileTask`) drains this engine's OWN `makeStateStream()` and
    /// folds every reported transition — INCLUDING the out-of-band ones that
    /// arrive after an op's completion resolved (e.g. a receiver dropping RTSP
    /// flips `.connected -> .failed`) — back into this map. Without that, the
    /// idempotency guard in `addOutput`/`removeOutput` would trust a stale
    /// `.connected`/`.stopped` and silently no-op a recovery that must actually
    /// re-issue `device_start`.
    private var knownOutputs: [OutputID: OutputState] = [:]

    /// Drains this engine's own device-state stream to keep `knownOutputs`
    /// reconciled with out-of-band transitions (see `knownOutputs`). Started by
    /// `start()`/`enterHeadlessTestMode`, cancelled by `stop()`.
    private var stateReconcileTask: Task<Void, Never>?

    // Write-cadence deficit/overrun tracker (T-ENG-CADENCE-1, first-light
    // backlog #4). Lives off the actor so the hot `write(pcm:pts:)` path (which
    // is `nonisolated` on purpose, see below) can update it without an actor
    // hop. Diagnostic only — never consulted to gate/throttle a write.
    private nonisolated let cadence = WriteCadenceTracker()

    // Env-gated (AIRPLAY_DEBUG_LATENCY=1) pts-freshness probe for the latency
    // budget (docs/latency-analysis.md). Same off-actor placement and
    // diagnostic-only contract as `cadence`; a disabled probe costs one Bool
    // check per write.
    private nonisolated let latencyProbe: WriteLatencyProbe

    // Write-path backpressure guard (memory-leak audit 2026-07-23): bounds the
    // *un-drained* audio queued per stream on the engine thread, dropping further
    // writes past the cap so a wedged engine thread can't let producers grow
    // libevent's pending list without bound. Off-actor (nonisolated) for the same
    // reason as `cadence`: the hot `write(streams:pts:)` path is `nonisolated` and
    // must not hop the actor executor per frame, so it reads this via the guard's
    // own NSLock, never through actor isolation. Internal (not private) so
    // `@testable` unit tests can drive/inspect it directly. Reset by
    // `start()`/`stop()` so a session that ended with a wedged (never-draining)
    // thread doesn't leave a stuck backlog that would trip the cap on the next
    // start — the reservations of writes whose bodies were dropped on teardown
    // are cleared with it. Unlike `cadence`, this DOES gate the write (drops), but
    // only ever refuses a NEW write; it never blocks the producer.
    nonisolated let writeBacklog = WriteBacklogGuard(capSeconds: AirPlayEngine.maxInFlightAudioSeconds)

    // Always-on (T-ENG-SCHED-1, docs/plans/PLAN-AUDIO-THREAD-SCHEDULING.md
    // task T1) diagnostic scheduling probe discriminating H1 (send-thread
    // starvation) / H2 (capture-side underrun) / H3 (in-cycle stalls) — see
    // `WriteSchedulingProbe`. Same off-actor placement as `cadence`/
    // `latencyProbe`; unlike `latencyProbe` it has no env gate (plan Q5a:
    // "probe always-on, rate-limited").
    private nonisolated let schedulingProbe = WriteSchedulingProbe()

    private nonisolated let levels = StreamLevelTracker()

    // Test seam (headless verification). When set, `issueOverride` replaces the
    // backend device_* call in startOp: it still arms the REAL C dispatcher
    // waiter (outputs_callback_add + CompletionRegistry) and returns N, but does
    // NOT touch hardware. The test then fires a synthetic outputs_cb +
    // outputs_cb_deferred_run to resume the waiter through the genuine
    // completion path (build-notes §6: exercise the dispatcher's synthetic-
    // completion path with no real event loop/hardware). See
    // Tests/.../AirPlayEngineAPITests.swift.
    private var issueOverride: ((UnsafeMutablePointer<output_device>, Int32) -> Int32)?

    // Per-op completion timeout handed to CompletionRegistry.arm. An armed op
    // whose deferred completion never arrives within this window is resolved by
    // THROWING `.opTimedOut` (see CompletionRegistry.defaultOpTimeout) instead of
    // leaking its continuation forever (toggle-spam session 2026-07-17). Injectable
    // so headless tests can drive the timeout path fast; production uses the
    // default.
    private var opTimeout: TimeInterval = CompletionRegistry.defaultOpTimeout

    // True between `enterHeadlessTestMode()` and a subsequent `stop()`. Lets
    // `stop()` run its dispatcher/completion teardown INLINE (no engine thread,
    // which headless mode never starts) so a teardown-with-op-in-flight test can
    // assert the in-flight continuation is resumed (cancelled) — the same
    // cancellation `uninstall()` performs in production.
    private var headlessMode = false

    /// Whether a PTP clock is available to this session, per the last
    /// `start()`'s `ptpd_find_or_bind()` result (T4, T-HELPER-DESIGN-1): `true`
    /// if a shared `airptpd` was found (or, under `AUDIOUT_PTP_INPROC_BIND`,
    /// this process bound 319/320 itself), `false` if neither happened — the
    /// shipped find-only default when no root helper is installed yet. This is
    /// NON-FATAL by design (mirrors OwnTone: `airplay_init`'s own `ptpd_init`
    /// still runs and falls back to NTP), so `start()` does not throw on
    /// `false` — but a receiver that requires PTP (Sonos et al, SPEC.md §8 0b)
    /// will fail to stream, and the app should surface that degradation rather
    /// than silently proceeding as if the clock were healthy. Defaults to
    /// `true` (optimistic/unknown) before the first real `start()` — headless
    /// tests never call `ptpd_find_or_bind()` at all, so this stays at its
    /// default for them, matching pre-T4 behavior exactly.
    public private(set) var ptpClockAvailable = true

    private let ptpLog = Logger(subsystem: "com.airplayengine", category: "ptp-clock")

    // MARK: Init

    /// Where the vendored sender's own log lines (RTSP failures, dropped
    /// packets, receiver teardowns — everything `DPRINTF` emits at or below
    /// `AIRPLAYENGINE_LOG_LEVEL`) are appended, rotating to `<path>.1` at
    /// `capBytes`. `nil` writes no file. Process-wide, not per engine: the C
    /// shim has one sink. The package has no notion of where an app keeps its
    /// logs, so the host calls this once at launch with its own directory;
    /// tests and `engine-probe` never call it and write nothing.
    /// `AIRPLAYENGINE_LOG_FILE`, when set, still wins (dev tooling).
    public nonisolated static func setLogFile(path: String?, capBytes: Int = 5 * 1024 * 1024) {
        engine_logger_set_file(path, capBytes)
    }

    public init(config: EngineConfig = EngineConfig()) {
        self.config = config
        self.latencyProbe = WriteLatencyProbe(startBufferMs: config.startBufferMs)
        self.currentStartBufferMs = config.startBufferMs
        // The engine thread is created lazily in start() (C2), not here.
    }

    /// The start buffer currently in force (config value until
    /// ``setStartBufferMs(_:)`` changes it). `applyConfigOnEngineThread` reads
    /// this — not `config.startBufferMs` — so a pre-`start()` set isn't
    /// clobbered when `start()` applies the config.
    private var currentStartBufferMs: Int

    /// Change the sender-side start buffer (ms). Takes effect for the NEXT
    /// stream session: the vendored `master_session_make` reads the value when
    /// a session is created and caches the derived sample count, so live
    /// sessions keep their old buffer until torn down and re-established —
    /// that re-establish dance is `NativeBackend.applyStartBuffer`'s job, not
    /// this method's. The shim clamps to its own 300...5000 range. Also updates
    /// the latency probe so its logged "sender lead" tracks the new value.
    public func setStartBufferMs(_ ms: Int) async {
        currentStartBufferMs = ms
        latencyProbe.updateStartBufferMs(ms)
        // Not started yet (or headless): applyConfigOnEngineThread / the inline
        // test path will serve the stored value at start(); nothing to do now.
        guard started || issueOverride != nil else { return }
        let apply: () -> Void = { outputs_set_buffer_duration_ms(UInt64(max(0, ms))) }
        if issueOverride != nil { apply() }
        else if let t = engineThreadHolder.current { try? await t.run(apply) }
    }

    /// The presentation delay actually in force right now —
    /// ``currentStartBufferMs`` (which tracks ``setStartBufferMs(_:)``, not
    /// just the original `config`) minus the vendored sender's fixed
    /// `AIRPLAY_AUDIO_LATENCY_MS` (``EngineConfig/airplayAudioLatencyMs``).
    /// This is the SAME value the vendored sender uses to schedule playout
    /// (`airplay.c:1229`) — a future consumer (e.g. a synced local-output
    /// sink) should read it here rather than duplicating the formula against
    /// a stale `config.startBufferMs` snapshot.
    public func currentPresentationDelayMs() -> Int {
        currentStartBufferMs - EngineConfig.airplayAudioLatencyMs
    }

    // MARK: Backward-compatible scaffold probe (kept so T-BUILD-1 tests pass)

    /// Link-verification probe retained from the T-BUILD-1 scaffold: calls one
    /// vendored/shimmed C entry point through the module map. Returns the default
    /// start-buffer duration (2250 ms). Kept so `AirPlayEngineScaffoldTests`
    /// stays green after T-API-1.
    public static var scaffoldBufferDurationMs: UInt64 {
        return outputs_buffer_duration_ms_get()
    }

    /// Retained scaffold status string (kept so `AirPlayEngineScaffoldTests`
    /// stays green).
    public static let scaffoldStatus =
        "T-API-1: Swift session API over CAirPlayEngine (build + headless tests; live session is a separate gated step)"

    // MARK: - Lifecycle

    /// Start the engine: create the engine thread + base, set `evbase_player`,
    /// wire the dispatcher + completion hook, apply config, then run
    /// `airplay_init` (via `output_airplay.init`). Idempotent-safe: throws if
    /// already started or if the thread/base can't be created.
    ///
    /// LIVE-SESSION NOTE: `airplay_init` starts the timing/control UDP services
    /// and `ptpd_init`. Against real hardware this is where PTP 319/320 binding
    /// happens — the gated step. In headless tests this is not called (tests use
    /// the test hook), so no sockets are opened.
    public func start() async throws {
        // C2: refuse a re-entrant/concurrent start BEFORE any suspension point.
        // Two concurrent start()s both passing `guard !started` would each call
        // Thread.start() — the second aborts the process.
        guard !started, !starting else { return }
        starting = true
        defer { starting = false }

        // C2: a fresh EngineThread per start — a single OS Thread can't be
        // restarted (Thread.start() on an already-started thread aborts). The
        // previous thread (if any) was torn down and released in stop().
        let engineThread = EngineThread()
        guard engineThread.start(), let base = engineThread.base else {
            throw AirPlayEngineError.engineThreadFailed
        }
        engineThreadHolder.set(engineThread)

        // Everything below touches the C cluster -> must run on the engine thread.
        // The tuple's second element carries ptpd_find_or_bind()'s result out to
        // the actor (T4): `ptpClockAvailable` is set from it once we're back off
        // the engine thread, below. Early-failure paths (before the PTP step
        // even runs) report `false` — moot either way, since `initResult != 0`
        // throws and start() never reaches "started".
        let (initResult, ptpAvailable): (Int32, Bool) = try await engineThread.run { [self] in
            // 0. App-side crypto init (libgcrypt + libsodium). pair_ap only
            //    CHECKS initialization (is_initialized, pair.c); without this
            //    every pair_setup_new() fails — gated first-light 2026-07-16.
            if engine_crypto_init() != 0 {
                return (-102, false) // crypto init failed
            }

            // 0b. Mask SIGPIPE process-wide (first-light backlog #2) before any
            //     socket is opened, mirroring OwnTone's main() (main.c:718-732).
            //     Without this, a peer closing its end of an RTSP/data socket
            //     mid-write can kill the process with an unhandled signal.
            engine_mask_sigpipe()

            // 0c. Route libevent's own diagnostics into the engine logger
            //     (first-light hardening #5) before the base does any work, so
            //     an event-base/evrtsp failure is visible in Console/stderr
            //     under L_EVENT instead of libevent's default bare-stderr writer.
            engine_logger_wire_libevent()

            // 1. Set evbase_player BEFORE airplay_init (seam-map §8).
            evbase_player = base

            // 2. Wire the deferred dispatcher event to the base, and install the
            //    completion hook that resumes our async waiters.
            if outputs_dispatcher_init() != 0 {
                return (-100, false) // dispatcher wiring failed
            }
            completions.install()
            stateHub.install() // device-state stream hook (T-ENG-STATESTREAM-1)
            // Remote-control hook (speaker-input task): MUST install before
            // airplay_init below spawns the "airplay events" thread that fires it.
            remoteHub.install()

            // 3. Apply config via conffile setters (strings NOT copied — retained
            //    on `self` for the engine lifetime).
            applyConfigOnEngineThread()

            // 3b. Bind or attach the PTP daemon BEFORE airplay_init — the third
            //     app-side duty inherited from OwnTone's main() (after gcrypt
            //     init and libevent threading): ptpd_find_or_bind() is the ONLY
            //     privileged step (binds UDP 319/320, needs root), while
            //     airplay_init's ptpd_init() merely finds/starts an already-
            //     bound daemon and otherwise logs "PTP daemon unavailable" and
            //     falls back to NTP — which Sonos refuses (SPEC.md §8 0b).
            //     Non-fatal by design, mirroring OwnTone: NTP-only receivers
            //     still work unprivileged. Gated first-light 2026-07-16.
            //
            //     T4: CAPTURE the result instead of discarding it — 0 means a
            //     clock was found/bound (`ptpd_find_or_bind` shim contract,
            //     shims/ptpd.h), anything else (today only -1, T3's find-only
            //     default with no helper installed) means clock-unavailable.
            let ptpFound = (ptpd_find_or_bind() == 0)

            // 4. Start BOTH sender backends. output_airplay.init == airplay_init,
            //    output_raop.init == raop_init. Each calls mdns_browse for its own
            //    service type, so our shims capture airplay_device_cb AND
            //    raop_device_cb — feedDescriptor's .airplay/.raop branches then both
            //    reach a live backend. Omitting raop_init leaves
            //    airplayengine_raop_device_cb NULL, so every RAOP feed silently
            //    no-ops and addOutput fails `unknownOutput` (first-light 2026-07-19).
            //    The tuple's second element carries ptpd_find_or_bind()'s result
            //    (T4) out to the actor regardless of which init step returns.
            guard let airplayInitFn = output_airplay.`init` else { return (-101, ptpFound) }
            let airplayRc = airplayInitFn()
            if airplayRc != 0 { return (airplayRc, ptpFound) }
            guard let raopInitFn = output_raop.`init` else { return (-103, ptpFound) }
            return (raopInitFn(), ptpFound)
        }

        // T4: publish the clock-availability flag whether or not init itself
        // succeeded (a caller reading it right after a thrown start() still gets
        // an honest last-known value rather than a stale `true`). Log ONLY the
        // unavailable transition — the healthy path is silent, matching every
        // other non-fatal step in this method.
        ptpClockAvailable = ptpAvailable
        if !ptpAvailable {
            ptpLog.warning("PTP clock unavailable: no shared airptpd found (see AUDIOUT_PTP_INPROC_BIND for dev fallback); PTP-only receivers will fail to stream")
        }

        if initResult != 0 {
            // Roll back the thread; nothing is streaming yet.
            try? await engineThread.run { [self] in
                completions.uninstall()
                stateHub.uninstall()
                remoteHub.uninstall()
                outputs_dispatcher_deinit()
                outputs_registry_clear()
            }
            engineThread.stop()
            engineThreadHolder.set(nil)
            freeConfigStrings()
            throw initResult == -100 ? AirPlayEngineError.engineThreadFailed
                : AirPlayEngineError.initFailed
        }

        started = true
        startedFlag.store(true)
        // Fresh session: clear any backpressure backlog left by a prior run — in
        // particular one that ended with a WEDGED engine thread, whose un-drained
        // write bodies were dropped on teardown and so never released their
        // reservations. Without this a restart could inherit a tripped cap that
        // never self-heals (nothing left to drain those reservations).
        writeBacklog.reset()
        startStateReconcile()
    }

    /// Subscribe this engine to its OWN device-state stream and fold every
    /// reported transition back into `knownOutputs`, so the idempotency guards in
    /// `addOutput`/`removeOutput` never trust a value the stream is documented to
    /// make stale (first-light hardening #5 fix). Ordering is safe: for an armed
    /// op the completion resolves FIRST and then the stream yields the same
    /// transition (STATESTREAM contract), so `startOp`'s own `knownOutputs[id] =
    /// terminal` write and this reconcile converge on the same value; the case
    /// this exists for is the OUT-OF-BAND transition with no armed waiter.
    private func startStateReconcile() {
        guard stateReconcileTask == nil else { return }
        let stream = stateHub.makeStream()
        stateReconcileTask = Task { [weak self] in
            for await (id, state) in stream {
                await self?.reconcileKnownOutput(id: id, state: state)
            }
        }
    }

    /// Fold one reported transition into `knownOutputs`. Only tracks ids the
    /// engine already knows (registered via discovery) — an unknown id is a
    /// transition for a device this engine never added, and must not
    /// spuriously create a `knownOutputs` entry that would let `addOutput`
    /// bypass its `unknownOutput` guard.
    private func reconcileKnownOutput(id: OutputID, state: OutputState) {
        guard knownOutputs[id] != nil else { return }
        knownOutputs[id] = state
    }

    /// Stop the engine: tear down all sessions (`airplay_deinit`), unwire the
    /// dispatcher, break the loop, join the thread. Idempotent.
    public func stop() async {
        // Headless test mode never starts the engine thread, but it DOES install
        // the completion/state hooks and can have an op in flight (a waiter armed
        // in `CompletionRegistry`). Tear those down inline so `uninstall()` still
        // cancels the in-flight continuation — the leaked-continuation / hung-quit
        // path from the 2026-07-17 toggle-spam session is exactly this teardown.
        if headlessMode {
            headlessMode = false
            headlessFlag.store(false)
            issueOverride = nil
            startedFlag.store(false)
            writeBacklog.reset()
            stateReconcileTask?.cancel()
            stateReconcileTask = nil
            completions.uninstall()   // resumes (cancels) every in-flight op continuation
            stateHub.uninstall()
            remoteHub.uninstall()
            knownOutputs.removeAll()
            return
        }

        guard started else { return }
        started = false
        startedFlag.store(false)
        writeBacklog.reset()
        stateReconcileTask?.cancel()
        stateReconcileTask = nil

        let engineThread = engineThreadHolder.current
        if let engineThread {
            try? await engineThread.run { [self] in
                if let deinitFn = output_airplay.deinit {
                    deinitFn()
                }
                // Symmetric with raop_init() in start() (step 4).
                if let raopDeinitFn = output_raop.deinit {
                    raopDeinitFn()
                }
                // Symmetric with ptpd_find_or_bind() in start(). NULL-safe:
                // airptp_end() guards a never-bound handle.
                ptpd_deinit()
                completions.uninstall()
                stateHub.uninstall()
                // Safe here: deinitFn() above ran airplay_deinit, which joins the
                // "airplay events" thread, so no fire can race this teardown.
                remoteHub.uninstall()
                outputs_dispatcher_deinit()
                // C2: airplay_deinit frees the sessions but leaves device->session
                // dangling and never empties device_list — clear the registry so a
                // later start() doesn't inherit stale devices / leaked callback
                // slots. Runs on the engine thread AFTER deinit/uninstall, so the
                // (now teardown-safe) empty registry is what any leftover swept
                // startOp body sees.
                outputs_registry_clear()
                evbase_player = nil
            }
            engineThread.stop()
        }
        engineThreadHolder.set(nil)
        freeConfigStrings()
        knownOutputs.removeAll()
    }

    // MARK: - Config (engine thread)

    private func applyConfigOnEngineThread() {
        clientNameC = strdupC(config.clientName)
        userAgentC = strdupC(config.userAgent)
        bindAddressC = config.bindAddress.map { strdupC($0) }

        conffile_set_library_name(clientNameC)
        conffile_set_user_agent(userAgentC)
        conffile_set_bind_address(bindAddressC) // NULL = any
        conffile_set_ipv6(config.enableIPv6)
        conffile_set_ports(config.timingPort, config.controlPort)
        // Sender-side start buffer (scheduling lead + receiver jitter buffer).
        // Must land before airplay_init: master_session_make caches the derived
        // output_buffer_samples per master session. The shim clamps to 300...5000.
        // `currentStartBufferMs`, not `config.startBufferMs`: a caller may have
        // set a new value before start() (setStartBufferMs).
        outputs_set_buffer_duration_ms(UInt64(max(0, currentStartBufferMs)))
        // Derive libhash from client name + per-install seed (device id / PTP
        // clock-id seed) so two installs advertising the same clientName on
        // one LAN don't collide (first-light backlog #5.1).
        conffile_set_libhash(Self.hashClientName(config.clientName, seed: config.installSeed))
    }

    private func freeConfigStrings() {
        [clientNameC, userAgentC, bindAddressC].forEach { if let p = $0 { free(p) } }
        clientNameC = nil; userAgentC = nil; bindAddressC = nil
    }

    /// A stable 64-bit hash of the client name mixed with a per-install seed
    /// (FNV-1a over `"<seed-hex>:<clientName>"`), used as `libhash`. Two
    /// installs with the same `clientName` but different `seed` produce
    /// different (non-zero) hashes, avoiding the device-id/PTP-clock-id
    /// collision the fixed-FNV-of-name-only scheme had (first-light backlog
    /// #5.1).
    static func hashClientName(_ s: String, seed: UInt64) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in String(seed, radix: 16).utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        hash ^= UInt64(UInt8(ascii: ":"))
        hash = hash &* 0x100000001b3
        for byte in s.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        // Keep it non-zero (the C side asserts a non-zero seed).
        return hash == 0 ? 0x1 : hash
    }

    /// The `DACP-ID` this engine advertises to receivers on its RTSP requests
    /// (`airplay.c` sets `DACP-ID: <libhash>`). A receiver that wants to control
    /// the sender — e.g. report that the user changed the volume ON THE SPEAKER —
    /// browses mDNS for `iTunes_Ctrl_<DACP-ID>` and calls that DACP server. The
    /// app must advertise a `_dacp._tcp` service under exactly this id for those
    /// calls to land, so this exposes the same `libhash` the engine derives from
    /// the client name + install seed. Nonisolated: reads only the immutable
    /// `config`, and the value is a pure function of it.
    public nonisolated var dacpID: UInt64 {
        Self.hashClientName(config.clientName, seed: config.installSeed)
    }

    // MARK: - Discovery IN (app-owned NWBrowser -> engine)

    /// Feed a resolved receiver descriptor into the engine. This drives the
    /// vendored sender's own discovery callback (seam-map §4), which parses the
    /// TXT `deviceid`/`features`, applies the AP2 gate + reconnect heuristic, and
    /// registers the device. Call again with the same descriptor to update it.
    /// A listing that the registry held for a speaker playing over AirPlay 1
    /// restarts that speaker on AirPlay 2.
    ///
    /// Returns the ``OutputID`` the device was registered under. Throws
    /// `invalidDescriptor` if the descriptor lacks a valid `deviceid`.
    @discardableResult
    public func updateDiscovery(_ descriptor: DeviceDescriptor) async throws -> OutputID {
        try requireStarted()
        guard let id = descriptor.parsedID else { throw AirPlayEngineError.invalidDescriptor }

        if let t = engineThreadHolder.current {
            try await t.run { [self] in feedDescriptor(descriptor, appearing: true) }
        }
        if knownOutputs[id] == nil { knownOutputs[id] = .stopped }
        await restartOnHeldUpgrade(id)
        return id
    }

    /// Signal that a previously-discovered device has disappeared (the app's
    /// NWBrowser lost it). Matches on the descriptor's `name` (seam-map §4).
    public func removeDiscovery(_ descriptor: DeviceDescriptor) async {
        guard started else { return }
        if let t = engineThreadHolder.current {
            try? await t.run { [self] in feedDescriptor(descriptor, appearing: false) }
        }
        if let id = descriptor.parsedID { knownOutputs.removeValue(forKey: id) }
    }

    /// Build the C keyval + call the captured discovery callback. Engine thread.
    private func feedDescriptor(_ descriptor: DeviceDescriptor, appearing: Bool) {
        // Build the TXT keyval the sender's features_parse/device_id_colon_parse
        // read. Freed after the (synchronous) callback returns.
        guard let kv = keyval_alloc() else { return }
        defer { keyval_clear(kv); free(kv) }
        for (k, v) in descriptor.txtRecord {
            k.withCString { kc in v.withCString { vc in _ = keyval_add(kv, kc, vc) } }
        }

        let family: Int32 = descriptor.family == .ipv4 ? Int32(AF_INET) : Int32(AF_INET6)
        // port > 0 => appeared/updated; port < 0 => disappeared.
        let port: Int32 = appearing ? Int32(descriptor.port) : -1

        if appearing {
            // The key the vendored device callback passes to cfg_gettsec: RAOP
            // names are "<deviceid>@<name>" and raop.c keys on the part after '@'.
            let key: Substring
            if descriptor.kind == .raop, let at = descriptor.name.firstIndex(of: "@") {
                key = descriptor.name[descriptor.name.index(after: at)...]
            } else {
                key = Substring(descriptor.name)
            }
            String(key).withCString { k in
                if let pw = descriptor.password {
                    pw.withCString { conffile_set_device_password(k, $0) }
                } else {
                    conffile_set_device_password(k, nil)
                }
            }
        }

        // The sender never reaches the registry for an AirPlay 2 listing whose
        // entry is a playing AirPlay 1 device (airplay.c finds devices by type),
        // so a listing held for it is dropped here when it stops advertising.
        if !appearing, descriptor.kind == .airplay, let id = descriptor.parsedID {
            outputs_device_drop_held_upgrade(id.rawValue)
        }

        descriptor.name.withCString { name in
            descriptor.hostname.withCString { host in
                descriptor.address.withCString { addr in
                    switch descriptor.kind {
                    case .raop:
                        _ = airplayengine_feed_raop_device(name, host, family, addr, port, kv)
                    case .airplay:
                        _ = airplayengine_feed_device(name, host, family, addr, port, kv)
                    }
                }
            }
        }

        // The pairing key lives in the app's store; the device holds whatever the
        // latest feed carried (a value replaces, nil clears).
        if appearing, let id = descriptor.parsedID, let device = outputs_device_get(id.rawValue) {
            let held = device.pointee.auth_key.map { String(cString: $0) }
            if held != descriptor.authKey {
                free(device.pointee.auth_key)
                device.pointee.auth_key = descriptor.authKey.map { strdupC($0) }
            }
        }
    }

    // MARK: - Device-state stream (T-ENG-STATESTREAM-1)

    /// An async stream of device-state transitions, one element per state change
    /// the vendored sender reports for any registered output — INCLUDING the
    /// out-of-band transitions that arrive after an op's completion has already
    /// resolved (e.g. a receiver dropping its RTSP connection flips a `.connected`
    /// output to `.failed`; `addOutput` has long since returned, so the completion
    /// bridge can't see it). No polling: each transition is pushed the moment the
    /// dispatcher drains it on the engine thread.
    ///
    /// Each call returns an independent stream; finishing/cancelling one does not
    /// affect the others. This mirrors `OutputBackend.makeEventStream()` on the
    /// app side — a `NativeBackend` subscribes once and turns each
    /// `(OutputID, OutputState)` into a `deviceUpdated` event.
    ///
    /// Ordering vs. the completion bridge: for an armed op, the completion (which
    /// resolves `addOutput`/`setVolume`/`removeOutput`) fires FIRST, then this
    /// stream yields the same transition — so a subscriber that awaited
    /// `addOutput` and reads the stream sees a consistent picture.
    ///
    /// `nonisolated` so a subscriber can be wired without an actor hop; the hub is
    /// its own synchronized type.
    public nonisolated func makeStateStream() -> AsyncStream<(OutputID, OutputState)> {
        stateHub.makeStream()
    }

    // MARK: - Remote-control stream (speaker-input task)

    /// An async stream of things the user did ON A SPEAKER — its transport keys
    /// and its own volume — reported back over the AirPlay reverse event channel.
    /// Each call returns an independent stream (same contract as
    /// ``makeStateStream()``). No polling: each event is pushed the moment the
    /// vendored event channel decodes it.
    ///
    /// `NativeBackend` subscribes once and turns each ``RemoteEvent`` into an app
    /// action: a ``RemoteEvent/transport(_:)`` becomes a Mac media key, a
    /// ``RemoteEvent/volume(_:level:)`` moves that speaker's slider.
    ///
    /// THREADING: unlike ``makeStateStream()`` (engine thread), the underlying C
    /// hook fires on the vendored "airplay events" thread. The hub is
    /// `AsyncStream`-backed and thread-safe, so a subscriber need not care.
    public nonisolated func makeRemoteEventStream() -> AsyncStream<RemoteEvent> {
        remoteHub.makeStream()
    }

    // MARK: - Session lifecycle

    /// Begin streaming to the output with `id`: arm a completion waiter, call
    /// `output_airplay.device_start`, and await the deferred dispatcher
    /// completion (STREAMING / PASSWORD / FAILED). Maps a non-STREAMING terminal
    /// state to a thrown error.
    ///
    /// This is the primitive `NativeBackend.addOutput` builds on.
    ///
    /// Equivalent to `addOutput(id, streamId: 0)` — the legacy single-stream
    /// path, unchanged.
    public func addOutput(_ id: OutputID) async throws {
        try await addOutput(id, streamId: 0)
    }

    /// Begin streaming to `id`, bound to `streamId` (T2, per-app multi-stream
    /// routing). Same op as `addOutput(_:)`, but first writes `streamId` onto
    /// the C `output_device.stream_id` field the vendored `session_make` reads
    /// when it creates this device's session (`session->stream_id =
    /// device->stream_id`, T1) — which is what determines which independent
    /// master session (and therefore which content stream, via
    /// `master_session_make`'s `(stream_id, quality, use_ptp)` cache key) this
    /// device's RTP timeline joins. See `docs/VENDORED-DIFFS.md` Entry 2.
    ///
    /// The stream_id write happens BEFORE `device_start` is issued — it MUST
    /// land before `session_make` runs, same ordering constraint `setVolume`
    /// has for `device->volume`. The per-output gate is taken before the
    /// idempotency read and the `stream_id` write, so those are atomic with the
    /// `device_start` that follows. Devices already streaming/connected take the
    /// existing idempotency no-op path (below) and do NOT get re-bound to a
    /// new `streamId` — the session already exists. THAT NO-OP IS NOW VISIBLE:
    /// the return value is ``OutputBindResult/alreadyBound(streamId:)`` carrying
    /// the stream the live session is actually on, so a caller can tell "I bound
    /// it where I asked" from "the session never moved" instead of bookkeeping a
    /// bind that didn't happen (audio written to a stream the device never
    /// joined shows as routed and is inaudible). To actually MOVE a live device, use
    /// ``rebindOutput(_:toStreamId:)``.
    ///
    /// Deliberately still non-throwing on the already-bound path: existing
    /// callers (a `setOutputSet` converge that re-adds an unchanged device) must
    /// keep seeing success, so this is additive — the caller opts in to the new
    /// information by reading the result.
    @discardableResult
    public func addOutput(_ id: OutputID, streamId: UInt32) async throws -> OutputBindResult {
        hostStopped.remove(id)
        return try await bind(id, streamId: streamId, serialize: true)
    }

    /// Which stream `id`'s LIVE session is currently bound to, or `nil` if the
    /// device has no live session (nothing is bound, so `addOutput` would bind
    /// fresh). Reads the vendored C `device->stream_id` alongside `device->state`
    /// in one engine-thread hop — same authority the idempotency guards use, not
    /// the async-reconciled `knownOutputs` cache.
    ///
    /// This is the "which stream owns this device" query defect B says the engine
    /// lacked. Pair it with ``rebindOutput(_:toStreamId:)``:
    /// `if await engine.boundStreamId(for: id) != want { try await engine.rebindOutput(id, toStreamId: want) }`.
    public func boundStreamId(for id: OutputID) async -> UInt32? {
        guard knownOutputs[id] != nil, let live = await liveBinding(id) else { return nil }
        switch live.state {
        case .streaming, .connected: return live.streamId
        default: return nil
        }
    }

    /// Move `id`'s binding to `streamId`: stop the live session, then re-add it
    /// bound to the new stream. This is the primitive that makes a stream change
    /// on a LIVE device actually take effect — `addOutput` alone cannot, because
    /// `session_make` reads `device->stream_id` once, at session-creation time.
    ///
    /// SERIALIZATION: acquires the SAME per-`OutputID` `opsInFlight` gate every
    /// other output op uses, and holds it across BOTH halves — so no concurrent
    /// `addOutput`/`removeOutput` on this device can slip between the stop and the
    /// re-add and leave the device bound to a third stream (defect B's two racing
    /// locking disciplines). No second serialization mechanism is introduced: the
    /// inner stop/add run with `serialize: false` precisely because this call
    /// already owns the slot (`acquireOp` is not re-entrant).
    ///
    /// Throws exactly what `removeOutput`/`addOutput` throw. A device with no live
    /// session is not an error — the stop half no-ops and the add half binds fresh.
    public func rebindOutput(_ id: OutputID, toStreamId streamId: UInt32) async throws {
        try requireStarted()
        guard knownOutputs[id] != nil else { throw AirPlayEngineError.unknownOutput(id) }
        hostStopped.remove(id)

        await acquireOp(id)
        defer { releaseOp(id) }

        try await unbind(id, serialize: false)
        _ = try await bind(id, streamId: streamId, serialize: false)
    }

    private func bind(_ id: OutputID, streamId: UInt32, serialize: Bool) async throws -> OutputBindResult {
        try requireStarted()
        guard knownOutputs[id] != nil else { throw AirPlayEngineError.unknownOutput(id) }

        // The per-output gate is taken here, before the idempotency read and the
        // stream_id write below, so those are atomic with the device_start that
        // follows (startOp runs unserialized because this call owns the slot).
        if serialize { await acquireOp(id) }
        defer { if serialize { releaseOp(id) } }

        // An AirPlay 2 listing that arrived while this speaker played over
        // AirPlay 1 was held by the registry (shims/outputs.c); swap it in now,
        // before a fresh start, so the speaker moves to AirPlay 2.
        await applyHeldUpgrade(id: id)

        // Idempotency guard (first-light hardening #5): an output already in a
        // live session is a no-op success — don't re-issue device_start, which
        // would arm a second RTSP SETUP against a receiver that's already
        // streaming (the vendored airplay_device_start assumes a fresh device).
        // A caller that saw addOutput succeed and calls it again (e.g. a
        // setOutputSet converge that re-adds an unchanged device) just gets the
        // already-active result back.
        //
        // CRITICAL (hardening #5 fix): consult the LIVE C device state, not the
        // cached `knownOutputs` value. `knownOutputs` is reconciled from the
        // out-of-band state stream asynchronously, so it can still momentarily
        // read `.connected` after the receiver dropped RTSP and the C session
        // flipped to FAILED (`outputs_cb(-1,…)` updated `device->state`). Reading
        // the C device's own `state` on the engine thread closes that race: a
        // failed/stopped session correctly falls through and re-issues
        // device_start to re-establish the RTSP SETUP.
        let live = await liveBinding(id)
        let liveState = live?.state ?? knownOutputs[id] ?? .stopped
        switch liveState {
        case .streaming, .connected:
            // Keep the cache honest for callers that inspect it.
            knownOutputs[id] = liveState
            // If the C device itself has gone (live == nil, cache says live) we
            // cannot read its real binding; report the requested stream rather
            // than invent one — the caller's next `boundStreamId` read is
            // authoritative either way.
            return .alreadyBound(streamId: live?.streamId ?? streamId)
        default: break
        }

        // A start that timed out leaves its session attached and still
        // connecting on the stream it was started for. A start for that stream
        // waits for the session (`issueStart`). One for another stream cannot
        // move it, so it fails the way the first one did.
        if await hasSession(id), live?.streamId != streamId { throw AirPlayEngineError.opTimedOut }

        // T2: bind BEFORE issuing device_start (session_make reads
        // device->stream_id at session-creation time; see the doc comment above).
        await applyStreamIdOnDevice(id: id, streamId: streamId)

        let terminal = try await startOp(id: id, serialize: false, issue: Self.issueStart)

        knownOutputs[id] = terminal
        switch terminal {
        case .streaming, .connected: return .bound
        case .passwordRequired:      throw AirPlayEngineError.passwordRequired
        case .failed, .stopped:      throw AirPlayEngineError.sessionFailed
        case .startup:               throw AirPlayEngineError.sessionFailed
        }
    }

    /// Stop streaming to `id`: arm a waiter, call `output_airplay.device_stop`,
    /// await the completion. The device stays registered (re-addable) unless the
    /// dispatcher drops it. Primitive for `NativeBackend.removeOutput`.
    public func removeOutput(_ id: OutputID) async throws {
        // Set before waiting at the gate, so a restart already waiting there sees it.
        hostStopped.insert(id)
        try await unbind(id, serialize: true)
    }

    /// Run `pair-setup` with the code the receiver is showing. Returns the pairing
    /// key to store and feed back as `DeviceDescriptor.authKey`. Throws
    /// `.passwordRequired` when the receiver refuses the code (a back-off or
    /// max-tries answer reads the same, the vendored handler only logs them), and
    /// `.sessionFailed` when no key was earned.
    public func authorize(_ id: OutputID, pin: String) async throws -> String {
        try requireStarted()
        guard knownOutputs[id] != nil else { throw AirPlayEngineError.unknownOutput(id) }

        let terminal = try await startOp(id: id) { device, cbId in
            pin.withCString { outputs_device_authorize(device, $0, cbId) }
        }
        switch terminal {
        case .passwordRequired:
            throw AirPlayEngineError.passwordRequired
        case .stopped:
            let read: () -> String? = {
                guard let device = outputs_device_get(id.rawValue) else { return nil }
                return device.pointee.auth_key.map { String(cString: $0) }
            }
            let key: String?
            if issueOverride != nil { key = read() }
            else if let t = engineThreadHolder.current { key = (try? await t.run(read)) ?? nil }
            else { key = nil }
            guard let key else { throw AirPlayEngineError.sessionFailed }
            return key
        default:
            throw AirPlayEngineError.sessionFailed
        }
    }

    private func unbind(_ id: OutputID, serialize: Bool) async throws {
        try requireStarted()
        guard knownOutputs[id] != nil else { throw AirPlayEngineError.unknownOutput(id) }

        // Gate before the live-state read, same reasoning as `bind`.
        if serialize { await acquireOp(id) }
        defer { if serialize { releaseOp(id) } }

        // Idempotency guard (first-light hardening #5): stopping an output that
        // isn't in a session is a no-op success. device_stop on an already-idle
        // device would arm a completion the vendored teardown never fires (no
        // active RTSP session to TEARDOWN), so a naive re-stop could hang; skip
        // it and report the already-stopped state.
        //
        // Mirror addOutput: consult the LIVE C device state so a stale cached
        // `.connected` (out-of-band FAILED not yet reconciled) doesn't wrongly
        // drive a stop against an already-torn-down session, and a stale cached
        // `.stopped` doesn't skip a stop the live session still needs.
        let liveState = await liveDeviceState(id)
        if liveState == .stopped { knownOutputs[id] = .stopped; return }

        let terminal = try await startOp(id: id, serialize: false) { device, cbId in
            // TOCTOU guard: a receiver-side RTSP drop can free the session and
            // NULL device->session (shims/outputs.c outputs_device_session_remove)
            // between the liveState check above and this closure running on the
            // engine thread, while the device is still registered (FAILED, not
            // yet .stopped). The vendored airplay_device_stop dereferences
            // device->session unconditionally (`session->callback_id = ...` at
            // offset 8 of NULL) — mirror the null guard airplay_set_volume_one
            // already has in C (airplay.c:1879) here in the Swift host instead of
            // touching vendored C. N<=0 disarms cleanly (~:843-849) and resolves
            // .stopped.
            guard Self.stopSessionIsLive(device) else { return 0 }
            // CRASH GUARD (T5, EXC_BAD_ACCESS SIGSEGV at airplay.c:4271). The
            // idempotency check above reads device->state, but state and
            // device->session can disagree for a window: when a device
            // disappears mid-flight (e.g. a per-app route is torn down while
            // this removeOutput is in progress) session_cleanup zeroes
            // device->session while device->state may still read
            // STREAMING/CONNECTED. `airplay_device_stop` unconditionally does
            // `session = device->session; session->callback_id = …` — a NULL
            // session there dereferences offset 0x8 and crashes the engine
            // thread. A NULL session means there is nothing left to stop, so
            // short-circuit: returning <= 0 makes startOp resolve the op as
            // `.stopped` via its N<=0 contract (no completion promised), exactly
            // the terminal a completed stop would report. This guard runs on the
            // engine thread — the same thread session_cleanup runs on — so it is
            // atomic with respect to the teardown that nulls the session (a check
            // back in removeOutput, on the actor, could still race). This is
            // deliberately NOT applied to addOutput/device_start: `session_make`
            // CREATES the session, so device->session is legitimately NULL before
            // a start and guarding it there would break every connect.
            guard device.pointee.session != nil else { return 0 }
            return outputs_device_stop(device, cbId)
        }
        knownOutputs[id] = terminal
    }

    /// Test seam for the `removeOutput` TOCTOU guard: true iff the vendored C
    /// device still has a live session pointer. `startOp` swaps in
    /// `issueOverride` in headless test mode, so the guard above never runs
    /// under test unless it's extracted like this — exercise it directly
    /// against a registry device instead.
    static func stopSessionIsLive(_ device: UnsafeMutablePointer<output_device>) -> Bool {
        device.pointee.session != nil
    }

    /// Flush any buffered/in-flight audio for `id` and re-anchor the receiver's
    /// RTP position WITHOUT tearing down the RTSP session (AirPlay FLUSH). The
    /// owning sender's flush (`airplay_device_flush` or `raop_device_flush`) sends
    /// an RTSP FLUSH and — unlike `device_stop` —
    /// deliberately does NOT `session_cleanup`: the session stays STREAMING and
    /// the connection lives, only the playback timeline re-anchors.
    ///
    /// F-REANCHOR (2026-07-26): this is the lightweight recovery a whole-system
    /// tap rebuild wants. A rate-change tap rebuild leaves the process tap
    /// delivering again but the receiver pinned to a now-stale RTP timeline
    /// (silent forever — Apple Dev Forums 825780); today `NativeBackend` recovers
    /// with a full `removeOutput`→`addOutput` (a fresh RTSP/RTP session — audible
    /// drop). A FLUSH re-anchors in place, so the connection never drops — observed
    /// to cure the stall on the tested Sonos after a *capture* rebuild (not just the
    /// deliberate pause/seek FLUSH was designed for); whether it re-anchors on every
    /// receiver model is not yet proven, so `NativeBackend` uses it as the default
    /// whole-system rebuild recovery WITH `removeOutput`→`addOutput` as an automatic
    /// fallback (and the silence watchdog as a further backstop).
    ///
    /// ## Returns `true` only if a flush was actually ISSUED
    /// The vendored `airplay_device_flush` is a silent NO-OP (returns 0, arms no
    /// completion) unless `device->session->state == STREAMING` (airplay.c:4298) —
    /// and that inner session state is a DIFFERENT field from `device->state`
    /// (`liveDeviceState`), which only updates at sequence completion, so the two
    /// diverge during normal streaming and across a just-completed flush. Guarding
    /// on `device->state` here would therefore let a no-op masquerade as success.
    /// So this makes NO device-state pre-guard: it lets the vendored call decide,
    /// and returns whether it actually issued a flush (`n > 0`). A caller MUST treat
    /// `false` as "did not re-anchor" and fall back to a real teardown+re-add —
    /// otherwise a swept-in non-streaming device is left silent with no recovery
    /// (the exact regression an adversarial review caught). Throws `unknownOutput`
    /// if `id` isn't registered.
    @discardableResult
    public func flushOutput(_ id: OutputID) async throws -> Bool {
        try requireStarted()
        guard knownOutputs[id] != nil else { throw AirPlayEngineError.unknownOutput(id) }
        // No device->state pre-guard (see doc): it reads a field that diverges from
        // the session->state the vendored flush acts on. Let the engine-thread
        // closure decide and report back whether a flush was truly issued.
        final class IssuedBox: @unchecked Sendable { var value = false }
        let issued = IssuedBox()
        _ = try await startOp(id: id, serialize: true, onIssue: { issued.value = $0 > 0 }, issue: Self.issueFlush)
        return issued.value
    }

    /// The flush `flushOutput` issues on the engine thread, extracted so a test
    /// can call it: `startOp` swaps in `issueOverride` in headless test mode.
    ///
    /// Same TOCTOU/NULL-session guard removeOutput uses: a receiver-side RTSP
    /// drop can NULL device->session before this runs on the engine thread, and
    /// both senders' flush deref the session unconditionally, so a missing
    /// session is a clean no-op (0). A non-STREAMING session also returns 0.
    ///
    /// It goes through `outputs_device_flush`, which picks the sender that owns
    /// the device. Calling `output_airplay.device_flush` directly read an
    /// AirPlay 1 speaker's `raop_session` as an `airplay_session`: the two keep
    /// `state` at the same offset with the same STREAMING value, so the check
    /// passed, and `payload_make_flush` then took a clock reading for the
    /// master session's `rtp_session` pointer. That SIGSEGV is error-tracking
    /// issue 01a10669 (1.2.0 through 1.4.1).
    static func issueFlush(_ device: UnsafeMutablePointer<output_device>, _ cbId: Int32) -> Int32 {
        guard device.pointee.session != nil else { return 0 }
        return outputs_device_flush(device, cbId)
    }

    /// The start `bind` issues on the engine thread, extracted so a test can
    /// call it: `startOp` swaps in `issueOverride` in headless test mode.
    ///
    /// A start that timed out leaves its session attached and still connecting
    /// while the device reads stopped. Both senders' start make a new session
    /// without looking, and the old session's cleanup then detaches the new
    /// one. So a start that finds a session waits for that session's result.
    static func issueStart(_ device: UnsafeMutablePointer<output_device>, _ cbId: Int32) -> Int32 {
        guard device.pointee.session == nil else {
            outputs_device_cb_set(device, cbId)
            return 1
        }
        return outputs_device_start(device, cbId)
    }

    /// Set the volume on `id`. Maps onto AirPlay's volume model and calls
    /// `output_airplay.device_volume_set`. Awaits the completion.
    ///
    /// `volume` is 0.0...1.0, plus one sentinel: **exactly `-1.0`** means true
    /// mute and is passed through to `applyVolumeOnDevice` unchanged, so the C
    /// layer sees `device->volume = -1`. `raop_volume_from_pct` reads that as
    /// out of range and sends -144 dB — real silence on an AirPlay 1 receiver,
    /// where 0 would be -30 dB and still audible. Any other negative value
    /// clamps to 0, as does anything above 1.
    public func setVolume(_ id: OutputID, _ volume: Double) async throws {
        try requireStarted()
        guard knownOutputs[id] != nil else { throw AirPlayEngineError.unknownOutput(id) }

        let clamped = volume == -1.0 ? -1.0 : max(0.0, min(1.0, volume))
        // Set device->volume (a 0...100 PERCENT) BEFORE the op, on the engine
        // thread. The vendored airplay_set_volume_one reads it to build
        // SET_PARAMETER, and airplay_volume_from_pct() maps 0..100 -> -30..0 dB.
        // Kept out of the issue closure so it still runs in headless test mode
        // (where the issue closure is overridden).
        await applyVolumeOnDevice(id: id, normalized: clamped)

        let terminal = try await startOp(id: id) { device, cbId in
            return outputs_device_volume_set(device, cbId)
        }
        // Volume completions are non-fatal; record but don't throw on non-stream.
        _ = terminal
    }

    /// Set the C device's `volume` field from a normalized 0...1 value. Engine
    /// thread (or inline in headless mode).
    ///
    /// The vendored airplay.c volume model treats `device->volume` as a 0...100
    /// PERCENT (see the "Volume in [0 - 100]" contract on airplay_set_volume_one
    /// and airplay_volume_from_pct, which maps 0..100 -> -30..0 dB). Earlier this
    /// scaled by `device->max_volume`, but `struct output_device.max_volume` is a
    /// different quantity (a 0..11 ceiling) that this engine never initializes, so
    /// it was always 0 — pinning every request to volume=0 => -30 dB (the quietest
    /// non-muted level), which reads as "no/inaudible sound" on the receiver.
    /// Map the normalized value straight onto the 0..100 percent the C layer wants.
    /// Sentinel: a negative normalized value (used for AirPlay-1 true mute) is passed
    /// through as -1, which raop_volume_from_pct interprets as out-of-range and maps
    /// to -144 dB (true silence).
    private func applyVolumeOnDevice(id: OutputID, normalized: Double) async {
        let apply: () -> Void = {
            guard let device = outputs_device_get(id.rawValue) else { return }
            // For true mute on AirPlay-1, use sentinel value -1 to trigger -144 dB.
            // Otherwise, map normalized 0.0–1.0 to device volume 0–100.
            device.pointee.volume = Int32(normalized < 0 ? -1 : (normalized * 100.0).rounded())
        }
        if issueOverride != nil { apply() }
        else if let t = engineThreadHolder.current { try? await t.run(apply) }
    }

    /// Swap in a preferred-protocol listing the registry held while `id` was
    /// playing (shims/outputs.c `outputs_device_apply_held_upgrade`). No-op
    /// when nothing is held or a session is live.
    private func applyHeldUpgrade(id: OutputID) async {
        let apply: () -> Void = { _ = outputs_device_apply_held_upgrade(id.rawValue) }
        if issueOverride != nil { apply() }
        else if let t = engineThreadHolder.current { try? await t.run(apply) }
    }

    /// A speaker playing over AirPlay 1 whose AirPlay 2 listing has now
    /// arrived (held by shims/outputs.c) is stopped and started again on the
    /// same stream; the start swaps the listing in (`bind` runs
    /// `applyHeldUpgrade`). Without this it stays on AirPlay 1 until someone
    /// re-selects it, and a Sonos plays nothing over AirPlay 1. A speaker the
    /// host asked to stop is left alone.
    private func restartOnHeldUpgrade(_ id: OutputID) async {
        // Looked at first without the gate, so a feed for a speaker with
        // nothing held never waits behind an op in flight.
        guard await streamWithHeldUpgrade(id) != nil else { return }

        await acquireOp(id)
        defer { releaseOp(id) }

        // Decided under the gate: an op that ran while this waited (a stop,
        // another restart, a move to another stream) changes the answer. A
        // stop that timed out leaves the session live, so the host's request
        // is checked by itself.
        guard !hostStopped.contains(id), let streamId = await streamWithHeldUpgrade(id) else { return }
        do {
            try await unbind(id, serialize: false)
            // Leave it alone if the host asked for a stop while this one ran,
            // or if a session is still attached: a start that timed out leaves
            // one while the device reads stopped, and the stop above did nothing.
            guard !hostStopped.contains(id), !(await hasSession(id)) else { return }
            _ = try await bind(id, streamId: streamId, serialize: false)
        } catch {
            // A failed stop or start reaches the host on the state stream. One
            // that timed out does not, unless the sender's late result arrives.
        }
    }

    /// Whether the C device for `id` has a session attached.
    private func hasSession(_ id: OutputID) async -> Bool {
        let read: () -> Bool = { outputs_device_get(id.rawValue)?.pointee.session != nil }
        if issueOverride != nil { return read() }
        if let t = engineThreadHolder.current { return (try? await t.run(read)) ?? false }
        return false
    }

    /// The stream `id`'s live session is on while the registry holds a
    /// preferred listing for it; nil when nothing is held or no session is live.
    private func streamWithHeldUpgrade(_ id: OutputID) async -> UInt32? {
        let read: () -> UInt32? = {
            guard let device = outputs_device_get(id.rawValue),
                  device.pointee.held_upgrade != nil, device.pointee.session != nil else { return nil }
            return device.pointee.stream_id
        }
        if issueOverride != nil { return read() }
        if let t = engineThreadHolder.current { return (try? await t.run(read)) ?? nil }
        return nil
    }

    /// Set the C device's `stream_id` field (T2, per-app multi-stream routing).
    /// Mirrors `applyVolumeOnDevice`'s dispatch: engine thread in production,
    /// inline in headless test mode. MUST run before `device_start` is issued —
    /// see `addOutput(_:streamId:)`.
    private func applyStreamIdOnDevice(id: OutputID, streamId: UInt32) async {
        let apply: () -> Void = {
            guard let device = outputs_device_get(id.rawValue) else { return }
            device.pointee.stream_id = streamId
        }
        if issueOverride != nil { apply() }
        else if let t = engineThreadHolder.current { try? await t.run(apply) }
    }

    /// The LIVE `(state, stream_id)` pair for `id` — `nil` when the C device is gone.
    private func liveBinding(_ id: OutputID) async -> (state: OutputState, streamId: UInt32)? {
        let read: () -> (state: OutputState, streamId: UInt32)? = {
            guard let device = outputs_device_get(id.rawValue) else { return nil }
            return (OutputState(device.pointee.state), device.pointee.stream_id)
        }
        if issueOverride != nil { return read() }
        if let t = engineThreadHolder.current { return (try? await t.run(read)) ?? nil }
        return nil
    }

    /// The LIVE state of the vendored C `output_device` for `id` — read straight
    /// off `device->state`, which `outputs_cb` keeps current (including the
    /// out-of-band `outputs_cb(-1,…)` FAILED after a receiver drops RTSP). This is
    /// the authoritative source the idempotency guards consult, immune to the
    /// async reconcile lag on `knownOutputs`. Runs on the engine thread (or inline
    /// in headless test mode). Returns the last cached state if the C device has
    /// gone (e.g. deregistered), so a caller still gets a sensible value.
    private func liveDeviceState(_ id: OutputID) async -> OutputState {
        let read: () -> OutputState? = {
            guard let device = outputs_device_get(id.rawValue) else { return nil }
            return OutputState(device.pointee.state)
        }
        let live: OutputState?
        if issueOverride != nil { live = read() }
        else if let t = engineThreadHolder.current { live = (try? await t.run(read)) ?? nil }
        else { live = nil }
        return live ?? knownOutputs[id] ?? .stopped
    }

    /// Feed one buffer of interleaved S16LE PCM (44100/16/2) to all active
    /// sessions on the legacy single stream (`stream_id = 0`). Exactly
    /// `write(pcm: pcm, streamId: 0, pts: pts)` — kept as its own overload so
    /// every pre-T2 caller keeps compiling and behaving identically.
    ///
    /// `pts` is the presentation timestamp for the first sample; pass the
    /// capture clock's timestamp for A/V sync.
    ///
    /// `nonisolated` on purpose: the hot audio path must not hop the actor
    /// executor per frame. See `write(pcm:streamId:pts:)` for the full
    /// R-B/engine-thread contract.
    public nonisolated func write(pcm: Data, pts: timespec) {
        write(pcm: pcm, streamId: 0, pts: pts)
    }

    /// Feed one buffer of interleaved S16LE PCM (44100/16/2) tagged with
    /// `streamId` — the per-app multi-stream routing primitive (T2). Devices
    /// bound to the same `streamId` (`addOutput(_:streamId:)`) share the
    /// master session that carries this content; devices on a different
    /// `streamId` never see it — that guard is `airplay_write`'s
    /// `obuf->data[i].stream_id == ams->stream_id` check (T1,
    /// `docs/VENDORED-DIFFS.md` Entry 2). `streamId = 0` is the legacy single
    /// stream and is exactly what `write(pcm:pts:)` uses.
    ///
    /// Equivalent to `write(streams: [(pcm, streamId)], pts: pts)` — see that
    /// overload for the engine-thread/R-B contract and for feeding several
    /// simultaneous streams phase-aligned in one call (T5's mixer / T6's
    /// backend coordination).
    public nonisolated func write(pcm: Data, streamId: UInt32, pts: timespec) {
        write(streams: [(pcm: pcm, streamId: streamId)], pts: pts)
    }

    /// Feed up to `Self.maxSimultaneousStreams` PCM buffers in ONE call, each
    /// tagged with its own `streamId`, sharing a single `output_buffer`/`pts`
    /// (T2). Prefer this over N separate `write(pcm:streamId:pts:)` calls when
    /// several streams are ready in the same tick — the vendored fan-out
    /// (`airplay_write`) processes one shared `pts` per call, so batching keeps
    /// simultaneous streams phase-aligned instead of letting N independently
    /// enqueued closures race onto the engine thread with drifting timestamps.
    /// This is the primitive the mixer (T5) and `NativeBackend` router
    /// (T6) build on.
    ///
    /// The bytes are copied and handed to the engine thread, which is where the
    /// actual C `airplay_write` runs (R-B: every C entry point goes through
    /// `EngineThread`, never called raw). Fire-and-forget: does not await.
    /// Entries beyond `Self.maxSimultaneousStreams` and empty buffers are
    /// silently dropped (hot path — no error channel).
    ///
    /// `nonisolated` on purpose: the hot audio path must not hop the actor
    /// executor per frame. It copies each `Data` and hands the bytes to the
    /// (thread-safe) engine thread. Reads `startedFlag`/`headlessFlag`
    /// unsynchronized-vs-actor-state (same benign-race rationale as the
    /// original single-stream `write`): a late frame after teardown is simply
    /// enqueued onto a stopping loop (or, in headless mode, run inline) and
    /// dropped/no-op'd.
    public nonisolated func write(streams: [(pcm: Data, streamId: UInt32)], pts: timespec) {
        guard startedFlag.load() else { return }
        // T-ENG-SCHED-1 (H2): gap since the previous `write` call itself —
        // captured before any filtering/copying, so a late call from the
        // capture side shows up here regardless of what it contains.
        schedulingProbe.recordWriteArrival()
        let entries = streams.prefix(Self.maxSimultaneousStreams).filter { !$0.pcm.isEmpty }
        guard !entries.isEmpty else { return }

        let bytesPerSample = PCMFormat.airplay.channels * PCMFormat.airplay.bitsPerSample / 8
        let sampleRate = PCMFormat.airplay.sampleRate

        // T-ENG-CADENCE-1: record this write's audio-time contribution against
        // the wall clock. Keyed off the FIRST entry — the cadence tracker models
        // one write-rate stream; a future task can split per-stream cadence if
        // simultaneous streams stop sharing a nominal rate. Recorded for EVERY
        // producer write, including one we go on to drop below: the per-write
        // gap measures the producer's real feed rate, which our backpressure
        // decision must not distort. A write the backpressure guard then REFUSES
        // is charged back via `recordRefused` (below), so the cumulative deficit
        // still equals wall time minus audio actually DELIVERED — the receiver
        // anchor slide — instead of crediting refused audio as delivered.
        // That equality holds only for host writes: while the shim's idle
        // silence fill is running (shims/outputs.c), the receiver is also being
        // fed from below this layer, so the cumulative deficit then measures the
        // host's own shortfall, not what the receiver is missing.
        // Allocation-free, never gates the write.
        let firstSamples = entries.first.map { $0.pcm.count / bytesPerSample }
        if let firstSamples {
            cadence.record(samples: firstSamples, sampleRate: sampleRate)
        }
        // Latency budget probe (env-gated, diagnostic only): how stale is the
        // pts the producer stamped, measured on the pts's own CLOCK_MONOTONIC
        // domain? Seconds here would mean upstream capture queuing/aggregation;
        // ~10-30 ms is a healthy tap→convert→write pipeline.
        latencyProbe.record(pts: pts)

        // BACKPRESSURE (memory-leak audit 2026-07-23): reserve this call's
        // per-stream audio-time against the bounded queue-depth cap BEFORE
        // allocating any C buffer, so a dropped write costs nothing. If a stream's
        // un-drained backlog is already at the cap — the engine thread has stopped
        // draining, e.g. a vendored callback wedged in a blocking syscall — DROP
        // this write instead of piling another PCM-carrying closure onto
        // libevent's unbounded pending list. The reservation is released when the
        // enqueued body actually DRAINS (below), so the cap self-heals the instant
        // the thread catches up — it is never a one-shot trip. Batched entries are
        // admitted/dropped as a unit (they share one phase-aligned pts and can't
        // be partially delivered); the per-app router feeds one stream per call,
        // so in practice this is pure per-stream backpressure.
        let additions: [(streamId: UInt32, audioSeconds: Double)] = entries.map { entry in
            (streamId: entry.streamId,
             audioSeconds: Double(entry.pcm.count / bytesPerSample) / Double(sampleRate))
        }
        guard writeBacklog.admit(additions) else {
            // Backpressure refused this write: the audio recorded above was NOT
            // delivered. Charge it back into the cadence deficit so the
            // cumulative deficit keeps tracking the receiver-visible shortfall
            // (see `WriteCadenceTracker.recordRefused`). Same first-entry keying
            // as `record` above; allocation-free.
            if let firstSamples {
                cadence.recordRefused(samples: firstSamples, sampleRate: sampleRate)
            }
            return
        }
        let backlog = writeBacklog

        // Copy each buffer out of its `Data` (which may be reclaimed) into a C
        // buffer the engine thread owns for the duration of the write.
        struct PreparedEntry {
            let cbuf: UnsafeMutablePointer<UInt8>
            let byteCount: Int
            let samples: Int
            let streamId: UInt32
        }
        let prepared: [PreparedEntry] = entries.map { entry in
            let byteCount = entry.pcm.count
            let cbuf = UnsafeMutablePointer<UInt8>.allocate(capacity: byteCount)
            entry.pcm.copyBytes(to: cbuf, count: byteCount)
            return PreparedEntry(
                cbuf: cbuf,
                byteCount: byteCount,
                samples: byteCount / bytesPerSample,
                streamId: entry.streamId
            )
        }

        // Peak level per stream, over bytes already copied for the engine
        // thread: this is the one place the delivered audio is in hand off the
        // capture IOProc (C3 of PLAN-LIVE-DIAGNOSTICS.md).
        for entry in prepared {
            levels.record(streamId: entry.streamId, bytes: UnsafeRawPointer(entry.cbuf),
                          byteCount: entry.byteCount, channels: PCMFormat.airplay.channels)
        }

        let quality = media_quality(
            sample_rate: Int32(sampleRate),
            bits_per_sample: Int32(PCMFormat.airplay.bitsPerSample),
            channels: Int32(PCMFormat.airplay.channels),
            bit_rate: 0
        )

        // T-ENG-SCHED-1 (H1): set immediately before handing `body` to the
        // engine thread (see below) — `body`'s own first line reads this to
        // compute wake latency (enqueue instant -> body actually running).
        // A plain `var` so the closure captures it BY REFERENCE and sees the
        // value written just before enqueue, not whatever it was when `body`
        // was defined.
        var enqueueMonotonicMs: Double = 0

        let body: () -> Void = {
            // T-ENG-SCHED-1: wake latency (H1) and in-cycle work time (H3 /
            // T14's future `computation` calibration). Both allocation-free
            // ring-buffer stores — see `WriteSchedulingProbe`.
            let bodyStartMs = WriteSchedulingProbe.nowMs()
            self.schedulingProbe.recordWakeLatency(enqueuedAtMs: enqueueMonotonicMs, startedAtMs: bodyStartMs)
            // ONE defer, deliberately: these two branches each arrived with their
            // own `defer` doing the same `prepared.forEach { $0.cbuf.deallocate() }`.
            // Keeping both would deallocate every PCM buffer twice per write.
            defer {
                prepared.forEach { $0.cbuf.deallocate() }
                self.schedulingProbe.recordInCycleWork(startedAtMs: bodyStartMs, finishedAtMs: WriteSchedulingProbe.nowMs())
                // Release the backpressure reservation on DRAIN — this closure has
                // now run on the engine thread (or inline, headless). Doing it here,
                // not after `enqueue` merely returned true (which per AGENTS.md means
                // SCHEDULED, not COMPLETED), is what makes the cap self-healing.
                backlog.release(additions)
            }
            // Build a stack output_buffer. data[0] is the original (untranscoded)
            // PCM per outputs.h; each session's own ALAC encoder converts it.
            // The C array backing `data` is a tuple in Swift, but it's laid out
            // contiguously identically to the C array, so pointer arithmetic off
            // `&obuf.data.0` reaches data[1], data[2], etc. — the same trick the
            // single-entry path already relied on (index 0 with an implicit
            // zero-terminator at index 1).
            var obuf = output_buffer()
            obuf.pts = pts
            withUnsafeMutablePointer(to: &obuf.data.0) { base in
                for (i, entry) in prepared.enumerated() {
                    let d = base + i
                    d.pointee.quality = quality
                    d.pointee.buffer = entry.cbuf
                    d.pointee.bufsize = entry.byteCount
                    d.pointee.samples = Int32(entry.samples)
                    d.pointee.evbuf = nil
                    d.pointee.stream_id = entry.streamId
                }
            }
            // The slot right after the last real entry stays zeroed (buffer ==
            // NULL): each backend's write loops `for (i; obuf->data[i].buffer; i++)`.
            // outputs_write broadcasts to BOTH backends; each self-filters its own
            // sessions by stream_id/quality, so RAOP and AP2 rooms stay disjoint.
            outputs_write(&obuf)
        }

        // Headless test mode never starts the engine thread (`enterHeadlessTestMode`
        // doc), so `engineThread.enqueue` would silently no-op (its own `guard let
        // base else { return }`) and no test could observe the C fan-out. Mirror
        // the inline-vs-engine-thread split every other op uses
        // (`applyVolumeOnDevice`/`liveDeviceState`/`startOp`) via the nonisolated
        // `headlessFlag` mirror, since this method is `nonisolated` and can't read
        // the actor-isolated `issueOverride` directly. Production (headlessFlag
        // == false) hands off to the engine thread.
        // T-ENG-SCHED-1: last thing before handoff, so the wake-latency
        // measurement `body` takes on the other side covers only actual
        // scheduling delay, not this function's own remaining setup work.
        enqueueMonotonicMs = WriteSchedulingProbe.nowMs()
        if headlessFlag.load() {
            body()
        } else if let thread = engineThreadHolder.current, thread.enqueue(body, tracked: false) {
            // Untracked: an audio frame carries no continuation, so dropping a
            // late one on teardown is correct (and keeps the hot path free of a
            // per-write pending-table op). `body` will run on the engine thread
            // when this once-event fires and release its reservation there.
        } else {
            // The base is gone (pre-`start()` / mid-teardown, `current` nil or
            // `enqueue` returned false): `body` will NEVER run, so its `defer`
            // never fires. Free the buffers and release the backpressure
            // reservation here to keep the cap balanced — otherwise a reservation
            // for a body that can't drain would linger until the next
            // `start()`/`stop()` reset. (The `startedFlag` guard above already
            // makes this path rare; it is the correct-vs-leak fallback, not a hot
            // path.)
            prepared.forEach { $0.cbuf.deallocate() }
            backlog.release(additions)
        }
    }

    /// Max simultaneous `output_data` entries one `write(streams:pts:)` call
    /// can carry. Derived from the shim's fixed `output_buffer.data` array
    /// (`OUTPUTS_MAX_QUALITY_SUBSCRIPTIONS` (15) `+ 2` in `shims/outputs.h`: one
    /// slot for the original untranscoded blob the array was originally sized
    /// for, one always-zero terminator) minus 1 further reserved slot so a
    /// zero terminator (`buffer == NULL`) always remains immediately after the
    /// last real entry — `airplay_write` loops `for (i; obuf->data[i].buffer;
    /// i++)` and never sees a `bufsize`/count, only the NULL sentinel.
    static let maxSimultaneousStreams = 16

    /// The write-path backpressure cap (memory-leak audit 2026-07-23): the most
    /// *un-drained* audio, per stream, that may sit queued on the engine thread
    /// before further writes are dropped. Expressed as an audio-`TimeInterval`
    /// rather than a raw closure/frame count on purpose — a write carries
    /// `samples / sampleRate` seconds (nominal AirPlay frame = 352 samples /
    /// 44100 Hz ≈ 8 ms), so a time cap stays meaningful at any producer frame
    /// size, where a count would silently mean different amounts of buffering.
    ///
    /// 2 s is far above any healthy backlog: when the engine thread is draining,
    /// each write's `outputs_write` hands straight off to the sender's sockets, so
    /// per-stream in-flight sits at a frame or two — 2 s is ~250 nominal frames of
    /// headroom, so ordinary scheduling jitter (GC, thread contention, parallel-CI
    /// load) never trips it. It also bounds the worst case: at ~44100·4 B/s ≈
    /// 176 KB/s per stream, a stalled stream pins at most ~350 KB before dropping,
    /// versus unbounded today. And 2 s of audio is already staler than any
    /// receiver's useful buffer (the sender start buffer defaults to 2250 ms of
    /// receiver-side scheduling lead — a different quantity), so audio queued that
    /// far behind is better dropped than delivered late.
    static let maxInFlightAudioSeconds: TimeInterval = 2.0

    // MARK: - Write-cadence diagnostics (T-ENG-CADENCE-1)

    /// A snapshot of the write-cadence deficit/overrun counters (first-light
    /// backlog #4). `nonisolated` — safe to poll from any thread/task without
    /// an actor hop, same rationale as `write` itself.
    public nonisolated func writeCadenceSnapshot() -> WriteCadenceSnapshot {
        cadence.snapshot()
    }

    /// A snapshot of the env-gated pts-freshness probe (`AIRPLAY_DEBUG_LATENCY=1`,
    /// docs/latency-analysis.md). Zeros with `isEnabled == false` when the probe
    /// is off. `nonisolated` for the same reason as `writeCadenceSnapshot()`.
    public nonisolated func writeLatencySnapshot() -> WriteLatencySnapshot {
        latencyProbe.snapshot()
    }

    /// A snapshot of the write-path backpressure guard (memory-leak audit
    /// 2026-07-23): how many writes have been dropped for exceeding the per-stream
    /// queue-depth cap, and the current worst-case backlog. `droppedWrites == 0`
    /// in healthy operation. `nonisolated` for the same reason as
    /// `writeCadenceSnapshot()`.
    public nonisolated func writeBacklogSnapshot() -> WriteBacklogSnapshot {
        writeBacklog.snapshot()
    }

    /// A consistent snapshot of the always-on scheduling probe
    /// (T-ENG-SCHED-1): wake latency (H1), in-cycle work time (H3/T14
    /// calibration), and inter-arrival gap (H2). `nonisolated` and cheap to
    /// call from any thread — T2's telemetry bridge polls this every ~5s
    /// from a non-RT thread, never the engine thread.
    public nonisolated func writeSchedulingSnapshot() -> WriteSchedulingSnapshot {
        schedulingProbe.snapshot()
    }

    /// Peak level and silence run per content stream since the previous call
    /// (see `StreamLevelSnapshot`). `nonisolated`, cheap, polled every ~5 s by
    /// the host's telemetry bridge from a non-RT thread.
    public nonisolated func streamLevelSnapshot() -> [StreamLevelSnapshot] {
        levels.snapshot(sampleRate: PCMFormat.airplay.sampleRate)
    }

    // MARK: - Audio I/O workgroup (T7, docs/plans/PLAN-AUDIO-THREAD-SCHEDULING.md)

    /// Join the engine thread to the I/O workgroup published by `deviceID`, which
    /// MUST be the capture AGGREGATE device's `AudioObjectID` — never the default
    /// output device's. Measured during planning: the two publish DISTINCT
    /// workgroups that do NOT nest, so joining the output device's and then the
    /// aggregate's returns `EALREADY` and the thread ends up in the wrong one.
    ///
    /// The engine thread is the target because, until Stage 2 splits a dedicated
    /// real-time send thread out, IT is the thread doing the audio work: it runs
    /// `event_base_dispatch`, and the whole `outputs_write` → `airplay_write` →
    /// encode → encrypt → send path executes inside the closures enqueued onto it
    /// by `write(streams:pts:)`. The capture IOProc's own delivery thread is NOT a
    /// candidate: it is a HAL-owned/dispatch-serviced context we neither own nor
    /// can pin an identity to, and the HAL already runs it inside the device's
    /// workgroup — which is precisely the workgroup we are asking to be scheduled
    /// alongside.
    ///
    /// `nonisolated` and fire-and-forget (same rationale as `write`): the caller is
    /// the capture coordinator on its own state queue, and the actual join is
    /// marshaled onto the engine thread, which is the only thread allowed to
    /// perform it. Returns `false` only when there is no engine thread to schedule
    /// onto (pre-`start()` / post-`stop()`), in which case there is no membership
    /// to manage. A join that fails at the Core Audio level is reported by
    /// `EngineThread` and is deliberately non-fatal — see its `EINVAL` handling.
    @discardableResult
    public nonisolated func joinIOWorkgroup(deviceID: UInt32) -> Bool {
        engineThreadHolder.current?.updateWorkgroup(deviceID: deviceID) ?? false
    }

    /// Drop the engine thread's I/O workgroup membership, if any. Called before the
    /// aggregate that published the workgroup is destroyed (tap teardown/recreate),
    /// so the next `joinIOWorkgroup` starts from a clean slate — see
    /// `EngineThread.updateWorkgroup` for why leave-then-join is mandatory rather
    /// than merely tidy.
    @discardableResult
    public nonisolated func leaveIOWorkgroup() -> Bool {
        engineThreadHolder.current?.updateWorkgroup(deviceID: nil) ?? false
    }

    /// Test/diagnostic seam: reset the cadence counters (e.g. after a known
    /// gap such as a deliberate pause) without recreating the engine.
    func resetWriteCadence() {
        cadence.reset()
    }

    // MARK: - Shared op driver (arm -> issue -> await completion)

    /// The common "issue a device_* op and await its single deferred completion"
    /// flow, all on the engine thread. `issue` receives the resolved C device +
    /// the armed callback_id and calls the backend, returning N (the promised
    /// callback count). If N <= 0 no completion is promised and we resolve
    /// immediately (no hang). Bridges to async via CompletionRegistry.
    ///
    /// `serialize: false` means the CALLER already holds this id's `opsInFlight`
    /// slot and is composing several ops under it (`rebindOutput`'s stop+re-add);
    /// acquiring again here would deadlock, since `acquireOp` is not re-entrant.
    private func startOp(
        id: OutputID,
        serialize: Bool = true,
        onIssue: (@Sendable (Int32) -> Void)? = nil,
        issue: @escaping (UnsafeMutablePointer<output_device>, Int32) -> Int32
    ) async throws -> OutputState {
        // B5.1: serialize ops per OutputID — a second op on the same id awaits the
        // first, so two overlapping ops can never clobber each other's completion
        // waiter (the C dispatcher's "one pending callback per device" contract).
        if serialize { await acquireOp(id) }
        defer { if serialize { releaseOp(id) } }

        // In headless test mode the backend call is replaced by issueOverride and
        // the work runs inline (no engine thread / libevent). Everything else —
        // arming the REAL C dispatcher waiter and resolving through the genuine
        // completion path — is identical to production.
        let effectiveIssue = issueOverride ?? issue

        return try await withCheckedThrowingContinuation { cont in
            let body: () -> Void = { [self] in
                guard let device = outputs_device_get(id.rawValue) else {
                    cont.resume(throwing: AirPlayEngineError.unknownOutput(id)); return
                }
                // Arm a waiter and get the callback_id to hand the backend.
                let cbId = outputs_callback_add(device, Self.noopStatusCb)
                guard cbId >= 0 else {
                    cont.resume(throwing: AirPlayEngineError.operationRejected); return
                }
                // Arm with THREE resolvers: normal delivery, teardown cancel, and
                // a bounded timeout. The registry invokes exactly one of them
                // (each removes the waiter under the same lock), so the
                // continuation resumes exactly once:
                //   - `state in …returning`             on a real completion,
                //   - `…throwing .engineNotRunning`     if stop()/uninstall tears
                //     the engine down with this op in flight, or
                //   - `…throwing .opTimedOut`           if the receiver's media/PTP
                //     path stalls mid-op so the promised completion never fires
                //     (toggle-spam session 2026-07-17: 177 leaked continuations
                //     during NORMAL running, which the teardown-only cancel missed).
                // NativeBackend maps the thrown failure onto its normal op-failure
                // / recovery path — a timeout is not special-cased there.
                let armed = completions.arm(
                    callbackId: cbId,
                    timeout: opTimeout,
                    onCancel: { cont.resume(throwing: AirPlayEngineError.engineNotRunning) },
                    onTimeout: { [self] in
                        // B5.2: a timed-out op leaves its C slot armed and the
                        // session carrying this callback_id. Clear the slot (else
                        // 64 leaks exhaust outputs_callback_add) and reset the
                        // session's callback_id so a late completion can't resolve
                        // a reused slot's op. Do this BEFORE resuming the awaiter
                        // (in headless the cleanup runs inline/synchronously, so
                        // the slot is free before the next op can arm).
                        scheduleSlotCleanup(callbackId: cbId, id: id)
                        cont.resume(throwing: AirPlayEngineError.opTimedOut)
                    }
                ) { state in
                    cont.resume(returning: state)
                }
                guard armed else {
                    // B5.3: a waiter was already armed for this id (should be
                    // unreachable given per-id serialization). Release exactly
                    // the slot this call took and fail this op rather than
                    // strand it.
                    outputs_callback_clear(cbId)
                    cont.resume(throwing: AirPlayEngineError.operationRejected)
                    return
                }
                let n = effectiveIssue(device, cbId)
                // Report the raw issue count to the caller (used by flushOutput to
                // tell a real flush, n>0, from a silent no-op, n==0). Fires in both
                // production and headless (issueOverride) paths since it reads
                // `effectiveIssue`'s return.
                onIssue?(n)
                if n <= 0 {
                    // No callback promised -> no completion will arrive. Disarm
                    // and resolve immediately so we never hang (contract N<=0).
                    completions.disarm(callbackId: cbId)
                    outputs_callback_remove(device)
                    cont.resume(returning: .stopped)
                }
                // n > 0: exactly one deferred completion will resume the waiter.
            }
            if issueOverride != nil {
                body() // headless: run inline, no engine thread required
            } else if let t = engineThreadHolder.current {
                // B4: if the engine thread can't schedule the body (base torn
                // down), fail fast instead of leaking this continuation.
                if !t.enqueue(body) {
                    cont.resume(throwing: AirPlayEngineError.engineNotRunning)
                }
            } else {
                cont.resume(throwing: AirPlayEngineError.engineNotRunning)
            }
        }
    }

    /// B5.1 op-serialization gate: block until no op is in flight for `id`, then
    /// mark this op in flight. Actor-isolated, so the check-and-mark is atomic.
    private func acquireOp(_ id: OutputID) async {
        while opsInFlight.contains(id) {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                opWaiters[id, default: []].append(cont)
                let count = opWaiters[id]?.count ?? 0
                opWaiterCounts.withLock { $0[id] = count }
            }
        }
        opsInFlight.insert(id)
    }

    /// Release the in-flight op for `id` and wake every waiter (each re-checks the
    /// gate; the actor serializes them so exactly one proceeds).
    private func releaseOp(_ id: OutputID) {
        opsInFlight.remove(id)
        if let waiters = opWaiters.removeValue(forKey: id) {
            opWaiterCounts.withLock { $0[id] = nil }
            for w in waiters { w.resume() }
        }
    }

    /// B5.2: schedule the C-slot cleanup for a timed-out op onto the engine
    /// thread (or inline in headless mode). `nonisolated` because the timeout
    /// fires off-actor on the CompletionRegistry timer queue. Clears the leaked
    /// callback slot and, if the device still has a live session, resets its
    /// `callback_id` so a late completion can't resolve a reused slot's op.
    ///
    /// A9-F4 (slot-cleanup ORDERING — why a late cleanup can't clobber the NEXT
    /// op's slot). Three composed facts close the race, so `tracked: false` here
    /// is safe:
    ///   1. Per-id serialization (B5.1): the next op on this SAME `id` cannot arm
    ///      until the timed-out `startOp` returns and its `defer releaseOp(id)`
    ///      fires. A DIFFERENT-id op can never take this slot or device meanwhile:
    ///      the leaked slot stays occupied (cb != NULL) until this clear runs, so
    ///      `outputs_callback_add`'s first-free scan skips it; and `device_cb_set`
    ///      only touches THIS timed-out device.
    ///   2. Enqueue-before-resume: the `onTimeout` closure calls this (enqueuing
    ///      the cleanup) STRICTLY BEFORE it `cont.resume(throwing: .opTimedOut)`.
    ///      The next same-id op can only arm AFTER that resume propagates (throw ->
    ///      defer releaseOp -> wake waiter -> next startOp -> enqueue body), so the
    ///      cleanup is enqueued strictly before the next op's body is enqueued.
    ///   3. FIFO engine-thread queue: `EngineThread.enqueue` schedules via
    ///      `event_base_once(base, -1, EV_TIMEOUT, …, tv=NULL)`, which libevent 2.x
    ///      deliberately makes ORDER-PRESERVING (it routes a NULL/zero timeout to
    ///      `event_active` on the priority's FIFO active queue, NOT the timer
    ///      min-heap — see libevent's own "so let's make it fast (and
    ///      order-preserving)" comment). Same priority => activation order ==
    ///      execution order, so (2)'s cleanup runs before the next op's body.
    /// Headless mode is even stronger: the cleanup runs INLINE before the resume,
    /// so it completes before `startOp` returns. Regression:
    /// `SlotCleanupOrderingTests` locks facts (1)+(2) via the headless inline path.
    private nonisolated func scheduleSlotCleanup(callbackId: Int32, id: OutputID) {
        let cleanup: () -> Void = {
            outputs_callback_clear(callbackId)
            if let device = outputs_device_get(id.rawValue) {
                Self.clearSessionCallback(device)
            }
        }
        if headlessFlag.load() {
            cleanup()
        } else {
            engineThreadHolder.current?.enqueue(cleanup, tracked: false)
        }
    }

    /// Resets a timed-out device's session `callback_id` through
    /// `outputs_device_cb_set`, which picks the owning sender. Calling
    /// `output_airplay.device_cb_set` directly wrote into an AirPlay 1
    /// speaker's `raop_session` as if it were an `airplay_session` (see
    /// `issueFlush`). No-op without a live session.
    static func clearSessionCallback(_ device: UnsafeMutablePointer<output_device>) {
        guard device.pointee.session != nil else { return }
        outputs_device_cb_set(device, -1)
    }

    /// A no-op C status callback handed to outputs_callback_add. The async result
    /// is driven by the engine completion hook (CompletionRegistry), so the
    /// status cb itself does nothing — but it must be non-NULL for
    /// outputs_callback_add to accept the registration.
    private static let noopStatusCb: output_status_cb = { _, _ in }

    // MARK: - Helpers

    private func requireStarted() throws {
        // Headless test mode (issueOverride set) is treated as "running" so the
        // session ops exercise the real dispatcher without start()/airplay_init.
        guard started || issueOverride != nil else {
            throw AirPlayEngineError.engineNotRunning
        }
    }

    private func strdupC(_ s: String) -> UnsafeMutablePointer<CChar> {
        return s.withCString { strdup($0) }
    }

    // MARK: - Test seam (headless verification, build-notes §6)

    /// Enter headless test mode. Session ops (`addOutput`/`removeOutput`/
    /// `setVolume`) then run inline (no engine thread) and issue no real backend
    /// call; `issue` returns N (default 1). Tests drive the completion by firing
    /// a synthetic `outputs_cb` + `outputs_cb_deferred_run()` through the REAL C
    /// dispatcher, resuming the awaiting continuation via the genuine completion
    /// hook — proving the arm -> dispatch -> resume bridge without hardware.
    func enterHeadlessTestMode(
        issue: @escaping (UnsafeMutablePointer<output_device>, Int32) -> Int32 = { _, _ in 1 },
        opTimeout: TimeInterval = CompletionRegistry.defaultOpTimeout
    ) {
        issueOverride = issue
        self.opTimeout = opTimeout
        headlessMode = true
        headlessFlag.store(true)
        completions.install() // wire the C completion hook (start() isn't called)
        stateHub.install()    // wire the C device-state hook (T-ENG-STATESTREAM-1)
        remoteHub.install()   // wire the C remote-control hook (speaker-input task)
        // So the hot `write(pcm:pts:)` path's started-guard passes in headless
        // tests (T-ENG-CADENCE-1) without running the real engine thread/init.
        startedFlag.store(true)
        // Reconcile knownOutputs from the state stream (first-light hardening #5
        // fix) — exercised by the headless idempotency-guard test.
        startStateReconcile()
    }

    /// Register a known output (test seam) so addOutput's guard passes, without
    /// running discovery/init. The device must already be in the C registry.
    func registerKnownOutputForTest(_ id: OutputID, state: OutputState = .stopped) {
        knownOutputs[id] = state
    }

    /// The known state of an output (test/inspection).
    func stateOf(_ id: OutputID) -> OutputState? { knownOutputs[id] }

    /// Test-only: whether the completion registry has a waiter armed for
    /// `callbackId`. A headless test fires its synthetic completion only after
    /// this is true, so it can't deliver into the arm-window before the waiter
    /// exists (which would be dropped and hang/time-out the op).
    func hasArmedWaiterForTest(callbackId: Int32) -> Bool {
        completions.hasWaiter(callbackId: callbackId)
    }

    /// Test-only: the synchronous twin of ``hasArmedWaiterForTest(callbackId:)``,
    /// for a `SuiteWait.until` condition, which cannot await the actor.
    nonisolated func waiterIsArmedForTest(callbackId: Int32) -> Bool {
        completions.hasWaiter(callbackId: callbackId)
    }

    /// Test-only: how many ops are parked at the per-output gate for `id`
    /// (`opWaiters[id]?.count`), readable from a `SuiteWait.until` condition.
    nonisolated func opWaiterCountForTest(_ id: OutputID) -> Int {
        opWaiterCounts.withLock { $0[id] ?? 0 }
    }

    /// Test-only: make the armed op's real timeout timer fire now. Returns
    /// `false` when `callbackId` has no armed timer.
    nonisolated func expireOpTimeoutForTest(callbackId: Int32) -> Bool {
        completions.expireTimeoutForTest(callbackId: callbackId)
    }

    /// Test-only: run the op-timeout handler for `callbackId` as a timer that
    /// fired after the op already resolved would.
    nonisolated func fireOpTimeoutForTest(callbackId: Int32) {
        completions.fireTimeoutForTest(callbackId: callbackId)
    }

    /// Test-only: map C descriptor -> keyval feed WITHOUT the engine thread, so a
    /// headless test can assert descriptor->registry mapping. Returns the id the
    /// vendored discovery callback registered the device under, or nil.
    func feedDescriptorForTest(_ descriptor: DeviceDescriptor) -> OutputID? {
        guard let id = descriptor.parsedID else { return nil }
        feedDescriptor(descriptor, appearing: true)
        knownOutputs[id] = .stopped
        return id
    }
}

/// Fans the C device-state hook (`outputs_engine_state`, shims/outputs.c) out to
/// any number of `AsyncStream<(OutputID, OutputState)>` subscribers — the state
/// half of the dispatcher bridge (T-ENG-STATESTREAM-1).
///
/// This is the state-stream counterpart to `CompletionRegistry`: the C hook is a
/// `@convention(c)` pointer that can't capture Swift state, so it targets one
/// process-wide `shared` hub (one engine per process in practice). The hub fires
/// on the engine thread (that's where the deferred drain runs) and yields into
/// each live continuation. `AsyncStream`'s buffer + continuation are themselves
/// thread-safe; we guard the subscriber table with a lock for the rare
/// subscribe/terminate races off the engine thread.
///
/// NB device-state deliveries are advisory and continuous — a slow/paused
/// consumer must never wedge the engine thread — so streams use an
/// `.unbounded` buffer (state notes are tiny and low-rate; see the C ring bound).
final class StateStreamHub: @unchecked Sendable {

    /// The single active hub the C hook reads. Set by `install()`.
    static private(set) var shared: StateStreamHub?

    private var continuations: [UUID: AsyncStream<(OutputID, OutputState)>.Continuation] = [:]
    private let lock = NSLock()

    /// Install this hub as the process-wide target and wire the C hook. Called on
    /// the engine thread right after the dispatcher is initialised (alongside
    /// `CompletionRegistry.install()`).
    @discardableResult
    func install() -> Bool {
        let displaced = StateStreamHub.shared.map { $0 !== self } ?? false
        if displaced {
            Logger(subsystem: "com.airplayengine", category: "state-stream")
                .fault("StateStreamHub.install: a second hub is replacing a live one; the first engine's state stream goes silent")
        }
        StateStreamHub.shared = self
        outputs_engine_state_set({ deviceId, state, _ in
            StateStreamHub.shared?.deliver(deviceId: deviceId, state: state)
        }, nil)
        return !displaced
    }

    /// Tear down the hook and finish every live stream (on stop).
    func uninstall() {
        outputs_engine_state_set(nil, nil)
        lock.lock()
        let live = continuations
        continuations.removeAll()
        lock.unlock()
        for (_, c) in live { c.finish() }
        if StateStreamHub.shared === self { StateStreamHub.shared = nil }
    }

    /// A fresh independent stream of `(OutputID, OutputState)` transitions.
    func makeStream() -> AsyncStream<(OutputID, OutputState)> {
        AsyncStream(bufferingPolicy: .unbounded) { continuation in
            let key = UUID()
            lock.lock(); continuations[key] = continuation; lock.unlock()
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.lock(); self.continuations[key] = nil; self.lock.unlock()
            }
        }
    }

    /// Called by the C hook on the engine thread for every reported transition
    /// (armed op completions AND spent-id out-of-band reports). Maps the C state
    /// and yields `(OutputID, OutputState)` to each live subscriber.
    private func deliver(deviceId: UInt64, state: output_device_state) {
        let mapped = OutputState(state)
        let id = OutputID(rawValue: deviceId)
        lock.lock(); let targets = Array(continuations.values); lock.unlock()
        for c in targets { c.yield((id, mapped)) }
    }
}

/// Fans the C remote-control hook (`airplayengine_remote_event_set`,
/// shims/engine_bridge.c) out to any number of `AsyncStream<RemoteEvent>`
/// subscribers — the receiver→sender counterpart of ``StateStreamHub`` (speaker-
/// input task).
///
/// Same shape as ``StateStreamHub`` (one process-wide `shared` the
/// `@convention(c)` hook targets; a lock-guarded subscriber table; `.unbounded`
/// buffers because deliveries are advisory and a slow consumer must never wedge
/// the producer). The ONE difference is the producer thread: this hook fires on
/// the vendored "airplay events" thread, not the engine thread — which is fine,
/// as every touch point here (`AsyncStream` yield/finish, the `NSLock`) is
/// thread-safe. `install()`/`uninstall()` are still called on the engine thread,
/// bracketing airplay_init/airplay_deinit so the C pointer is set before the
/// events thread exists and cleared after it is joined (no set/read race).
final class RemoteEventHub: @unchecked Sendable {

    /// The single active hub the C hook reads. Set by `install()`.
    static private(set) var shared: RemoteEventHub?

    private var continuations: [UUID: AsyncStream<RemoteEvent>.Continuation] = [:]
    private let lock = NSLock()

    /// Install this hub as the process-wide target and wire the C hook. MUST run
    /// before airplay_init spawns the events thread (see the type doc).
    @discardableResult
    func install() -> Bool {
        let displaced = RemoteEventHub.shared.map { $0 !== self } ?? false
        if displaced {
            Logger(subsystem: "com.airplayengine", category: "remote-events")
                .fault("RemoteEventHub.install: a second hub is replacing a live one; the first engine's remote events go silent")
        }
        RemoteEventHub.shared = self
        airplayengine_remote_event_set({ deviceId, event, volume, _ in
            RemoteEventHub.shared?.deliver(deviceId: deviceId, event: event, volume: volume)
        }, nil)
        return !displaced
    }

    /// Tear down the hook and finish every live stream (on stop). MUST run after
    /// airplay_deinit joins the events thread.
    func uninstall() {
        airplayengine_remote_event_set(nil, nil)
        lock.lock()
        let live = continuations
        continuations.removeAll()
        lock.unlock()
        for (_, c) in live { c.finish() }
        if RemoteEventHub.shared === self { RemoteEventHub.shared = nil }
    }

    /// A fresh independent stream of ``RemoteEvent``s.
    func makeStream() -> AsyncStream<RemoteEvent> {
        AsyncStream(bufferingPolicy: .unbounded) { continuation in
            let key = UUID()
            lock.lock(); continuations[key] = continuation; lock.unlock()
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.lock(); self.continuations[key] = nil; self.lock.unlock()
            }
        }
    }

    /// Called by the C hook on the events thread for every decoded remote event.
    /// Maps the C enum + payload to a ``RemoteEvent`` and yields to each live
    /// subscriber. An `AIRPLAYENGINE_REMOTE_UNKNOWN` (or any unmapped value) is
    /// dropped rather than surfaced.
    private func deliver(deviceId: UInt64, event: airplayengine_remote_event, volume: Double) {
        let mapped: RemoteEvent
        if event == AIRPLAYENGINE_REMOTE_VOLUME {
            mapped = .volume(OutputID(rawValue: deviceId), level: max(0.0, min(1.0, volume)))
        } else if let command = TransportCommand(event) {
            mapped = .transport(command)
        } else {
            return
        }
        lock.lock(); let targets = Array(continuations.values); lock.unlock()
        for c in targets { c.yield(mapped) }
    }
}

extension TransportCommand {
    /// Map the vendored remote-event enum to a transport command, or nil for the
    /// non-transport values (volume / unknown).
    init?(_ c: airplayengine_remote_event) {
        switch c {
        case AIRPLAYENGINE_REMOTE_PLAYPAUSE: self = .playPause
        case AIRPLAYENGINE_REMOTE_NEXT:      self = .next
        case AIRPLAYENGINE_REMOTE_PREVIOUS:  self = .previous
        default:                             return nil
        }
    }
}

/// Write-cadence deficit/overrun tracker (T-ENG-CADENCE-1, first-light
/// backlog #4). Models OwnTone's `player.c` `pb_write_deficit_max`
/// bookkeeping in the neutral Swift layer (no vendored C touched — the write
/// hot path already runs entirely in Swift/`EngineThread.enqueue` before
/// reaching `output_airplay.write`).
///
/// DESIGN: every `write(pcm:pts:)` call carries a fixed amount of audio time
/// (`samples / sampleRate`). Comparing the wall-clock time actually elapsed
/// between two consecutive writes (`CLOCK_MONOTONIC_RAW`, immune to
/// wall-clock adjustment) against that audio-time delta yields a per-write
/// "gap": positive means the caller took LONGER than the audio it just
/// delivered represents (a deficit — the producer is behind, e.g. capture
/// underfeeding/buffer starvation) and negative means it took LESS time (an
/// overrun — bursty/ahead-of-real-time delivery, e.g. catching up after a
/// stall). Deficit and overrun are accumulated into SEPARATE running totals
/// (never let one cancel the other — the plan explicitly wants both surfaced)
/// while `lastGapSeconds` reports the instantaneous value.
///
/// READING THESE NUMBERS: `deficitSeconds` alone is NOT the drift. It is a
/// one-sided sum, and real scheduling jitter is symmetric — it lands in both
/// buckets at the same rate, inflating each without a sample being lost. In
/// live telemetry the two medians agree to three decimals. Read
/// `netDriftSeconds` (deficit minus overrun); a deficit-only reading reports a
/// steady slide that is not happening.
///
/// Gaps longer than `stallGapSeconds` are NOT cadence information — they are
/// discontinuities (playback paused, the Mac slept, the tap was torn down and
/// rebuilt) and land in `stalledSeconds`/`stallCount` instead. Charged to the
/// deficit they dwarf everything else: one observed sleep contributed 173,750 s.
///
/// HOT-PATH CONTRACT: `record` is allocation-free — every field is a fixed-
/// size scalar guarded by an `NSLock` (no arrays/dictionaries/closures
/// created), matching the allocation-free requirement for `write(pcm:pts:)`,
/// which already allocates exactly one C buffer per call and nothing else.
/// `record` NEVER throws, blocks the caller beyond the lock, or influences
/// whether the write proceeds — purely diagnostic bookkeeping.
///
/// LOGGING: crossing a coarse threshold (currently >= 250ms of accumulated
/// deficit or overrun since the last log) emits one `os_log` line via the
/// `.default` level so sustained cadence trouble is visible without spamming
/// a log line per write (which, at ~86.1 writes/sec, would be prohibitively
/// noisy). That figure is the IOProc's own cadence — 512 frames /
/// 44100 Hz ≈ 11.61 ms per cycle → 1000/11.61 ≈ 86.1 — because `write` is
/// called once per IOProc buffer, not once per RTP packet. (An earlier
/// version of this comment claimed "~226 writes/sec for 352-sample frames at
/// 44.1kHz" — both numbers were wrong: 44100/352 ≈ 125.3 is the RTP *packet*
/// cadence [`AIRPLAY_SAMPLES_PER_PACKET`], a different quantity from the
/// write cadence measured here. See plan §B.3/F25.)
/// The figure printed after the gap is the net drift, deficit minus
/// overrun, the same number as `WriteCadenceSnapshot.netDriftSeconds`.
final class WriteCadenceTracker: @unchecked Sendable {
    private let lock = NSLock()
    private let log = Logger(subsystem: "com.airplayengine", category: "write-cadence")

    private var writeCount: UInt64 = 0
    private var deficitSeconds: Double = 0
    private var overrunSeconds: Double = 0
    private var lastGapSeconds: Double = 0
    private var lastWriteMonotonic: Double?
    private var refusedWrites: UInt64 = 0
    private var refusedSeconds: Double = 0
    private var stalledSeconds: Double = 0
    private var stallCount: UInt64 = 0

    /// Deficit/overrun accumulated (independently) since the last threshold
    /// log, so repeated small gaps don't each re-trigger a log line.
    private var deficitSinceLog: Double = 0
    private var overrunSinceLog: Double = 0
    private static let logThresholdSeconds: Double = 0.25

    /// A single gap longer than this is a discontinuity, not slow feeding, so
    /// it is charged to `stalledSeconds` instead of `deficitSeconds`.
    ///
    /// razor: one flat threshold rather than a state machine consulting
    /// playback/sleep/rebuild state. 5 s clears the worst gap still worth
    /// measuring (a tap rebuild costs ~0.5 s of audio) by an order of
    /// magnitude, and sits below the shortest idle gap seen in live telemetry
    /// (8 s). Upgrade path if that margin ever closes: have the coordinator
    /// call `reset()` on its own start/stop edges and drop the heuristic.
    ///
    /// Injectable so tests can cross it without a real five-second sleep;
    /// production always takes the default.
    private let stallGapSeconds: Double

    /// Same idiom as `stallGapSeconds` above: injectable so a test can drive
    /// deterministic gaps without a real sleep. Production always takes the
    /// default, which is the real monotonic clock this class exists to
    /// measure against — nothing about a live producer's cadence changes.
    private let now: () -> Double

    init(stallGapSeconds: Double = 5.0, now: @escaping () -> Double = WriteCadenceTracker.monotonicSeconds) {
        self.stallGapSeconds = stallGapSeconds
        self.now = now
    }

    /// Record one write's audio-time contribution against the wall clock.
    /// Called on every `write(pcm:pts:)` invocation, off the actor, possibly
    /// from a producer thread under load — hence the lock rather than actor
    /// isolation (an actor hop is exactly what the hot path must avoid).
    func record(samples: Int, sampleRate: Int) {
        guard samples > 0, sampleRate > 0 else { return }
        let now = self.now()
        let audioSeconds = Double(samples) / Double(sampleRate)

        lock.lock()
        writeCount &+= 1
        defer { lock.unlock() }

        guard let last = lastWriteMonotonic else {
            // First write: nothing to compare against yet.
            lastWriteMonotonic = now
            return
        }
        lastWriteMonotonic = now

        let wallElapsed = now - last
        // gap > 0: wall clock ran ahead of the audio delivered (deficit).
        // gap < 0: audio delivered outran the wall clock (overrun/burst).
        let gap = wallElapsed - audioSeconds
        lastGapSeconds = gap

        if gap > stallGapSeconds {
            // A discontinuity, not slow feeding — see `stallGapSeconds`.
            stalledSeconds += gap
            stallCount &+= 1
        } else if gap > 0 {
            deficitSeconds += gap
            deficitSinceLog += gap
        } else if gap < 0 {
            overrunSeconds += -gap
            overrunSinceLog += -gap
        }

        if deficitSinceLog >= Self.logThresholdSeconds {
            let total = deficitSeconds - overrunSeconds
            deficitSinceLog = 0
            log.notice("write-cadence deficit: +\(gap, format: .fixed(precision: 4))s gap, net \(total, format: .fixed(precision: 3))s")
        } else if overrunSinceLog >= Self.logThresholdSeconds {
            let total = deficitSeconds - overrunSeconds
            overrunSinceLog = 0
            log.notice("write-cadence overrun: \(gap, format: .fixed(precision: 4))s gap, net \(total, format: .fixed(precision: 3))s")
        }
    }

    /// Record one write the backpressure guard REFUSED after `record` had
    /// already credited its audio time as delivered (see the call-site pairing
    /// in `AirPlayEngine.write(streams:pts:)`). Charges the refused audio back
    /// into the cumulative deficit — refused audio is genuinely never delivered,
    /// so it belongs in the drift — and tracks the refusals separately so the
    /// engine's own drop-site contribution stays distinguishable from a slow
    /// producer. Deliberately does NOT touch
    /// `deficitSinceLog` (no new os_log traffic from the hot path) nor
    /// `lastGapSeconds`/`lastWriteMonotonic` (the paired `record` already
    /// measured this write's producer gap). Same hot-path contract as `record`:
    /// allocation-free scalars under the one lock.
    func recordRefused(samples: Int, sampleRate: Int) {
        guard samples > 0, sampleRate > 0 else { return }
        let audioSeconds = Double(samples) / Double(sampleRate)
        lock.lock(); defer { lock.unlock() }
        refusedWrites &+= 1
        refusedSeconds += audioSeconds
        deficitSeconds += audioSeconds
    }

    /// A consistent snapshot of the counters.
    func snapshot() -> WriteCadenceSnapshot {
        lock.lock(); defer { lock.unlock() }
        return WriteCadenceSnapshot(
            writeCount: writeCount,
            deficitSeconds: deficitSeconds,
            overrunSeconds: overrunSeconds,
            lastGapSeconds: lastGapSeconds,
            refusedWrites: refusedWrites,
            refusedSeconds: refusedSeconds,
            stalledSeconds: stalledSeconds,
            stallCount: stallCount
        )
    }

    /// Reset all counters and forget the last-write timestamp (the next
    /// `record` call starts a fresh baseline instead of comparing against a
    /// stale timestamp).
    func reset() {
        lock.lock(); defer { lock.unlock() }
        writeCount = 0
        deficitSeconds = 0
        overrunSeconds = 0
        lastGapSeconds = 0
        lastWriteMonotonic = nil
        deficitSinceLog = 0
        overrunSinceLog = 0
        refusedWrites = 0
        refusedSeconds = 0
        stalledSeconds = 0
        stallCount = 0
    }

    /// `CLOCK_MONOTONIC_RAW` in seconds — immune to NTP/wall-clock slew,
    /// matching the intent of comparing REAL elapsed producer time (not the
    /// `pts` the caller claims, which is exactly what a broken producer would
    /// get wrong).
    private static func monotonicSeconds() -> Double {
        var ts = timespec()
        clock_gettime(CLOCK_MONOTONIC_RAW, &ts)
        return Double(ts.tv_sec) + Double(ts.tv_nsec) / 1e9
    }
}

/// Write-path backpressure guard (memory-leak audit 2026-07-23) — the ONE
/// unbounded-growth site a full audit found in this engine layer.
///
/// `AirPlayEngine.write(streams:pts:)` heap-copies each PCM buffer and enqueues a
/// closure onto the single engine thread via `EngineThread.enqueue`/
/// `event_base_once`. There was no queue-depth measure, drop policy, or cap
/// anywhere on that path, so if the engine thread ever stops draining (a real,
/// documented failure mode — a vendored callback wedged in a blocking syscall,
/// which is exactly when `EngineThread.stop()` gives up and leaks the thread)
/// producers keep enqueueing at audio cadence and libevent's pending-event list
/// grows without bound — hundreds of KB/s per active stream for as long as the
/// stall lasts. This guard bounds it.
///
/// DESIGN
/// - PER STREAM. The per-app router (`NativeBackend`) feeds one `streamId` per
///   `write` call — one mixed buffer per destination-set — so a single stalled
///   destination must not cause writes for unrelated streams to be dropped. (The
///   engine thread is shared, so a true thread wedge stalls every stream at once;
///   per-stream accounting simply keeps recovery independent and never penalizes
///   a healthy stream for a noisy neighbor.)
/// - AUDIO-TIME cap, not a frame count. A write carries `samples / sampleRate`
///   seconds; a `TimeInterval` cap stays meaningful regardless of the producer's
///   frame size, where a raw closure count would silently mean different amounts
///   of buffering at different sizes.
/// - REFUSE THE INCOMING WRITE when full. At/over the cap we drop the incoming
///   write — never enqueue it — rather than block the producer or grow further.
///   (We can't evict an already-queued frame: once a closure is handed to
///   `event_base_once` it lives in libevent's pending list, and reaching in to
///   drop it would mean modifying `EngineThread`/the vendored core — out of
///   scope. Refusing at the Swift boundary is the correct place to cap.) Audio
///   that can't be handed to the engine thread in time is better dropped than
///   buffered into staleness, matching the vendored UDP `sendto`-drop-on-stall
///   philosophy one layer down.
/// - SELF-HEALING, never one-shot. A reservation is released when the write's
///   body actually RUNS on the engine thread (drains) — see `write`'s `body`
///   `defer` — not when `enqueue` returns (which per AGENTS.md means SCHEDULED,
///   not COMPLETED). The admit test uses ">= cap on the CURRENT backlog", so an
///   empty stream always admits: an oversized single write can never permanently
///   wedge a stream, and the cap clears the instant one queued frame drains.
///
/// HOT-PATH CONTRACT: `admit`/`release` allocate nothing beyond the caller's tiny
/// per-call `additions` list; all state is a scalar/dictionary guarded by one
/// `NSLock` — the same lock discipline as ``WriteCadenceTracker`` (the hot write
/// path is `nonisolated` and must not hop the actor executor per frame).
final class WriteBacklogGuard: @unchecked Sendable {
    private let lock = NSLock()
    private let log = Logger(subsystem: "com.airplayengine", category: "write-backlog")

    /// The cap: max un-drained audio-seconds per stream before writes are dropped.
    let capSeconds: Double

    /// Audio-seconds enqueued-but-not-yet-drained, per `streamId`. An absent key
    /// means zero; a key is pruned back out when its backlog returns to zero, so
    /// the dictionary stays bounded by the number of concurrently-active streams.
    private var inFlight: [UInt32: Double] = [:]
    /// Streams currently in the "dropping" state (backlog at/over the cap). Used
    /// to log the enter/leave transition ONCE each instead of once per dropped
    /// frame (~125/s during a stall).
    private var dropping: Set<UInt32> = []
    /// Cumulative write CALLS dropped across all streams (diagnostic).
    private var droppedWrites: UInt64 = 0

    init(capSeconds: Double) { self.capSeconds = capSeconds }

    /// Try to admit one `write` call's per-stream audio-time additions as a UNIT.
    /// Returns `true` — the caller enqueues, and MUST later `release` the SAME
    /// `additions` when the write drains — or `false`, meaning the caller drops
    /// the whole call and does not enqueue. Atomic across all involved streams so
    /// a phase-aligned batch is admitted or dropped together.
    @discardableResult
    func admit(_ additions: [(streamId: UInt32, audioSeconds: Double)]) -> Bool {
        lock.lock(); defer { lock.unlock() }

        // Refuse the whole call if ANY involved stream is already at/over the cap.
        let overCap = additions.contains { (inFlight[$0.streamId] ?? 0) >= capSeconds }
        if overCap {
            droppedWrites &+= 1
            for a in additions where (inFlight[a.streamId] ?? 0) >= capSeconds {
                if dropping.insert(a.streamId).inserted {
                    log.notice("write-backlog cap (\(self.capSeconds, format: .fixed(precision: 1))s) reached for stream \(a.streamId); dropping writes until it drains")
                }
            }
            return false
        }

        for a in additions {
            inFlight[a.streamId, default: 0] += a.audioSeconds
            if dropping.remove(a.streamId) != nil {
                log.notice("write-backlog for stream \(a.streamId) recovered; resuming writes")
            }
        }
        return true
    }

    /// Release (drain) a previously-admitted write's per-stream audio-time — call
    /// exactly once, with the SAME `additions` passed to `admit`, when the write's
    /// body has actually run on the engine thread.
    func release(_ additions: [(streamId: UInt32, audioSeconds: Double)]) {
        lock.lock(); defer { lock.unlock() }
        for a in additions {
            let remaining = (inFlight[a.streamId] ?? 0) - a.audioSeconds
            if remaining <= 1e-9 {
                inFlight[a.streamId] = nil // clamp negatives + prune to bound the dict
            } else {
                inFlight[a.streamId] = remaining
            }
        }
    }

    /// Current un-drained backlog for `streamId` (seconds of audio). Test/inspect.
    func inFlightSeconds(streamId: UInt32) -> Double {
        lock.lock(); defer { lock.unlock() }
        return inFlight[streamId] ?? 0
    }

    /// A consistent snapshot of the guard's counters.
    func snapshot() -> WriteBacklogSnapshot {
        lock.lock(); defer { lock.unlock() }
        return WriteBacklogSnapshot(
            droppedWrites: droppedWrites,
            maxInFlightSeconds: inFlight.values.max() ?? 0,
            streamsTracked: inFlight.count
        )
    }

    /// Clear all backlog, dropping-state, and counters (fresh engine session).
    func reset() {
        lock.lock(); defer { lock.unlock() }
        inFlight.removeAll()
        dropping.removeAll()
        droppedWrites = 0
    }
}

/// A consistent snapshot of ``WriteLatencyProbe`` counters (cumulative since
/// engine start / last reset).
public struct WriteLatencySnapshot: Sendable, Equatable {
    /// Writes observed (0 when the probe is disabled — see `isEnabled`).
    public var writeCount: UInt64
    /// Mean pts→now age across all observed writes, in milliseconds.
    public var averagePtsAgeMs: Double
    /// Smallest observed pts→now age, in milliseconds (0 when no writes yet).
    public var minPtsAgeMs: Double
    /// Largest observed pts→now age, in milliseconds (0 when no writes yet).
    public var maxPtsAgeMs: Double
    /// Whether the probe was enabled (`AIRPLAY_DEBUG_LATENCY=1` or injected).
    public var isEnabled: Bool
}

/// Env-gated pts-freshness probe for the click-to-sound latency budget
/// (docs/latency-analysis.md). Measures, per `write(pcm:pts:)`, how far the
/// producer's `pts` lags "now" on `CLOCK_MONOTONIC` — the SAME clock domain the
/// pts is stamped on (`CoreAudioSystemTap.timespec(fromHostTime:)` rebases mach
/// host time onto CLOCK_MONOTONIC) and the same domain the vendored sync path
/// compares against (`timestamp_set`/`packets_sync_send`). NOT
/// `CLOCK_MONOTONIC_RAW` (the cadence tracker's clock): pts age straddles two
/// timestamps on the pts domain, so it must be measured there.
///
/// WHY: total click-to-sound decomposes as
///   pts age (this probe, expect ~10–30 ms)
///   + sender scheduling lead (startBufferMs − 250, deterministic)
///   + receiver-applied latency (the receiver's own choice, ≥ 250 ms)
/// so with this probe's number and a stopwatch measurement, the
/// receiver-applied share falls out by subtraction — the one term we can't
/// observe from the sender side.
///
/// HOT-PATH CONTRACT: mirrors ``WriteCadenceTracker`` — allocation-free scalar
/// updates under an `NSLock`, never gates the write, and a DISABLED probe
/// (the default: enablement is read once from `AIRPLAY_DEBUG_LATENCY`) costs a
/// single Bool check. Logging is rate-limited to one line per `logInterval`
/// (default 5 s), emitted via os_log AND stderr (gated runs watch a terminal).
final class WriteLatencyProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let log = Logger(subsystem: "com.airplayengine", category: "latency")
    /// Guarded by `lock` — mutable so `AirPlayEngine.setStartBufferMs` keeps the
    /// logged "sender lead" honest after a runtime change.
    private var startBufferMs: Int
    private let enabled: Bool
    private let logInterval: Double

    // Cumulative (served by snapshot()).
    private var writeCount: UInt64 = 0
    private var sumAgeMs: Double = 0
    private var minAgeMs: Double = .infinity
    private var maxAgeMs: Double = -.infinity

    // Current log window.
    private var windowCount: UInt64 = 0
    private var windowSumMs: Double = 0
    private var windowStart: Double?

    init(
        startBufferMs: Int,
        enabled: Bool = ProcessInfo.processInfo.environment["AIRPLAY_DEBUG_LATENCY"] == "1",
        logInterval: Double = 5.0
    ) {
        self.startBufferMs = startBufferMs
        self.enabled = enabled
        self.logInterval = logInterval
    }

    /// Track a runtime start-buffer change so the logged sender lead stays
    /// accurate. Thread-safe; cheap enough to call from any context.
    func updateStartBufferMs(_ ms: Int) {
        lock.lock()
        startBufferMs = ms
        lock.unlock()
    }

    /// Record one write's pts against CLOCK_MONOTONIC now. No-op when disabled.
    func record(pts: timespec) {
        guard enabled else { return }
        var now = timespec()
        clock_gettime(CLOCK_MONOTONIC, &now)
        let nowSeconds = Double(now.tv_sec) + Double(now.tv_nsec) / 1e9
        let ptsSeconds = Double(pts.tv_sec) + Double(pts.tv_nsec) / 1e9
        let ageMs = (nowSeconds - ptsSeconds) * 1000

        lock.lock()
        defer { lock.unlock() }
        writeCount &+= 1
        sumAgeMs += ageMs
        minAgeMs = Swift.min(minAgeMs, ageMs)
        maxAgeMs = Swift.max(maxAgeMs, ageMs)
        windowCount &+= 1
        windowSumMs += ageMs

        guard let start = windowStart else {
            windowStart = nowSeconds
            return
        }
        let elapsed = nowSeconds - start
        guard elapsed >= logInterval, windowCount > 0 else { return }

        let windowAvg = windowSumMs / Double(windowCount)
        let writesPerSec = Double(windowCount) / elapsed
        let senderLeadMs = Double(startBufferMs - 250)
        let predictedSeconds = (senderLeadMs + windowAvg) / 1000
        let line = String(
            format: "latency probe: pts age avg %.1fms (min %.1f / max %.1f cumulative) | %.0f writes/s | "
                + "sender lead %.0fms (start_buffer %dms − 250) | click-to-sound ≈ %.2fs + receiver-applied (≥0.25s)",
            windowAvg, minAgeMs, maxAgeMs, writesPerSec, senderLeadMs, startBufferMs, predictedSeconds)
        log.notice("\(line, privacy: .public)")
        FileHandle.standardError.write(Data((line + "\n").utf8))

        windowCount = 0
        windowSumMs = 0
        windowStart = nowSeconds
    }

    /// A consistent snapshot of the cumulative counters.
    func snapshot() -> WriteLatencySnapshot {
        lock.lock()
        defer { lock.unlock() }
        return WriteLatencySnapshot(
            writeCount: writeCount,
            averagePtsAgeMs: writeCount > 0 ? sumAgeMs / Double(writeCount) : 0,
            minPtsAgeMs: minAgeMs.isFinite ? minAgeMs : 0,
            maxPtsAgeMs: maxAgeMs.isFinite ? maxAgeMs : 0,
            isEnabled: enabled
        )
    }
}

// MARK: - Write-scheduling diagnostic probe (T-ENG-SCHED-1)

/// Fixed-capacity ring buffer of millisecond samples backing
/// `WriteSchedulingProbe`. `record(_:)` is allocation-free — it overwrites a
/// preallocated slot, matching the hot-path contract `WriteCadenceTracker`/
/// `WriteLatencyProbe` already establish. `snapshotWindow()` is NOT
/// allocation-free (it copies the current window into a new `Array`) and
/// must only be called from the rate-limited log path or an external
/// `WriteSchedulingProbe.snapshot()` poll — never per-`record()`. Not
/// `Sendable`/thread-safe on its own: every call is made under
/// `WriteSchedulingProbe`'s single lock, same pattern as the counters inside
/// `WriteCadenceTracker`/`WriteLatencyProbe`.
private final class MetricRing {
    private let capacity: Int
    private let buffer: UnsafeMutablePointer<Double>
    private var writeIndex = 0
    private var filled = 0
    private(set) var cumulativeCount: UInt64 = 0

    init(capacity: Int) {
        precondition(capacity > 0)
        self.capacity = capacity
        buffer = UnsafeMutablePointer<Double>.allocate(capacity: capacity)
        buffer.initialize(repeating: 0, count: capacity)
    }

    deinit {
        buffer.deinitialize(count: capacity)
        buffer.deallocate()
    }

    /// Allocation-free: overwrites the next ring slot in place.
    func record(_ valueMs: Double) {
        buffer[writeIndex] = valueMs
        writeIndex += 1
        if writeIndex == capacity { writeIndex = 0 }
        if filled < capacity { filled += 1 }
        cumulativeCount &+= 1
    }

    /// Copies the current (bounded, fixed-size) window out. Allocates —
    /// callers keep this off the per-`record()` hot path.
    func snapshotWindow() -> [Double] {
        guard filled > 0 else { return [] }
        return (0..<filled).map { buffer[$0] }
    }
}

/// Nearest-rank percentile helper shared by all three
/// `WriteSchedulingProbe` metric families. `cumulativeCount` is reported
/// separately from `samples.count` because the former is the total ever
/// recorded while the latter is bounded by the ring's fixed capacity (see
/// `MetricRing`).
private func percentileStats(_ samples: [Double], cumulativeCount: UInt64) -> WriteSchedulingMetricSnapshot {
    guard !samples.isEmpty else { return WriteSchedulingMetricSnapshot(count: cumulativeCount) }
    let sorted = samples.sorted()
    func pct(_ p: Double) -> Double {
        let idx = Swift.min(sorted.count - 1, Swift.max(0, Int((p * Double(sorted.count - 1)).rounded())))
        return sorted[idx]
    }
    return WriteSchedulingMetricSnapshot(
        count: cumulativeCount,
        p50Ms: pct(0.50),
        p95Ms: pct(0.95),
        p99Ms: pct(0.99),
        maxMs: sorted.last ?? 0
    )
}

/// Always-on diagnostic probe (plan Q5a: "probe always-on, rate-limited" —
/// unlike the env-gated `WriteLatencyProbe`) built to discriminate the three
/// competing causes of audio dropouts under system load
/// (docs/plans/PLAN-AUDIO-THREAD-SCHEDULING.md §B.4, task T1):
///
///   - **wake latency** (H1 — send-thread starvation): time from the instant
///     `write(streams:pts:)` hands its closure to the engine thread to the
///     instant that closure actually starts running. Large values under
///     load mean the send thread isn't being scheduled promptly.
///   - **in-cycle work time** (H3 / a future real-time budget): wall time
///     from that closure's entry to its exit. This is what T14 calibrates
///     the real-time `computation` constant from (3× measured p99) and also
///     exposes pathological in-cycle stalls on its own.
///   - **inter-arrival gap** (H2 — capture-side underrun): time between
///     successive `write` calls themselves, independent of anything that
///     happens to a call after it arrives. Late arrivals here point at the
///     capture side, not the send thread.
///
/// HOT-PATH CONTRACT: mirrors `WriteCadenceTracker`/`WriteLatencyProbe` —
/// each `record*` entry point does one preallocated `MetricRing` store under
/// a single `NSLock`; no allocation, no closure capturing heap state per
/// call. Percentile computation (sort) and the log line (`String(format:)`)
/// happen only on the rate-limited log path (≤ once per `logInterval`) or
/// when `snapshot()` is polled from a non-RT thread (T2's telemetry bridge)
/// — both are exempt from the allocation-free rule by the same precedent
/// `WriteLatencyProbe.record` already relies on for its own log line.
///
/// `CLOCK_MONOTONIC_RAW` throughout, matching `WriteCadenceTracker` (immune
/// to NTP/wall-clock slew) — appropriate because all three families measure
/// real elapsed scheduling time, never the producer's claimed `pts` (that is
/// `WriteLatencyProbe`'s job, on `CLOCK_MONOTONIC`).
final class WriteSchedulingProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let log = Logger(subsystem: "com.airplayengine", category: "write-scheduling")
    private let logInterval: Double

    private let wakeRing: MetricRing
    private let workRing: MetricRing
    private let gapRing: MetricRing

    private var lastWriteArrivalMs: Double?
    private var windowStartMs: Double?

    /// Same idiom as `WriteCadenceTracker.now`: injectable so a test can drive
    /// deterministic gaps without a real sleep. Production always takes the
    /// default, which is the real monotonic clock this class exists to
    /// measure against — nothing about a live producer's cadence changes.
    private let nowMs: () -> Double

    init(logInterval: Double = 5.0, ringCapacity: Int = 1024, nowMs: @escaping () -> Double = WriteSchedulingProbe.nowMs) {
        self.logInterval = logInterval
        self.nowMs = nowMs
        self.wakeRing = MetricRing(capacity: ringCapacity)
        self.workRing = MetricRing(capacity: ringCapacity)
        self.gapRing = MetricRing(capacity: ringCapacity)
    }

    /// `CLOCK_MONOTONIC_RAW`, in milliseconds. Callers take this reading at
    /// each measurement point (enqueue instant, closure entry/exit,
    /// write-call arrival) themselves — this just reads the clock, so it
    /// stays allocation-free and lock-free on its own.
    static func nowMs() -> Double {
        var ts = timespec()
        clock_gettime(CLOCK_MONOTONIC_RAW, &ts)
        return Double(ts.tv_sec) * 1000 + Double(ts.tv_nsec) / 1_000_000
    }

    /// H1 — wake latency: `startedAtMs` (closure entry) minus
    /// `enqueuedAtMs` (instant just before handoff to the engine thread).
    /// `enqueuedAtMs == 0` is treated as "not yet set" and skipped (guards
    /// against a body that somehow runs before its own enqueue site, which
    /// should never happen but must never corrupt the ring with a bogus
    /// negative/huge value).
    func recordWakeLatency(enqueuedAtMs: Double, startedAtMs: Double) {
        guard enqueuedAtMs > 0 else { return }
        recordLocked(startedAtMs - enqueuedAtMs, into: wakeRing)
    }

    /// In-cycle work time: closure exit minus closure entry.
    func recordInCycleWork(startedAtMs: Double, finishedAtMs: Double) {
        recordLocked(finishedAtMs - startedAtMs, into: workRing)
    }

    /// H2 — inter-arrival gap: time since the previous call to this method.
    /// Called once per `write(streams:pts:)` invocation, at its very top.
    /// Also drives the rate-limited log check, so logging cadence tracks
    /// real write activity rather than a separate timer.
    func recordWriteArrival() {
        let now = self.nowMs()
        lock.lock()
        defer { lock.unlock() }
        if let last = lastWriteArrivalMs {
            gapRing.record(now - last)
        }
        lastWriteArrivalMs = now
        maybeLogLocked(nowMs: now)
    }

    private func recordLocked(_ valueMs: Double, into ring: MetricRing) {
        guard valueMs.isFinite, valueMs >= 0 else { return }
        lock.lock()
        ring.record(valueMs)
        lock.unlock()
    }

    /// A consistent snapshot of all three metric families. Safe and cheap
    /// to call from any thread without RT-thread involvement (T2 polls this
    /// off the RT path every ~5s): the lock is held only long enough to copy
    /// the bounded ring windows out; sorting/percentile computation happens
    /// outside it.
    func snapshot() -> WriteSchedulingSnapshot {
        lock.lock()
        let wakeSamples = wakeRing.snapshotWindow()
        let wakeCount = wakeRing.cumulativeCount
        let workSamples = workRing.snapshotWindow()
        let workCount = workRing.cumulativeCount
        let gapSamples = gapRing.snapshotWindow()
        let gapCount = gapRing.cumulativeCount
        lock.unlock()

        return WriteSchedulingSnapshot(
            wakeLatency: percentileStats(wakeSamples, cumulativeCount: wakeCount),
            inCycleWork: percentileStats(workSamples, cumulativeCount: workCount),
            interArrivalGap: percentileStats(gapSamples, cumulativeCount: gapCount)
        )
    }

    /// Rate-limited log line, at most once per `logInterval` seconds,
    /// emitted via os_log AND stderr — following `WriteLatencyProbe.record`'s
    /// exact style. Called with `lock` already held (from
    /// `recordWriteArrival`); the sort + `String(format:)` work here is the
    /// allocation exemption documented on the type itself.
    private func maybeLogLocked(nowMs: Double) {
        guard let start = windowStartMs else {
            windowStartMs = nowMs
            return
        }
        let elapsedMs = nowMs - start
        guard elapsedMs >= logInterval * 1000 else { return }
        windowStartMs = nowMs

        let wake = percentileStats(wakeRing.snapshotWindow(), cumulativeCount: wakeRing.cumulativeCount)
        let work = percentileStats(workRing.snapshotWindow(), cumulativeCount: workRing.cumulativeCount)
        let gap = percentileStats(gapRing.snapshotWindow(), cumulativeCount: gapRing.cumulativeCount)

        let line = String(
            format: "write-scheduling probe: wake p50/p95/p99/max %.2f/%.2f/%.2f/%.2fms (n=%llu) | "
                + "in-cycle p50/p95/p99/max %.2f/%.2f/%.2f/%.2fms (n=%llu) | "
                + "inter-arrival p50/p95/p99/max %.2f/%.2f/%.2f/%.2fms (n=%llu)",
            wake.p50Ms, wake.p95Ms, wake.p99Ms, wake.maxMs, wake.count,
            work.p50Ms, work.p95Ms, work.p99Ms, work.maxMs, work.count,
            gap.p50Ms, gap.p95Ms, gap.p99Ms, gap.maxMs, gap.count)
        log.notice("\(line, privacy: .public)")
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }
}

// MARK: - Stream level (PLAN-LIVE-DIAGNOSTICS.md C3)

/// Per-stream peak level and consecutive-silence run, recorded on the write
/// path where the S16LE bytes are already being copied for the engine thread —
/// never the capture IOProc. The scan is a max-abs over one buffer (704
/// samples per AirPlay frame) and runs outside the lock; only the merge is
/// locked. Same shape as `WriteCadenceTracker`: a small `@unchecked Sendable`
/// box read by a 5 s poller on a non-RT thread.
final class StreamLevelTracker: @unchecked Sendable {
    /// −60 dBFS in 16-bit sample counts (32768 × 10^(−3) = 32.8): a write whose
    /// loudest sample is at or below this counts as silent.
    static let silenceThreshold: Int32 = 32
    static let floorDBFS: Double = -120

    private struct Stream {
        var windowPeak: Int32 = 0
        var silentRunSamples: Int = 0
        var writes: UInt64 = 0
    }

    private let lock = NSLock()
    private var streams: [UInt32: Stream] = [:]

    /// `bytes` is interleaved S16LE; `channels` turns the sample count into
    /// frames, which `snapshot(sampleRate:)` turns into seconds.
    func record(streamId: UInt32, bytes: UnsafeRawPointer, byteCount: Int, channels: Int) {
        let sampleCount = byteCount / 2
        var peak: Int32 = 0
        var offset = 0
        while offset + 1 < byteCount {
            let s = Int32(bytes.loadUnaligned(fromByteOffset: offset, as: Int16.self))
            let a = s < 0 ? -s : s
            if a > peak { peak = a }
            offset += 2
        }
        let frames = channels > 0 ? sampleCount / channels : sampleCount

        lock.lock()
        defer { lock.unlock() }
        var stream = streams[streamId] ?? Stream()
        stream.writes &+= 1
        if peak > stream.windowPeak { stream.windowPeak = peak }
        stream.silentRunSamples = peak <= Self.silenceThreshold ? stream.silentRunSamples + frames : 0
        streams[streamId] = stream
    }

    /// Reports every stream written since the last call and resets each
    /// window peak; the silence run and write count persist. The tracker never
    /// drops a stream it has seen; the host decides which rows to report.
    func snapshot(sampleRate: Int) -> [StreamLevelSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        let out = streams.keys.sorted().map { id -> StreamLevelSnapshot in
            let s = streams[id]!
            let dbfs = s.windowPeak > 0
                ? 20 * log10(Double(s.windowPeak) / 32768)
                : Self.floorDBFS
            return StreamLevelSnapshot(streamId: id,
                                       peakDBFS: dbfs,
                                       silentSeconds: Double(s.silentRunSamples) / Double(max(sampleRate, 1)),
                                       writes: s.writes)
        }
        for id in streams.keys { streams[id]?.windowPeak = 0 }
        return out
    }
}
