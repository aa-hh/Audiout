import Foundation
import AirPlayEngine

import os

#if canImport(CoreAudio)
import CoreAudio
#endif

#if canImport(AudioToolbox)
import AudioToolbox
import AVFoundation
#endif

/// Owns the IN-PROCESS Core Audio capture pipeline for the native path
/// (T-NB-CAPTURE-1): create a system-audio process tap, read its REAL format,
/// convert each captured buffer to the one PCM format the engine accepts
/// (S16LE / 44100 / 2ch — ``AirPlayEngine/PCMFormat/airplay``), and hand it to
/// ``PCMSink/write(pcm:pts:)`` with a per-buffer presentation timestamp taken
/// straight off the IOProc's `AudioTimeStamp.mHostTime`.
///
/// This is the native capture coordinator: there is no FIFO, no subprocess, no
/// external library rescan and no `pipe_sample_rate` reconcile. Capture runs
/// inside the app process (D2) so the `pts` comes for free from the tap's own
/// clock and there is zero IPC. A subprocess coordinator's suspend-to-pause /
/// zombie-replay machinery has no equivalent here (nothing to re-kick — a
/// session failure is reported by the engine, not a paused file player).
///
/// ## The Phase-0 config-follows-tap invariant, applied
/// The engine is HARDWIRED to S16LE / 44100 / 2ch — there is no engine "quality"
/// setter (``AirPlayEngine/AirPlayEngine/write(pcm:pts:)`` always tags the buffer
/// as `PCMFormat.airplay`, and the vendored `conffile` shim exposes no rate/format
/// knob). So "config-follows-tap" here means: READ the tap's real ASBD (never
/// assume 48k/2ch/Float), then CONVERT that real format down to the engine's fixed
/// format — resampling only when the tap rate genuinely differs from 44100, and
/// matching channel count / interleaving / sample type as the real ASBD dictates.
/// The tap rate tracks the current default output device, so it is read at tap
/// creation and re-read whenever the default output device changes.
///
/// ## Lifecycle (the state machine — see ``State``)
/// ```
///  idle ──start()──▶ creatingTap ──▶ capturing(TapFormat)
///                                          │
///        (default output device changed)   │ recreate tap w/ new format
///                                          ▼
///                                     capturing(TapFormat')
///  capturing ──stop()──▶ stopping ──▶ idle
///  <any> ── tap-creation failure / device loss ──▶ failed(error)
/// ```
///
/// ## Testability
/// Every external dependency is injected behind a protocol — ``SystemAudioTap``
/// (the Core Audio tap: no TCC, no aggregate device in tests), ``PCMSink`` (the
/// engine's `write`, a spy in tests), and ``PCMConverting`` (the format
/// conversion). Unit tests drive the whole machine hermetically: create → push
/// buffers with advancing `mHostTime` → assert converted-and-forwarded →
/// device-change → stop → error surfaced — WITHOUT a real tap or a real engine.
public final class NativeCaptureCoordinator: @unchecked Sendable {

    // MARK: State machine

    /// The coordinator's observable lifecycle state. A UI can render this
    /// directly ("starting capture…", "audio device changed", "capture failed").
    /// Every error path funnels into `.failed`.
    public enum State: Equatable, Sendable {
        /// Not running. `start()` moves out of here; `stop()` returns here.
        case idle
        /// Creating the process tap + aggregate device (may trigger the TCC
        /// system-audio-recording prompt on first ever run).
        case creatingTap
        /// Steady state: the tap is running and buffers are being converted and
        /// forwarded to the engine. Carries the tap's real captured format.
        case capturing(TapFormat)
        /// Tearing the tap + aggregate device down.
        case stopping
        /// A terminal-until-restart error. `start()` from here resets and retries;
        /// `stop()` from here still cleans up and returns to `.idle`.
        case failed(NativeCaptureError)
    }

    // MARK: Injected dependencies

    private let makeTap: @Sendable () -> SystemAudioTap

    /// Resolves the CURRENT default output device id (a cheap
    /// `kAudioHardwarePropertyDefaultOutputDevice` read), or `nil` when it can't
    /// be read. Used by ``recreateTap(cause:)`` to tell a device-IDENTITY change
    /// (new default != the device the old tap was anchored to) from a same-device
    /// rate rebuild, which is the gate for make-before-break (audio-leak-on-device-
    /// switch fix). Injected so the decision is hermetically testable; defaults to
    /// `{ nil }` (always break-before-make — today's behavior) for tests that don't
    /// exercise it, and is wired to `CoreAudioSystemTap.defaultOutputDeviceID()` at
    /// the one production construction site.
    private let resolveDefaultOutputDeviceID: @Sendable () -> AudioObjectID?

    private let sink: PCMSink
    private let makeConverter: @Sendable (TapFormat) -> PCMConverting
    private let muteBehavior: TapMuteBehavior

    /// Bundle ID -> the FULL set of live Core Audio process objects (main +
    /// every child/helper) for the exclusion list (T4/T-LEAK-FIX). A
    /// multi-process browser (Firefox, Chrome) emits audio from a CHILD
    /// process with no bundle id of its own, so resolving to a single pid
    /// (the old shape) named the silent main process and left the real
    /// audio child leaking into the whole-system mix. `AudioProcessResolver`
    /// itself is pure Core Audio + Darwin, but its `bundleIDForPID` closure
    /// is AppKit-only (`NSRunningApplication`), so `AudioutCore` cannot
    /// construct the fully-wired resolver itself (package rule,
    /// `AudioutCore/AGENTS.md`) — mirrors `PerAppCaptureCoordinator`'s
    /// injected resolver exactly. Defaults to a resolver over an empty
    /// enumerator ("nothing resolves"), which reproduces today's
    /// always-empty exclusion list until an AppKit-importing layer supplies
    /// the real one (T6).
    private let processResolver: AudioProcessResolver

    /// T7: the audio I/O workgroup seam. The coordinator owns the LIFECYCLE
    /// (when to join, when to leave, in what order); the seam owns getting each
    /// call onto the thread that may legally perform it.
    ///
    /// Deliberately driven from here rather than from ``NativeBackend``: this
    /// type is the only one that knows when an aggregate device comes into and
    /// goes out of existence, and every one of the join/leave edges is an edge of
    /// THIS state machine (`start` / `stop` / `recreateTap`). `nil` disables the
    /// whole feature (the default for tests that aren't about it).
    private let workgroup: AudioIOWorkgroupJoining?

    /// Test-only opt-out for the W1-T7 Gap 1 process-object-list listener: `false`
    /// skips ever registering the real HAL listener on `start()`, so a hermetic
    /// suite that drives ``handleMembershipChange()``/``handleProcessListChanged()``
    /// directly never touches Core Audio and never has a live listener fire
    /// mid-test. Defaults to `true` — production behavior, unchanged.
    private let installsProcessListListener: Bool

    // MARK: State (confined to `queue`)

    private let queue = DispatchQueue(label: "NativeCaptureCoordinator.state")
    private var _state: State = .idle
    private var tap: SystemAudioTap?
    private var converter: PCMConverting?

    // MARK: The real-time buffer snapshot (T8)

    /// Everything ``handleBuffer(_:)`` needs, frozen into ONE immutable object so
    /// the real-time tap-delivery thread can pick it up with a single reference
    /// read instead of a `queue.sync` (T8 / plan finding F12).
    ///
    /// Immutable by construction: every field is a `let` and the object is never
    /// mutated after `init`. Publishing is therefore a whole-object REFERENCE
    /// SWAP, which is what makes a torn read structurally impossible — the RT
    /// thread can only ever observe a complete, self-consistent set of the four
    /// values, never a half-updated one (the failure mode the plan flags: a
    /// converter pointer read mid-teardown).
    private final class BufferSnapshot {
        let converter: PCMConverting?
        let meteringActive: Bool
        let syncedLocalSink: SyncedLocalPCMSink?
        let syncedLocalBaseResampler: SyncedLocalBaseResampler?
        let btSink: SyncedLocalPCMSink?
        let btBaseResampler: SyncedLocalBaseResampler?
        /// CAST-FANOUT: the Cast fan-out, which takes the converted S16LE
        /// straight (no widen/resample — the Cast server speaks 44.1/16/2).
        let castSink: PCMSink?
        /// CAST-SYNC: the AirPlay pre-delay line (sync architecture brief §2).
        /// `nil` — the value in every snapshot unless
        /// ``setAirPlayPreDelay(ms:)`` ran with a positive delay — IS the
        /// bypass: the engine write below stays the statement it always was.
        let airPlayPreDelay: PCMDelayLine?
        /// The leveled-app intercept (per-app volume for un-redirected apps):
        /// their own captured audio, summed into the program before the Main Out
        /// stage. `nil` — the value until ``setLeveledAppInjector(_:)`` runs —
        /// leaves the delivery path exactly as it was.
        let leveledInjector: LeveledAppInjector?
        let tickInjector: AlignmentTickInjector?
        /// The wizard is driving the feed itself (``startWizardPacerLocked()``).
        /// While this is set, captured buffers are dropped at the top of
        /// ``handleBuffer(_:)`` and the ONLY producer is the pacer — that
        /// single-producer-by-construction shape is the whole point (roadmap
        /// 040 failed as two producers contending for a lock on a cadence).
        let wizardActive: Bool
        /// Which tap generation this snapshot belongs to — bumped once per
        /// committed ``recreateTap(cause:)`` (``tapEpoch``). A buffer carries the
        /// epoch of whatever snapshot it read at the top of ``handleBuffer(_:)``,
        /// which is what lets ``FeedGapTracker`` tell a genuinely post-rebuild
        /// buffer from one that was already in flight when the rebuild claimed.
        let tapEpoch: Int
        let eqPlan: WholeSystemEQPlan
        /// When the current tap's IO block last captured a cycle, read by the
        /// leveled-app fallback clock. Carried here rather than read from `tap`,
        /// which is `queue`-confined.
        let tapCaptureStamp: TapCaptureStamp?

        /// The published value before anything has been started, and the value
        /// every teardown path returns to: no converter, so ``handleBuffer(_:)``
        /// drops the buffer at its first guard.
        static let empty = BufferSnapshot(
            converter: nil, meteringActive: false,
            syncedLocalSink: nil, syncedLocalBaseResampler: nil,
            btSink: nil, btBaseResampler: nil,
            castSink: nil, airPlayPreDelay: nil, leveledInjector: nil,
            tickInjector: nil, wizardActive: false, tapEpoch: 0, eqPlan: .passthrough,
            tapCaptureStamp: nil)

        init(
            converter: PCMConverting?,
            meteringActive: Bool,
            syncedLocalSink: SyncedLocalPCMSink?,
            syncedLocalBaseResampler: SyncedLocalBaseResampler?,
            btSink: SyncedLocalPCMSink?,
            btBaseResampler: SyncedLocalBaseResampler?,
            castSink: PCMSink?,
            airPlayPreDelay: PCMDelayLine?,
            leveledInjector: LeveledAppInjector?,
            tickInjector: AlignmentTickInjector?,
            wizardActive: Bool,
            tapEpoch: Int,
            eqPlan: WholeSystemEQPlan,
            tapCaptureStamp: TapCaptureStamp?
        ) {
            self.converter = converter
            self.meteringActive = meteringActive
            self.syncedLocalSink = syncedLocalSink
            self.syncedLocalBaseResampler = syncedLocalBaseResampler
            self.btSink = btSink
            self.btBaseResampler = btBaseResampler
            self.castSink = castSink
            self.airPlayPreDelay = airPlayPreDelay
            self.leveledInjector = leveledInjector
            self.tickInjector = tickInjector
            self.wizardActive = wizardActive
            self.tapEpoch = tapEpoch
            self.eqPlan = eqPlan
            self.tapCaptureStamp = tapCaptureStamp
        }
    }

    /// The tap generation counter stamped onto every published ``BufferSnapshot``.
    /// Queue-confined, and bumped in exactly ONE place: ``recreateTap(cause:)``'s
    /// commit block, alongside the converter republish. See ``FeedGapTracker``.
    private var tapEpoch = 0

    /// Guards ONLY the `_bufferSnapshot` reference. Every holder does one load
    /// or one store of it and nothing else: build a new snapshot before taking
    /// the lock, read into a local and release before using it. NEVER held
    /// across a Core Audio / HAL / converter call, and never held while waiting
    /// on `queue`.
    ///
    /// An unfair lock, not an `NSLock`: while a thread waits on it, the kernel
    /// raises the holder to the waiter's priority, so the delivery thread
    /// waiting here cannot be parked behind a low-priority holder that got
    /// descheduled. That, plus every hold being one load or store, is what
    /// lets ``handleBuffer(_:)`` wait for it instead of dropping the buffer.
    /// An unfair lock must be unlocked by the thread that locked it, and traps
    /// if that thread locks it again.
    private let snapshotLock = OSAllocatedUnfairLock()

    /// The currently published snapshot. Written only via
    /// ``publishBufferSnapshot()`` (always while holding `queue`, so the
    /// published value is consistent with the queue-confined state it mirrors);
    /// read only by ``handleBuffer(_:)``.
    private var _bufferSnapshot: BufferSnapshot = .empty

    /// STABILITY(C6): set when a rebuild trigger that reaches
    /// `recreateTap(cause:)` — a default-output-device change
    /// (`handleDeviceChange()`) — arrives while we're already mid-rebuild
    /// (`.creatingTap`), so it isn't silently dropped. The in-flight
    /// `recreateTap()` replays a fresh rebuild once it lands back in
    /// `.capturing`, coalescing however many were dropped into one retry.
    /// An exclusion change arriving at `updateRouting(...)` or a sink setter
    /// during `.creatingTap` is not coalesced: the
    /// `rebuildIfExclusionObjectsChanged()` call after the commit applies it.
    /// Confined to `queue`, which is also ``TapRebuildCoalescer``'s lock
    /// contract. See dev/notes/stability-audit-2026-07-18.md §C6.
    ///
    /// Single-sourced with `PerAppCaptureCoordinator.Slot.rebuildCoalescer` —
    /// the mechanism used to be written out twice (architecture review
    /// 2026-07-26, defect A).
    private var rebuildCoalescer = TapRebuildCoalescer()

    /// Whether RMS should be computed and handed to `onLevel` (T-GATE). `false`
    /// until ``setMeteringActive(_:)`` first flips it on — the popover isn't shown
    /// yet at coordinator construction, so there's nobody to render a meter for.
    /// Confined to `queue`, same as every other piece of state here.
    private var meteringActive = false

    /// The live union of routed-away (`.device` destination) and
    /// user-excluded bundle IDs, as last computed by
    /// ``updateRouting(appRoutes:excludedBundleIDs:)``. Confined to `queue`.
    /// Applied to the NEXT tap creation (initial `start()`, a device-change
    /// recreate, or an exclusion-change recreate) — never mutates a tap
    /// that's already running without going through a recreate.
    private var currentExcludedBundleIDs: Set<String> = []

    /// T-FANOUT: the delayed local sink to ALSO feed (the "play everywhere" second
    /// consumer), and the pid of the process that RENDERS its output — our own
    /// process, since the sink is an in-process `AVAudioEngine`. Both queue-confined
    /// and set together via ``setSyncedLocalSink(_:renderProcessPID:)``.
    ///
    /// `syncedLocalRenderPID` is resolved to its process object and unioned into
    /// every tap's exclusion set (``resolveExcludedProcessObjectIDs()``) so the
    /// whole-system tap never re-captures the
    /// sink's own delayed output as an echo (plan risk R2 / brief §8). Because the
    /// tap is `.mutedWhenTapped`, excluding our process ALSO keeps that delayed
    /// output audible while the raw system mix stays muted — exactly the intent.
    /// Both `nil` = play-everywhere off: no fan-out and no self-exclude, i.e.
    /// today's behavior.
    private var syncedLocalSink: SyncedLocalPCMSink?
    private var syncedLocalRenderPID: pid_t?

    /// T3 (Part B) base-rate converter for the fan-out: resamples the 44.1 kHz
    /// airplay feed UP to the sink's device-native `renderSampleRate` ONCE before
    /// the ring, so the sink's engine runs at the output device's own rate and
    /// opening it never renegotiates 48↔44.1 kHz (the dropout root cause). Held
    /// here (not in ``fanOutToSyncedLocal``, which is stateless/static) because a
    /// streaming resampler must carry its filter state across delivery buffers —
    /// a fresh one per buffer would click at every boundary. Queue-confined:
    /// created/cleared under `queue` alongside `syncedLocalSink` in
    /// ``setSyncedLocalSink(_:renderProcessPID:)``, republished into the
    /// real-time ``BufferSnapshot`` at the same moment (T8) and read from there
    /// by ``handleBuffer(_:)``, then run only on the single tap-delivery thread.
    /// Deliberately NOT a ``FractionalResampler`` — that stays the sink's ppm
    /// DRIFT corrector at ratio ≈ 1; base conversion is a distinct step here.
    private var syncedLocalBaseResampler: SyncedLocalBaseResampler?

    /// BT-FANOUT: the Bluetooth sink manager to ALSO feed (the third consumer of
    /// the same converted PCM+pts), the pid of the process that renders the BT
    /// sinks' output, and its base-rate converter — the exact trio the
    /// synced-local fan-out keeps above, one slot per consumer. All
    /// queue-confined and set together via ``setBTSink(_:renderProcessPID:)``.
    private var btSink: SyncedLocalPCMSink?
    private var btRenderPID: pid_t?
    private var btBaseResampler: SyncedLocalBaseResampler?

    /// CAST-FANOUT: the Cast output manager's fan-out to ALSO feed (the fourth
    /// consumer of the same converted PCM), and the pid of the process that
    /// renders it. No resampler slot: a Cast receiver is fed the S16LE
    /// 44.1 kHz stream verbatim over HTTP. Queue-confined, set together via
    /// ``setCastSink(_:renderProcessPID:)``.
    private var castSink: PCMSink?
    private var castRenderPID: pid_t?

    /// CAST-SYNC: the AirPlay pre-delay line, held here so a delay CHANGE keeps
    /// the ring (and its buffered history) instead of restarting the fill.
    /// Queue-confined, set only via ``setAirPlayPreDelay(ms:)``; `nil` whenever
    /// the delay is 0, which is what makes the no-Cast bypass structural rather
    /// than a flag.
    private var airPlayPreDelay: PCMDelayLine?

    /// The leveled-app intercept: the per-app taps of apps left un-redirected at
    /// a volume below 100, summed into the converted PCM before the Main Out EQ
    /// and every fan-out, so each consumer renders the same attenuated program.
    /// Queue-confined here (set via ``setLeveledAppInjector(_:)``), consumed only
    /// through the published ``BufferSnapshot``.
    private var leveledInjector: LeveledAppInjector?

    /// The align-by-ear tick source (BT-OFFSET-UI), mixed into the converted
    /// PCM BEFORE the engine write and both fan-outs, so every consumer
    /// renders the same tick through its own delay. Queue-confined here (set
    /// via ``setAlignTick(_:)``), consumed only through the published
    /// ``BufferSnapshot``. A fresh injector per activation restarts the beat
    /// clock and its self-limiting tick budget.
    private var tickInjector: AlignmentTickInjector?
    /// The config the live injector was built with (`nil` = inactive) — the
    /// idempotence key for ``setAlignTick(_:config:)``, so a wizard activation
    /// can replace a manual one and vice versa. Confined to `queue`.
    private var tickConfig: AlignmentTickInjector.Config?

    // MARK: The wizard's own paced feed (absorbs roadmap 040)

    /// The alignment wizard works with the music PAUSED, and a paused Mac
    /// delivers no captured buffers at all — so the wizard drives its own feed
    /// instead of riding one. One timer on this one serial queue is the whole
    /// producer while `.wizard` is engaged; captured buffers are dropped for
    /// the duration (``BufferSnapshot/wizardActive``). Roadmap 040's first
    /// attempt failed because the RT tap thread and a tone thread BOTH produced
    /// and contended for a lock on a cadence; a wholesale mode gate is a
    /// decision, not a missed lock.
    /// `.userInteractive`: this queue IS the audio producer for the run's
    /// duration, so it must not be scheduled behind ordinary work — a late fire
    /// is a late (or catch-up-capped) block of audio.
    private let pacerQueue = DispatchQueue(label: "NativeCaptureCoordinator.wizardPacer",
                                           qos: .userInteractive)
    /// Created/cancelled under `queue`; fires on `pacerQueue`.
    private var pacerTimer: DispatchSourceTimer?
    /// Tests only (``test_setWizardModeWithoutPacerTimer()``): skip creating the
    /// timer so manual pumps are the whole feed. `queue`.
    private var suppressWizardPacerTimer = false
    /// Whether the wizard feed is engaged. Confined to `queue`; mirrored into
    /// the published snapshot for the RT path.
    private var wizardActive = false
    /// Pacer-queue-confined. `0` means "not started yet" — the first fire seeds
    /// it, so the engage delay never leaves a block of frames owed.
    private var pacerStartNanos: Int64 = 0
    private var pacerEmittedFrames = 0
    /// Mic-probe callbacks (roadmap 064) — pacer-queue confined, one-shot,
    /// dropped when the wizard injector is swapped.
    private var micProbeStarted: (() -> Void)?
    private var micProbeFinished: (() -> Void)?
    /// Asked once at arm time for the probe's level step (0, 6 or 12 dB);
    /// nil means 0. Only the Mac's own wizard sets it — its mic is listening.
    private var micProbeLevelStep: (() -> Int)?
    /// Which Bluetooth device UID owns each staged probe window, indexed by
    /// the window number ``AlignmentTickInjector`` reports (0 = target,
    /// 1 = reference); `nil` at an index means no Bluetooth sink owns that
    /// window (a Mac reference hears its lane through the engine fan-out).
    /// Non-empty ONLY for a routed companion run — the Mac's own wizard puts
    /// each lane on its own fan-out and needs no per-device routing.
    /// Pacer-queue confined.
    private var companionProbeWindowUIDs: [String?] = []
    /// A companion run owns this probe, so its completion must NOT hand over
    /// to the by-ear tick grid — the phone decides what happens next.
    /// Pacer-queue confined.
    private var companionProbeActive = false
    /// A prepared companion run's arm gate opened before its probe was
    /// staged, so the probe arms the moment it stages. Pacer-queue confined.
    private var companionGateOpened = false

    /// The engine's fixed feed format, which the pacer synthesizes directly.
    private static let wizardFeedRate = 44_100.0
    private static let wizardFeedChannels = 2

    // MARK: Leveled-app fallback clock

    /// Fires on `leveledClockQueue`; created/cancelled under `queue`.
    private var leveledClockTimer: DispatchSourceTimer?
    private let leveledClockQueue = DispatchQueue(
        label: "NativeCaptureCoordinator.leveledClock", qos: .userInitiated)

    /// Monotonic nanos of the last block the TAP delivered, written on the
    /// real-time delivery thread and read by the fallback clock. Guarded by its
    /// own lock taken with `try()` on the RT side: a missed update just means one
    /// late timestamp, which at worst lets the fallback engage a beat early —
    /// strictly better than parking the audio thread.
    private let leveledClockLock = NSLock()
    private var lastTapDeliveryNanos: Int64 = 0

    /// Where the fallback's own pts timeline started, and how far it has run.
    /// `leveledClockQueue` only. Reset to 0 whenever the tap is producing, so a
    /// fresh idle period always starts its clock from now.
    private var leveledClockStartNanos: Int64 = 0
    private var leveledClockEmittedFrames = 0

    /// How long the tap must be silent before the fallback takes over. Two
    /// ordinary block periods: long enough that normal jitter never triggers it,
    /// short enough that the gap is inaudible as anything but a tiny hitch.
    private static let leveledClockIdleThresholdNanos: Int64 = 24_000_000
    /// How often the fallback checks whether it is needed.
    private static let leveledClockInterval = DispatchTimeInterval.milliseconds(10)
    /// Never synthesize more than a quarter second in one fire — a descheduled
    /// timer must not dump a huge block into the engine.
    private static let leveledClockMaxFramesPerFire = 11_025
    /// First fire sits this far after the snapshot publish, bounding the engage
    /// handoff: the only overlap left is one RT callback already in flight, and
    /// the wizard's re-anchor (`NativeBackend.setBTWizardTickActive`) voids its
    /// effect anyway.
    private static let wizardPacerEngageDelay: DispatchTimeInterval = .milliseconds(200)
    private static let wizardPacerInterval: DispatchTimeInterval = .milliseconds(20)
    /// ~93 ms at 44.1 kHz — a ceiling on one fire's catch-up after a stall.
    private static let wizardPacerMaxFramesPerFire = 4_096

    /// The tone stages this coordinator applies to each delivered buffer: the
    /// Main Out stage (before every fan-out, so the local Mac and Bluetooth
    /// inherit it) plus one AirPlay write per stream in the plan. Queue-confined here
    /// (set via ``setEQPlan(_:)``), consumed only through the published
    /// ``BufferSnapshot``. ``WholeSystemEQPlan/passthrough`` — the default — is
    /// the ONLY shape that stays byte-identical, and it is exactly the legacy
    /// single stream-0 write.
    private var eqPlan: WholeSystemEQPlan = .passthrough
    /// The last `eq_plan_applied` summary written, so a scrub that hands the
    /// same plan shape over every frame logs once. Queue-confined.
    private var lastEQPlanLogSummary: String?

    /// W1-T7 (Gap 1 + Fix 1): the excluded process-OBJECT set the CURRENT live tap
    /// was last built/recreated against — the compare-before-rebuild key for the
    /// two exclusion-refresh entry points that can fire WITHOUT a bundle-ID-union
    /// change: ``refreshExcludedProcessSet(forRelaunchedBundleID:)`` (an excluded
    /// app relaunched) and ``handleMembershipChange()`` (an excluded app spawned or
    /// dropped an audio child mid-session). Because ``resolveExcludedProcessObjectIDs()``
    /// only yields objects for processes that currently HAVE a Core Audio object, an
    /// excluded app going silent→audible on the SAME pid moves this set — so the
    /// object-level compare also catches the "excluded app becomes audible" leak a
    /// bundle-ID-only compare misses. Recorded ONLY on a SUCCESSFUL `.capturing`
    /// commit (initial `start()` or a `recreateTap()`); a failed rebuild never
    /// advances it, so it can't suppress a later needed rebuild. Confined to `queue`.
    private var lastExcludedObjects: Set<AudioObjectID> = []

    // MARK: Live-membership diffing on the exclusion side (W1-T7, Gap 1)
    //
    // Closes the mid-session leak `updateRouting`/`refreshExcludedProcessSet` both
    // miss: an ALREADY-excluded app (a routed-away or user-excluded browser) spawns
    // a new audio child WITHOUT relaunching — that child was never in the exclusion
    // list, so its audio leaks into the whole-system mix until some unrelated rebuild
    // trigger. A system-wide process-object-list listener fires once per process
    // connecting/disconnecting (browsers churn it as tabs open/close), so
    // notifications are DEBOUNCED onto a dedicated serial queue and only the last one
    // in a burst runs the diff; the diff COMPARES-BEFORE-REBUILD against
    // `lastExcludedObjects` so an unchanged resolved object set does ZERO Core Audio
    // work (the CPU-storm loop-breaker). A genuine change recreates the tap as a
    // benign `.exclusionChange` (device/clock unchanged → no AirPlay session reset).

    #if canImport(AudioToolbox)
    /// System-wide "a process's audio object appeared/disappeared" listener.
    /// Registered ONCE, lazily, on the first `start()` and removed in `deinit`
    /// — paired add/remove, no leak (same structural discipline as
    /// ``PerAppCaptureCoordinator``'s resume listener). Touched only on ``queue``.
    private var processListBlock: AudioObjectPropertyListenerBlock?

    /// The one address the block is registered on. A `let` so add and remove
    /// can never drift apart.
    private static let processObjectListAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyProcessObjectList,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    #endif

    /// Dedicated DEBOUNCED serial queue owning the membership-diff timer.
    /// DISTINCT from ``queue`` on purpose: `handleMembershipChange` reaches into
    /// the state via `queue.sync`, which would deadlock if it were itself
    /// running on `queue`. Mirrors ``PerAppCaptureCoordinator``'s `membershipQueue`.
    private let membershipQueue = DispatchQueue(label: "NativeCaptureCoordinator.membership")
    /// The pending coalesced diff. Confined to ``membershipQueue``. Cancelled and
    /// replaced by each new notification inside the debounce window, so a rapid
    /// spawn/kill/spawn burst collapses to a single diff pass.
    private var membershipDiffWork: DispatchWorkItem?
    /// How long to wait for process-list churn to settle before diffing.
    /// Injectable so tests can shrink it; production default coalesces a burst
    /// of tab open/close notifications into one rebuild.
    private let membershipDebounceInterval: DispatchTimeInterval

    /// Fired on every state transition so a UI (or a test) can observe the
    /// lifecycle. Called on the coordinator's internal queue.
    public var onStateChange: (@Sendable (State) -> Void)?

    /// Fired when the tap was rebuilt specifically because the tapped OUTPUT
    /// DEVICE changed or renegotiated its nominal sample rate
    /// (``handleDeviceChange()``) — the ONLY rebuild that leaves the AirPlay RTP
    /// timeline desynced from its receivers and therefore needs a whole-system
    /// session reset (``NativeBackend`` wires this to
    /// `resetAirPlaySessionForWholeSystem`).
    ///
    /// Deliberately NOT fired for a rebuild caused by an exclusion-set change
    /// (``updateRouting(appRoutes:excludedBundleIDs:)`` /
    /// ``setSyncedLocalSink(_:renderProcessPID:)``) — UNLESS that rebuild is observed
    /// to have re-anchored the clock anyway (the device or nominal rate the new tap
    /// came up on differs from the outgoing tap's), which the cause alone cannot
    /// report: the default output device can move in the window where neither the old
    /// nor the new tap holds a listener. Those are otherwise benign,
    /// backend-initiated parts of NORMAL connect/route setup — in particular,
    /// attaching the synced-local sink adds its render pid to the exclusion set,
    /// which recreates the tap on EVERY Mac+AirPlay connect. The output device and
    /// its clock are unchanged across such a rebuild, so the receivers' timeline
    /// stays intact; firing a session reset there re-established the RTP session
    /// (a full removeOutput→addOutput) on every connect — "connects fast, then a
    /// long silence before audio comes out." Distinguishing the cause (only a
    /// device/rate rebuild resets) is what keeps first-connect latency at the
    /// pre-T2 baseline without reintroducing the dropout the reset was added for.
    /// Called on the coordinator's internal queue, like ``onStateChange``.
    public var onDeviceRateRebuild: (@Sendable () -> Void)?

    /// Fired once per converted buffer with the buffer's peak/RMS level in
    /// 0.0...1.0, so a caller (``NativeBackend``) can plumb it straight into
    /// `BackendEvent.level` without recomputing it. Called from every caller of
    /// `deliver`: the consumer thread of the tap's ``TapDeliveryRing`` (one per
    /// tap, serial within a tap), the wizard pacer's `pacerQueue` and the
    /// leveled-app fallback clock's `leveledClockQueue` — keep the handler
    /// cheap and lock-light. (Metering is
    /// upstream of the engine per playback-meter-research.md: it's a property of
    /// the captured audio, identical for every fanned-out device.)
    public var onLevel: (@Sendable (_ rms: Float) -> Void)?

    /// The current state (thread-safe snapshot).
    public var state: State { queue.sync { _state } }

    // MARK: Init

    /// Production initializer: wires the real Core Audio process tap, the engine
    /// as the PCM sink, and the AVAudioConverter-backed format converter.
    ///
    /// - Parameters:
    ///   - engine: the ``AirPlayEngine`` to feed. `write(pcm:pts:)` is the only
    ///     method used (nonisolated, fire-and-forget), so the sink is the engine
    ///     itself via ``AirPlayEngine`` conforming to ``PCMSink``.
    ///   - processResolver: bundle ID -> the full set of live Core Audio
    ///     process objects, for the live exclusion list (T4 — apps
    ///     individually routed elsewhere, or user-excluded via Settings,
    ///     must not double up into the system-wide mix). Defaults to a
    ///     resolver that always resolves to the empty set (today's
    ///     behavior: an always-empty exclusion list) until an
    ///     AppKit-importing layer wires the real one (T6).
    ///   - name: a short label used for the private tap/aggregate device name.
    ///   - muteBehavior: `.mutedWhenTapped` (default) silences local playback
    ///     while capturing — matching the native-path intent (audio goes to the
    ///     receivers, not the built-in speakers). `.unmuted` mirrors it locally.
    #if canImport(AudioToolbox)
    public convenience init(
        engine: AirPlayEngine,
        processResolver: AudioProcessResolver = AudioProcessResolver(enumerator: EmptyAudioProcessEnumerator()),
        name: String = "Audiout",
        muteBehavior: TapMuteBehavior = .mutedWhenTapped
    ) {
        self.init(
            makeTap: {
                if #available(macOS 14.2, *) {
                    return CoreAudioSystemTap(name: name)
                } else {
                    return UnavailableSystemTap()
                }
            },
            sink: EngineSink(engine: engine),
            makeConverter: { format in AVFormatConverter(from: format) },
            // Make-before-break identity gate (audio-leak-on-device-switch fix): a
            // single default-output-device read. Pre-14.2 has no live capture, so
            // nil (-> break-before-make) is correct there.
            //
            // A1: resolved THROUGH `EffectiveCaptureDevice`, because it is compared
            // against `tappedOutputDeviceID`, which `createAggregate` pins to the
            // RESOLVED device. Comparing a raw read against a resolved pin would
            // read "different device" on every rebuild while our public aggregate is
            // the default output — forcing make-before-break onto same-device
            // rate-only rebuilds, the exact case the comment below says must stay
            // break-before-make (two aggregates on one physical device mid-rate-
            // renegotiation).
            resolveDefaultOutputDeviceID: {
                if #available(macOS 14.2, *) {
                    guard let raw = try? CoreAudioSystemTap.defaultOutputDeviceID() else { return nil }
                    return EffectiveCaptureDevice.resolve(
                        default: raw,
                        uidOf: { try? CoreAudioSystemTap.readDeviceUID($0) },
                        mainSubDeviceOf: CoreAudioSystemTap.aggregateMainSubDeviceID)
                }
                return nil
            },
            processResolver: processResolver,
            muteBehavior: muteBehavior,
            // T7: the same engine, as the workgroup target. Wired here (the one
            // production construction site, via `makeBackend`) rather than
            // through `NativeBackend`, since the engine is already in hand and
            // every join/leave edge belongs to this coordinator's state machine.
            workgroup: EngineIOWorkgroup(engine: engine)
        )
    }
    #endif

    /// Injectable designated initializer (internal — tests pass fakes for all
    /// three seams so the state machine runs without a real tap or engine).
    /// `processResolver` defaults to a real ``AudioProcessResolver`` (its own
    /// production init), matching this initializer's other real-by-default
    /// seams (`AVFormatConverter` etc. are supplied by the convenience init,
    /// not here — but `processResolver`'s default is safe to share between
    /// both inits since, unlike `makeTap`/`sink`, it touches no Core Audio
    /// TCC-gated capture API, only a plain process-list/tree read).
    init(
        makeTap: @escaping @Sendable () -> SystemAudioTap,
        sink: PCMSink,
        makeConverter: @escaping @Sendable (TapFormat) -> PCMConverting,
        resolveDefaultOutputDeviceID: @escaping @Sendable () -> AudioObjectID? = { nil },
        processResolver: AudioProcessResolver = AudioProcessResolver(enumerator: EmptyAudioProcessEnumerator()),
        muteBehavior: TapMuteBehavior = .mutedWhenTapped,
        workgroup: AudioIOWorkgroupJoining? = nil,
        membershipDebounceInterval: DispatchTimeInterval = .milliseconds(300),
        installsProcessListListener: Bool = true
    ) {
        self.makeTap = makeTap
        self.resolveDefaultOutputDeviceID = resolveDefaultOutputDeviceID
        self.sink = sink
        self.makeConverter = makeConverter
        self.processResolver = processResolver
        self.muteBehavior = muteBehavior
        self.workgroup = workgroup
        self.membershipDebounceInterval = membershipDebounceInterval
        self.installsProcessListListener = installsProcessListListener
    }

    /// Tears down the process-object-list listener installed by the first
    /// `start()` (W1-T7, Gap 1). Symmetric removal — the block captures `self`
    /// weakly, so a block mid-flight holds a strong reference and `deinit` cannot
    /// run concurrently with one (same argument ``PerAppCaptureCoordinator.deinit``
    /// makes). The tap itself is torn down by its own `deinit` backstop. Does NOT
    /// additionally drop workgroup membership here — `stop()` already does that
    /// on every path this coordinator's owner is expected to use, and deinit
    /// running ahead of a `stop()` call is a pre-existing gap in the T7 workgroup
    /// feature, not something this merge should silently paper over.
    deinit {
        #if canImport(AudioToolbox)
        removeProcessListListenerLocked()
        membershipQueue.sync { membershipDiffWork?.cancel(); membershipDiffWork = nil }
        #endif
    }

    // MARK: Public lifecycle (idempotent)

    /// Start capture: create the tap, read its real format, register the delivery
    /// callback + the default-output-device-change callback, and start the IOProc.
    /// Idempotent: `start()` while already creating/capturing is a no-op. `start()`
    /// from `.failed` resets and retries.
    ///
    /// Structured as claim-under-lock / create-off-lock / commit-under-lock — the
    /// same shape `recreateTap()` uses — so the blocking `createAndStart` HAL call
    /// never runs while holding `queue` (which would head-of-line block the `state`
    /// getter and a concurrent `stop()`; since T8 it no longer blocks `handleBuffer`,
    /// which never takes `queue` at all — but the rule stands). A `stop()`
    /// racing in during the off-lock create must WIN: the commit re-checks the state
    /// and, if `stop()` already moved us out of `.creatingTap`, discards the
    /// just-created tap (torn down OUTSIDE the lock, since its IO callback also takes
    /// `queue`).
    public func start() {
        // Claim: only proceed from idle/failed; move to .creatingTap and snapshot
        // the exclusion pids (queue-confined) under a SHORT lock.
        let claim: (
            proceed: Bool, excludedProcessObjectIDs: Set<AudioObjectID>, inputs: ExclusionInputs?
        ) = queue.sync {
            #if canImport(AudioToolbox)
            // First start of this coordinator's life arms the system-wide
            // process-object-list listener (idempotent) — the signal that drives
            // live exclusion-membership diffing (W1-T7, Gap 1). Doing it here, not
            // in `init`, keeps a coordinator that never starts from touching the HAL.
            installProcessListListenerLocked()
            #endif
            // The fallback clock lives exactly as long as the tap does: it exists
            // to cover the tap's silent windows, so it must be armed before the
            // first buffer and gone before teardown.
            startLeveledClockLocked()
            switch _state {
            case .idle, .failed:
                self.transition(to: .creatingTap)
                return (true, resolveExcludedProcessObjectIDs(), exclusionInputsLocked())
            default:
                return (false, [], nil) // already in flight — idempotent
            }
        }
        guard claim.proceed else { return }

        // Wire callbacks BEFORE creating the tap so no early buffer is dropped.
        let newTap = makeTap()
        newTap.onBuffer = { [weak self] buffer in self?.handleBuffer(buffer) }
        newTap.onDefaultDeviceChanged = { [weak self] in self?.handleDeviceChange() }

        do {
            // Blocking HAL work OUTSIDE the lock.
            let format = try newTap.createAndStart(
                muteBehavior: muteBehavior, excludedProcessObjectIDs: claim.excludedProcessObjectIDs)
            try Self.validate(format)
            let (orphan, inputsMoved): (SystemAudioTap?, Bool) = queue.sync {
                // A stop() may have raced in while we were creating: don't clobber an
                // idle/stopping state with a fresh capturing one — stop() wins.
                guard case .creatingTap = _state else {
                    return (newTap, false) // orphan; tear down OUTSIDE the lock
                }
                self.tap = newTap
                self.converter = makeConverter(format)
                self.publishBufferSnapshot()
                self.lastExcludedObjects = claim.excludedProcessObjectIDs // W1-T7 compare-before-rebuild baseline
                self.transition(to: .capturing(format))
                return (nil, claim.inputs != exclusionInputsLocked())
            }
            orphan?.teardown()
            // T7 EDGE 1 — join the engine thread to the AGGREGATE's I/O workgroup,
            // now that the aggregate exists and we have actually committed to
            // `.capturing`. Skipped when `orphan != nil`: a racing `stop()` won, the
            // tap we just built is being destroyed, and joining a workgroup we are
            // about to tear down would only have to be unwound again. Fired OFF the
            // state lock, like every other handler call in this file.
            if orphan == nil, let id = newTap.workgroupDeviceID {
                workgroup?.join(deviceID: id)
            }
            // A stored exclusion input that changed during the create is applied here.
            if orphan == nil && inputsMoved {
                rebuildIfExclusionObjectsChanged()
            }
        } catch {
            // createAndStart may have created the tap/aggregate before failing on a
            // later step; tear it down so we don't leak a system-wide process tap.
            newTap.teardown()
            let mapped: NativeCaptureError = (error as? NativeCaptureError)
                ?? .tapCreationFailed(reason: String(describing: error))
            queue.sync {
                // Only surface the failure if we still own the start (a racing stop()
                // that already reset us to idle/stopping wins).
                guard case .creatingTap = _state else { return }
                self.tap = nil
                self.converter = nil
                self.publishBufferSnapshot()
                self.transition(to: .failed(mapped))
            }
        }
    }

    /// Stop capture: tear the tap + aggregate device down. Idempotent: `stop()`
    /// from `.idle` is a no-op.
    public func stop() {
        let toTearDown: SystemAudioTap? = queue.sync {
            stopLeveledClockLocked()
            leveledClockLock.lock()
            lastTapDeliveryNanos = 0
            leveledClockLock.unlock()
            switch _state {
            case .idle:
                return nil
            default:
                let t = self.tap
                self.transition(to: .stopping)
                return t
            }
        }
        // T7: drop the workgroup membership BEFORE the aggregate that published it
        // is destroyed, so the leave is never issued against an object the HAL has
        // already reclaimed. (The shim holds its own +1 on the workgroup, so a late
        // leave would still be memory-safe — but "leave while the thing is alive"
        // is the order the API is specified in, and it costs nothing to keep.)
        // Unconditional: `leave()` is idempotent, so a `stop()` from a state that
        // never joined is a no-op.
        if toTearDown != nil { workgroup?.leave() }
        // Tear down OUTSIDE the state lock (teardown may block on Core Audio).
        toTearDown?.teardown()
        queue.sync {
            // Disengage the wizard feed the same way a mode change does: cancel,
            // drain, THEN publish. Its mode is dropped along with the pacer —
            // leaving `wizardActive` set with no producer would silently gate
            // every captured buffer after the next `start()`.
            if self.wizardActive {
                self.stopWizardPacerLocked()
                self.tickConfig = nil
                self.tickInjector = nil
            }
            self.tap = nil
            self.converter = nil
            self.publishBufferSnapshot()
            // A stop's silence is deliberate: never let it masquerade as a
            // rebuild hole that some later `start()` fills in. A full reset, not
            // just a disarm — this coordinator outlives the session, and a
            // surviving `lastEndPts` would make the NEXT session's first rebuild
            // measure its hole from the previous session's last buffer
            // (``FeedGapTracker/reset()``). Safe here and not at the claim in
            // `recreateTap`: `teardown()` above already blocked until in-flight IO
            // quiesced, so no delivery thread can be mid-`noteDelivered`.
            self.feedGap.reset()
            self.transition(to: .idle)
        }
    }

    /// Gate RMS computation/emission on or off (T-GATE). Independent of
    /// `start()`/`stop()`: this is the popover-visibility gate, not the capture
    /// gate — the tap may be running (a real AP2 output is selected) while
    /// metering stays off (the popover is closed), and vice versa is harmless
    /// (metering active with the tap idle just means nothing fires yet).
    public func setMeteringActive(_ active: Bool) {
        queue.async {
            self.meteringActive = active
            self.publishBufferSnapshot()
        }
    }

    /// Recompute the live exclusion set for the system-mix tap (T4): every
    /// routed-away bundle ID — `appRoutes` entries whose destination is
    /// `.device(id:)` — UNION every user-excluded bundle ID (Settings ›
    /// Audio's separate opt-out list; composed here rather than merged into
    /// either controller, so the two stores stay independent per
    /// `AppRoutingController`'s own doc comment). Apps left on
    /// `.noRedirect` or `.currentDevice` are NEVER included — they must keep
    /// flowing into the system mix (and into Selected Devices, if active).
    ///
    /// No-op unless the union actually differs from what's currently
    /// applied, so an unrelated call (e.g. re-passing the same routes on an
    /// unrelated tick) never recreates the tap. When it does differ: if a
    /// tap is currently `.capturing`, it's recreated immediately so the new
    /// exclusion list takes effect without waiting for the next device
    /// change; when idle the new set is stored for the next `start()`, and
    /// when a tap is `.creatingTap` it is applied right after the in-flight
    /// create commits.
    ///
    /// A later task (T6) is expected to call this from an AppKit-importing
    /// layer (`NativeBackend`/`AppDelegate`) whenever `AppRoutingController`
    /// or `ExcludedAppsController` mutate.
    public func updateRouting(appRoutes: [AppRoute], excludedBundleIDs: Set<String>) {
        // `isRoutedAway` covers `.device` AND `.group`. Safe against over-
        // exclusion because the caller hands in the EFFECTIVE table, where a
        // route with no speaker left to stream to is already `.noRedirect`.
        let routedAway = Set(appRoutes.filter(\.destination.isRoutedAway).map(\.bundleID))
        let union = routedAway.union(excludedBundleIDs)

        let needsRecreate: Bool = queue.sync {
            guard union != currentExcludedBundleIDs else { return false }
            currentExcludedBundleIDs = union
            let capturing: Bool
            if case .capturing = _state { capturing = true } else { capturing = false }
            // Telemetry (T2): the exclusion-list choke point — the only place
            // the live routed/excluded union actually changes. Cleartext
            // bundle IDs are deliberate (PLAN-TELEMETRY-SYSTEM.md Q6): this is
            // exactly what makes "why did the system tap just rebuild" legible.
            Telemetry.log(.captureWS, "exclusion_changed", [
                "excludedCount": "\(union.count)",
                "excluded": union.sorted().joined(separator: ","),
                "recreate": capturing ? "true" : "false",
            ])
            return capturing
        }
        guard needsRecreate else { return }
        // Exclusion-set change only (routed/excluded apps): the tapped output device
        // and its clock are unchanged, so this rebuild does NOT desync the AirPlay
        // receivers — no whole-system session reset (see `onDeviceRateRebuild`).
        recreateTap(cause: .exclusionChange)
    }

    /// Attach (or detach, with `nil`) the delayed local sink fan-out (T-FANOUT),
    /// and the pid of the process that renders its output. Both move together: a
    /// non-nil `sink` turns the fan-out ON and adds `renderProcessPID` to the
    /// whole-system tap's exclusion set so the sink's own delayed audio is never
    /// re-captured as an echo (R2 / brief §8); `nil` turns both off.
    ///
    /// A pid change here never forces an unconditional tap recreate: the decision
    /// is delegated to ``rebuildIfExclusionObjectsChanged()``'s
    /// compare-before-rebuild, which rebuilds only when the RESOLVED object set
    /// genuinely changed. In production the pid is our OWN process, which the
    /// unconditional self-exclude in
    /// ``resolveExcludedObjectIDsLoggingAttribution(bundleIDs:)`` already applies on
    /// every tap creation — so attaching/detaching the Mac's own sink mid-capture is
    /// rebuild-free, while a genuinely new render process still takes effect
    /// immediately.
    ///
    /// That rebuild-free attach is the fix for the Mac-join receiver slip: the
    /// unconditional recreate this used to do put a ~200 ms hole in the tap feed on
    /// every Mac-into-group toggle, and the sender re-anchors rtptime↔walltime to
    /// samples-sent — so every AirPlay receiver came back permanently late while
    /// already-anchored FIFO sinks ran early (see
    /// `dev/notes/test3-mac-join-desync-diagnosis.md`).
    ///
    /// ``NativeBackend`` calls this when the selection enters/leaves "play
    /// everywhere" mode; it supplies the render-process identity (its own
    /// `getpid()`, since the sink renders in-process).
    public func setSyncedLocalSink(_ sink: SyncedLocalPCMSink?, renderProcessPID: pid_t?) {
        let checkExclusions: Bool = queue.sync {
            self.syncedLocalSink = sink
            // Build the base-rate converter for THIS sink's render rate (read once
            // at sink construction, T3 Part B). A brand-new instance per attach so
            // its streaming filter state starts clean and a rate change between
            // attaches is honored; cleared on detach.
            if let sink {
                self.syncedLocalBaseResampler = SyncedLocalBaseResampler(
                    inputRate: Double(PCMFormat.airplay.sampleRate),
                    outputRate: sink.renderSampleRate,
                    channelCount: PCMFormat.airplay.channels)
            } else {
                self.syncedLocalBaseResampler = nil
            }
            // T8: both fan-out fields moved together above, so republish the RT
            // snapshot HERE — before the early `return false` below, which is
            // taken whenever the exclusion pid is unchanged (detach/re-attach of
            // the same sink) and would otherwise leave the RT path fanning out
            // into the previous sink.
            self.publishBufferSnapshot()
            let newPID: pid_t? = (sink == nil) ? nil : renderProcessPID
            guard newPID != syncedLocalRenderPID else { return false }
            syncedLocalRenderPID = newPID
            if case .capturing = _state { return true }
            return false
        }
        guard checkExclusions else { return }
        rebuildIfExclusionObjectsChanged()
    }

    /// Attach (or detach, with `nil`) the Bluetooth sink-manager fan-out
    /// (BT-FANOUT): the same converted PCM+pts the engine and the synced-local
    /// sink receive is also handed to this sink, whose `enqueue` fans it to
    /// every active per-device BT delay line. `renderProcessPID` is the process
    /// rendering the BT sinks' output (our own pid — they are in-process
    /// `AVAudioEngine`s) and joins the tap's exclusion set exactly like the
    /// synced-local sink's, so delayed BT output is never re-captured as an
    /// echo (plan risk R-echo).
    ///
    /// Exactly as in ``setSyncedLocalSink(_:renderProcessPID:)``, a pid change here
    /// never forces an unconditional tap recreate: in production the pid is our
    /// own process, which the unconditional self-exclude in
    /// ``resolveExcludedObjectIDsLoggingAttribution(bundleIDs:)`` already covers
    /// on every tap creation — so the decision is delegated to
    /// ``rebuildIfExclusionObjectsChanged()``'s compare-before-rebuild, which
    /// rebuilds only when the RESOLVED object set genuinely changed. Attaching
    /// mid-capture with an already-excluded pid is therefore rebuild-free (no
    /// per-BT-toggle tap-rebuild storm), while a genuinely new render process
    /// still takes effect immediately.
    public func setBTSink(_ sink: SyncedLocalPCMSink?, renderProcessPID: pid_t?) {
        let checkExclusions: Bool = queue.sync {
            self.btSink = sink
            // Fresh converter per attach for the same clean-filter-state reason
            // `setSyncedLocalSink` documents; identity (bit-exact passthrough)
            // when the manager renders at the airplay rate.
            if let sink {
                self.btBaseResampler = SyncedLocalBaseResampler(
                    inputRate: Double(PCMFormat.airplay.sampleRate),
                    outputRate: sink.renderSampleRate,
                    channelCount: PCMFormat.airplay.channels)
            } else {
                self.btBaseResampler = nil
            }
            // Republish BEFORE the pid short-circuit below, same T8 discipline
            // as `setSyncedLocalSink`.
            self.publishBufferSnapshot()
            let newPID: pid_t? = (sink == nil) ? nil : renderProcessPID
            guard newPID != btRenderPID else { return false }
            btRenderPID = newPID
            if case .capturing = _state { return true }
            return false
        }
        guard checkExclusions else { return }
        rebuildIfExclusionObjectsChanged()
    }

    /// CAST-FANOUT: attach/detach the Cast output manager's fan-out — the
    /// FOURTH consumer of the same converted PCM. Unlike the synced-local and
    /// BT slots there is no resampler: the Cast HTTP server speaks S16LE
    /// 44.1 kHz stereo, which is exactly what the converter already produces,
    /// so the buffer goes straight in.
    ///
    /// `renderProcessPID` joins the tap's exclusion set exactly like the BT
    /// pid, and for the same reason it never forces an unconditional recreate:
    /// in production it is our own process, already self-excluded on every tap
    /// creation, so ``rebuildIfExclusionObjectsChanged()``'s
    /// compare-before-rebuild finds nothing changed and attaching mid-capture
    /// costs no tap rebuild.
    public func setCastSink(_ sink: PCMSink?, renderProcessPID: pid_t?) {
        let checkExclusions: Bool = queue.sync {
            self.castSink = sink
            // Republish BEFORE the pid short-circuit below, same T8 discipline
            // as `setBTSink`.
            self.publishBufferSnapshot()
            let newPID: pid_t? = (sink == nil) ? nil : renderProcessPID
            guard newPID != castRenderPID else { return false }
            castRenderPID = newPID
            if case .capturing = _state { return true }
            return false
        }
        guard checkExclusions else { return }
        rebuildIfExclusionObjectsChanged()
    }

    /// CAST-SYNC: hold the AirPlay feed back by `ms` before the engine write
    /// (sync architecture brief §2). With a Cast device in the mix the room
    /// delay is seconds, far past the sender's clamped start buffer, so the
    /// only place the extra seconds can come from is a line in FRONT of the
    /// engine — and it must be a line, not a later pts, because the sender uses
    /// the pts to anchor its RTP timeline to the wall clock and an old pts
    /// tells the receiver to schedule nothing.
    ///
    /// **`ms == 0` publishes `nil`, never an empty line.** That is the whole
    /// bypass: with no Cast device selected the snapshot field is absent and
    /// ``deliver(_:pts:snapshot:btPCM:)`` runs the identical `sink.write`
    /// statement it always ran. Allocation happens HERE, on the control queue,
    /// never on the IOProc.
    ///
    /// A change from one positive delay to another keeps the existing line, so
    /// the ring's history survives: growing emits silence for the stretch it
    /// grew by and shrinking skips, which is what
    /// ``PCMDelayLine/setDelayFrames(_:)`` is for.
    public func setAirPlayPreDelay(ms: Int) {
        queue.sync {
            guard ms > 0 else {
                guard self.airPlayPreDelay != nil else { return }
                self.airPlayPreDelay = nil
                self.publishBufferSnapshot()
                return
            }
            let frames = ms &* PCMFormat.airplay.sampleRate / 1000
            if let line = self.airPlayPreDelay {
                line.setDelayFrames(frames)
                return
            }
            let line = PCMDelayLine(capacityFrames: Self.airPlayPreDelayCapacityFrames)
            line.setDelayFrames(frames)
            self.airPlayPreDelay = line
            self.publishBufferSnapshot()
        }
    }

    /// Whether the PUBLISHED snapshot currently carries an AirPlay pre-delay
    /// line — the structural bypass read from the RT side's own slot, not from
    /// the queue-confined field the setter writes.
    var test_publishedAirPlayPreDelayInstalled: Bool {
        snapshotLock.lock()
        let snapshot = _bufferSnapshot
        snapshotLock.unlock()
        return snapshot.airPlayPreDelay != nil
    }

    /// Sized for the brief's `R_max` (9500 ms) minus the smallest start buffer
    /// (300 ms), rounded up to a whole 10 s — the line is allocated once and
    /// resized in place, so it has to hold the deepest delay the room policy
    /// can ever ask for.
    private static let airPlayPreDelayCapacityFrames = 10 * PCMFormat.airplay.sampleRate

    // MARK: Start sequence (on `queue`)

    /// Reject a tap format the converter/aggregate can't safely consume before it
    /// commits to `.capturing`. A non-positive sample rate makes the converter's
    /// resample ratio infinite and its `AVAudioFrameCount` conversion trap; the
    /// real tap's `createTapAndReadFormat` already guards the raw ASBD (incl. NaN,
    /// which can't survive the `Int` narrowing into `TapFormat`), but validating
    /// here also covers an injected/degenerate format and keeps the failure on the
    /// `.failed` state path rather than a crash.
    static func validate(_ format: TapFormat) throws {
        guard format.sampleRate > 0 else {
            throw NativeCaptureError.formatReadFailed(
                reason: "invalid tap sample rate \(format.sampleRate)")
        }
    }

    /// Resolve the live excluded-bundle-ID set to the UNION of every
    /// resolved bundle's FULL Core Audio process-object set (main + every
    /// child/helper) via the injected ``processResolver`` — the fix for the
    /// multi-process leak: a bundle id that resolves to only its silent main
    /// process previously left the real audio-emitting child unexcluded.
    /// Best-effort: a bundle ID with no resolvable process yet (not
    /// launched, or not yet audible) contributes nothing rather than failing
    /// tap creation — the whole-system tap must still succeed even if one
    /// excluded app isn't resolvable yet. MUST be called while holding
    /// `queue` (`currentExcludedBundleIDs` is queue-confined).
    ///
    /// Also unions in the synced local sink's own render process object, by
    /// EXACT pid (``AudioProcessResolver/resolve(pid:)``, no bundle-id
    /// attribution needed since we already know the pid directly) — T-FANOUT
    /// self-exclude (R2): keeps the delayed local sink's own render process out
    /// of the whole-system tap so its output isn't re-captured as an echo, and
    /// (since the tap is `.mutedWhenTapped`) stays audible.
    private func resolveExcludedProcessObjectIDs() -> Set<AudioObjectID> {   // must hold `queue`
        var result = resolveExcludedObjectIDsLoggingAttribution(bundleIDs: currentExcludedBundleIDs)
        if let renderPID = syncedLocalRenderPID {
            result.formUnion(processResolver.resolve(pid: renderPID).map(\.objectID))
        }
        // BT-FANOUT self-exclude: the BT sinks' render process, same contract
        // as the synced-local pid above (and equally redundant-but-harmless
        // whenever it is our own already-self-excluded pid).
        if let renderPID = btRenderPID {
            result.formUnion(processResolver.resolve(pid: renderPID).map(\.objectID))
        }
        // CAST-FANOUT self-exclude: same contract again. In production this is
        // our own already-self-excluded pid, so it is redundant-but-harmless.
        if let renderPID = castRenderPID {
            result.formUnion(processResolver.resolve(pid: renderPID).map(\.objectID))
        }
        return result
    }

    /// The stored inputs ``resolveExcludedProcessObjectIDs()`` resolves from.
    /// A create compares the value read at its claim with the value at its
    /// commit, so only a stored-input change during the create triggers the
    /// post-commit rebuild; process-list churn stays with the debounced path.
    private struct ExclusionInputs: Equatable {
        let bundleIDs: Set<String>
        let syncedLocalPID: pid_t?
        let btPID: pid_t?
        let castPID: pid_t?
    }

    private func exclusionInputsLocked() -> ExclusionInputs {   // must hold `queue`
        ExclusionInputs(
            bundleIDs: currentExcludedBundleIDs, syncedLocalPID: syncedLocalRenderPID,
            btPID: btRenderPID, castPID: castRenderPID)
    }

    /// Shared core of both exclusion-resolve call sites
    /// (``resolveExcludedProcessObjectIDs()`` and ``rebuildIfExclusionObjectsChanged()``'s
    /// off-lock resolve): resolves every bundle id in `bundleIDs` via
    /// ``processResolver/resolveWithAttribution(bundleID:)`` and emits ONE
    /// `Telemetry(.captureWS)` line per call — T2, the diagnosability gap the
    /// 2026-07-26 live catch-all-attribution fix left open. `exclusion_changed`
    /// already logs which bundle ids are excluded (INTENT); this logs which
    /// concrete pids each one actually resolved to and via which of the four
    /// attribution layers, so "app X still leaks" is answerable from the log
    /// alone. A bundle id resolving to ZERO processes is called out under
    /// `zeroBundles` — exactly the Spotify-helper leak signature (an excluded
    /// app whose helper the resolver still couldn't attribute reads as empty,
    /// live, before this the only way to see that was manual `ps` correlation).
    /// Cheap: one resolve per bundle id per call, same cost `resolve(bundleID:)`
    /// already paid — this only adds string formatting, never a second HAL walk.
    private func resolveExcludedObjectIDsLoggingAttribution(bundleIDs: Set<String>) -> Set<AudioObjectID> {
        var result: Set<AudioObjectID> = []
        var resolvedEntries: [String] = []
        var zeroBundles: [String] = []
        for bundleID in bundleIDs.sorted() {
            let attributed = processResolver.resolveWithAttribution(bundleID: bundleID)
            if attributed.isEmpty {
                zeroBundles.append(bundleID)
            } else {
                let byPID = attributed.map { "\($0.process.pid):\($0.layer.rawValue)" }.sorted()
                resolvedEntries.append("\(bundleID)=[\(byPID.joined(separator: ","))]")
            }
            result.formUnion(attributed.map(\.process.objectID))
        }
        // Unconditional SELF-exclude — the echo guard, generalized. Any audio
        // THIS process emits must never be re-captured into the whole-system
        // mix: `LocalPlaybackEngine` renders every `.currentDevice` app's
        // stream from THIS process onto the Mac's own output — the very device
        // this tap is anchored to — so without this, a "play on this Mac"
        // exception echoed straight back into the AirPlay mix the moment a
        // receiver was actually live (found live 2026-07-26: Spotify routed to
        // the Mac's speakers audibly replayed on the selected Sonos; earlier
        // sessions never heard it only because either the attribution leak or
        // a dead PTP clock masked it). The synced-local sink's R2 self-exclude
        // (`syncedLocalRenderPID` — the same `getpid()`) covered only the
        // play-everywhere path; this covers every path and makes that union
        // redundant-but-harmless. Resolved fresh per call, never cached: our
        // process object exists in the HAL list only while we are actually
        // rendering, and the process-list membership diff (W1-T7) re-runs this
        // the moment our render starts, so the tap rebuilds with us excluded.
        let selfProcesses = processResolver.resolve(pid: getpid())
        result.formUnion(selfProcesses.map(\.objectID))
        Telemetry.log(.captureWS, "exclusion_resolved", [
            "resolved": resolvedEntries.joined(separator: ";"),
            "zeroBundles": zeroBundles.joined(separator: ","),
            "self": selfProcesses.map { "\($0.pid)" }.sorted().joined(separator: ","),
        ])
        return result
    }

    // MARK: - Live exclusion-membership diffing (W1-T7, Gap 1 / Fix 1)

    /// Re-check an ALREADY-excluded bundle ID's process set after it may have
    /// relaunched or its per-app capture health changed (W1-T7 Fix 1 / R14). A
    /// relaunch gives the app a fresh pid, so the old resolved process object is
    /// gone and the whole-system tap's exclusion list is stale until it's rebuilt
    /// against the new process set. Cheap to call for a bundle ID that turns out
    /// not to be excluded (the `contains` gate no-ops it) or whose resolved object
    /// set is unchanged (the compare-before-rebuild guard no-ops it). Called by
    /// `NativeBackend.handleAppLaunched` / `handlePerAppCaptureHealthChange`.
    public func refreshExcludedProcessSet(forRelaunchedBundleID bundleID: String) {
        let isExcludedAndCapturing: Bool = queue.sync {
            guard case .capturing = _state else { return false }
            return currentExcludedBundleIDs.contains(bundleID)
        }
        guard isExcludedAndCapturing else { return }
        rebuildIfExclusionObjectsChanged()
    }

    /// The compare-before-rebuild core shared by EVERY exclusion-refresh entry
    /// point — ``refreshExcludedProcessSet(forRelaunchedBundleID:)`` (relaunch /
    /// per-app-health triggers, W1-T7 Fix 1), ``handleMembershipChange()``
    /// (process-list churn, W1-T7 Gap 1), and both sink attaches,
    /// ``setSyncedLocalSink(_:renderProcessPID:)`` and
    /// ``setBTSink(_:renderProcessPID:)`` (a fan-out sink's render pid joined or
    /// left the exclusion set). Re-resolves the live excluded set to the
    /// Core Audio process OBJECTS the tap actually excludes and rebuilds ONLY if
    /// that object set differs from the baseline the live tap was built against
    /// (``lastExcludedObjects``) — so an unchanged set (a duplicate notification,
    /// or churn in an unrelated app) does ZERO Core Audio work (the CPU-storm
    /// loop-breaker), while a genuine change (a new audio child appeared inside an
    /// excluded app, one went away, or an excluded app became audible on the same
    /// pid) rebuilds exactly once. The resolve runs OUTSIDE the lock (it enumerates
    /// the HAL); the decision is re-checked under the lock against the CURRENT
    /// `currentExcludedBundleIDs`/`syncedLocalRenderPID` so a racing
    /// `updateRouting`/`setSyncedLocalSink` isn't clobbered. The baseline advances
    /// only on a successful `recreateTap()` commit, so a failed rebuild can't leave
    /// a stale baseline that suppresses a later one. Recreates as a benign
    /// `.exclusionChange` (device/clock unchanged → no AirPlay session reset).
    private func rebuildIfExclusionObjectsChanged() {
        let snapshot: (bundleIDs: Set<String>, renderPID: pid_t?, btPID: pid_t?, castPID: pid_t?)? = queue.sync {
            guard case .capturing = _state else { return nil }
            return (currentExcludedBundleIDs, syncedLocalRenderPID, btRenderPID, castRenderPID)
        }
        guard let snapshot else { return }

        // Resolve OUTSIDE the lock (enumerates the HAL) — the same off-lock
        // discipline `recreateTap` keeps for its create.
        var newObjects = resolveExcludedObjectIDsLoggingAttribution(bundleIDs: snapshot.bundleIDs)
        if let renderPID = snapshot.renderPID {
            newObjects.formUnion(processResolver.resolve(pid: renderPID).map(\.objectID))
        }
        if let btPID = snapshot.btPID {
            newObjects.formUnion(processResolver.resolve(pid: btPID).map(\.objectID))
        }
        if let castPID = snapshot.castPID {
            newObjects.formUnion(processResolver.resolve(pid: castPID).map(\.objectID))
        }

        let needsRecreate: Bool = queue.sync {
            guard case .capturing = _state else { return false }
            // Inputs unchanged since the snapshot, else a concurrent
            // updateRouting/setSyncedLocalSink/setBTSink already owns the rebuild.
            guard currentExcludedBundleIDs == snapshot.bundleIDs,
                  syncedLocalRenderPID == snapshot.renderPID,
                  btRenderPID == snapshot.btPID,
                  castRenderPID == snapshot.castPID else { return false }
            guard newObjects != lastExcludedObjects else { return false } // COMPARE-BEFORE-REBUILD
            return true
        }
        guard needsRecreate else { return }
        AudioDiag.log("NativeCapture exclusion objects changed (\(lastExcludedObjects.count) -> \(newObjects.count)) — rebuilding")
        Telemetry.log(.captureWS, "exclusion_membership_changed", ["objectCount": "\(newObjects.count)"])
        recreateTap(cause: .exclusionChange)
    }

    #if canImport(AudioToolbox)
    /// Arm the system-wide process-object-list listener (Gap 1). Idempotent — a
    /// no-op once installed. MUST hold ``queue``. The block is dispatched by the
    /// HAL on an INTERNAL thread (`nil` dispatch queue), NOT on ``queue``: the
    /// handler debounces onto ``membershipQueue`` (which then does `queue.sync`),
    /// so running the block on `queue` would risk the same re-entrancy the per-app
    /// coordinator avoids the same way.
    private func installProcessListListenerLocked() {   // must hold `queue`
        guard installsProcessListListener else { return }
        guard processListBlock == nil else { return }
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleProcessListChanged()
        }
        var address = Self.processObjectListAddress
        let err = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, nil, block)
        guard err == noErr else {
            AudioDiag.log("NativeCapture exclusion-membership listener install FAILED (\(err))")
            return
        }
        processListBlock = block
        AudioDiag.log("NativeCapture exclusion-membership listener armed (process-object-list)")
    }

    /// Symmetric removal. MUST hold ``queue`` (or run in `deinit`, where no block
    /// can be concurrently live — see the `deinit` note).
    private func removeProcessListListenerLocked() {
        guard let block = processListBlock else { return }
        var address = Self.processObjectListAddress
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, nil, block)
        processListBlock = nil
    }
    #endif

    /// A process connected to / disconnected from the audio system. Coalesce a
    /// burst of these onto ``membershipQueue`` and diff once settled. Internal
    /// (not `private`) so tests can drive the debounced entry point hermetically —
    /// firing a real `kAudioHardwarePropertyProcessObjectList` notification in CI
    /// isn't possible without live Core Audio churn.
    func handleProcessListChanged() {
        scheduleMembershipDiff()
    }

    /// Coalesce process-list notifications: cancel any pending diff and arm a fresh
    /// one ``membershipDebounceInterval`` out, so a rapid spawn/kill/spawn burst
    /// collapses to a single diff pass. Runs on ``membershipQueue`` (never
    /// ``queue``) so the `queue.sync` inside the diff cannot deadlock.
    private func scheduleMembershipDiff() {
        membershipQueue.async { [weak self] in
            guard let self else { return }
            self.membershipDiffWork?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.handleMembershipChange() }
            self.membershipDiffWork = work
            self.membershipQueue.asyncAfter(deadline: .now() + self.membershipDebounceInterval, execute: work)
        }
    }

    /// Re-resolve the excluded set and, on a genuine change to the process objects
    /// the tap excludes, recreate it — closing the mid-session leak where an
    /// already-excluded app spawns a new audio child WITHOUT relaunching (W1-T7
    /// Gap 1). Internal (not `private`) so tests can drive a diff pass
    /// deterministically without waiting out the real debounce timer.
    func handleMembershipChange() {
        rebuildIfExclusionObjectsChanged()
    }

    // MARK: Buffer delivery (ring consumer thread → convert → engine)

    /// Freeze the four queue-confined fields ``handleBuffer(_:)`` needs into a
    /// fresh immutable ``BufferSnapshot`` and swap it into the published slot
    /// (T8). MUST be called while holding `queue` — it reads queue-confined
    /// state — and must be called from EVERY site that mutates any of those four
    /// fields, so the RT path never runs on a stale set.
    ///
    /// The swap itself is a single reference store under `snapshotLock`, held for
    /// those few instructions only. Callers are all non-real-time
    /// (`start`/`stop`/`recreateTap`/`updateRouting`/`setMeteringActive`/
    /// `setSyncedLocalSink`), so their side of the lock is unconstrained; the
    /// constraint lives entirely on the read side.
    private func publishBufferSnapshot() {   // must hold `queue`
        let snapshot = BufferSnapshot(
            converter: converter,
            meteringActive: meteringActive,
            syncedLocalSink: syncedLocalSink,
            syncedLocalBaseResampler: syncedLocalBaseResampler,
            btSink: btSink,
            btBaseResampler: btBaseResampler,
            castSink: castSink,
            airPlayPreDelay: airPlayPreDelay,
            leveledInjector: leveledInjector,
            tickInjector: tickInjector,
            wizardActive: wizardActive,
            tapEpoch: tapEpoch,
            eqPlan: eqPlan,
            tapCaptureStamp: tap?.captureStamp)
        // Swap rather than assign, so the old snapshot is released after the
        // unlock: its last release can free a converter or a sink, and the
        // delivery thread waits on this lock.
        var previous = snapshot
        snapshotLock.lock()
        swap(&_bufferSnapshot, &previous)
        snapshotLock.unlock()
        withExtendedLifetime(previous) {}
    }

    /// Attach (or detach, with `nil`) the leveled-app intercept. ADDITIVE seam,
    /// the same shape as ``setAlignTickMode(_:)``: it swaps one snapshot field
    /// and touches neither the tap nor the exclusion set. `queue.sync`, so the
    /// very next delivered buffer already carries the leveled apps.
    public func setLeveledAppInjector(_ injector: LeveledAppInjector?) {
        queue.sync {
            self.leveledInjector = injector
            self.publishBufferSnapshot()
        }
    }

    /// Start/stop the align-by-ear tick (BT-OFFSET-UI). ADDITIVE seam only: it
    /// swaps one snapshot field, never touches the tap, the exclusion set, or
    /// the per-app routing state — the fragile parts of this coordinator stay
    /// un-restructured. Idempotent per direction. `queue.sync` like
    /// ``setBTSink(_:renderProcessPID:)``, so the very next delivered buffer
    /// already carries (or has dropped) the tick.
    public func setAlignTick(_ active: Bool) {
        setAlignTickMode(active ? .manual : .off)
    }

    /// Mode-aware twin (W2): the wizard activates with `.wizard` — long tick
    /// budget plus the keep-alive bed's wake preamble, and its OWN paced feed,
    /// so the guided run works with the music paused. Switching mode while
    /// active swaps in a fresh injector (new beat clock + budget), which is also
    /// what keeps the injector's un-locked `cursor` single-consumer across a
    /// producer change; a same-mode call stays a no-op.
    public func setAlignTickMode(_ mode: AlignTickMode) {
        queue.sync {
            let config: AlignmentTickInjector.Config? = switch mode {
            case .off: nil
            case .manual: .manual
            case .wizard: .wizard
            case .companion: .companion
            }
            guard self.tickConfig != config else { return }
            self.tickConfig = config
            self.tickInjector = config.map { AlignmentTickInjector(config: $0) }
            // A staged mic probe belongs to the injector being replaced; its
            // session recovers by timeout, never by a callback from a dead run.
            self.pacerQueue.async { [weak self] in
                self?.micProbeStarted = nil
                self?.micProbeFinished = nil
                self?.micProbeLevelStep = nil
                self?.companionProbeWindowUIDs = []
                self?.companionProbeActive = false
                self?.companionGateOpened = false
            }
            // Leaving `.wizard`: cancel and DRAIN the pacer before the new
            // snapshot goes out, so no in-flight pacer block can be delivered
            // against it — zero producer overlap at the resume boundary.
            if self.wizardActive { self.stopWizardPacerLocked() }
            self.wizardActive = (mode == .wizard)
            self.publishBufferSnapshot()
            if self.wizardActive { self.startWizardPacerLocked() }
        }
    }

    /// Arm the wizard's beat grid: from here on the run is audible. Hops onto
    /// `pacerQueue` because the injector's cursor and epoch are that queue's
    /// alone — the pacer is the single producer for a wizard run, and an arm
    /// from any other thread would be a second toucher of lock-free state.
    /// Inert when no wizard injector is live.
    ///
    /// When a mic probe is staged (roadmap 064), the SAME arm moment starts the
    /// probe INSTEAD, and the tick grid arms automatically the moment the
    /// probe finishes — one gate, two payloads, so the backend's release gate
    /// needs no probe awareness at all.
    ///
    /// `firstTickAfterSeconds` places the first click that far past the arm
    /// instead of one full beat away; see ``AlignmentTickInjector/armTicks(firstTickAfterFrames:)``.
    public func armWizardTicks(firstTickAfterSeconds: TimeInterval?) {
        pacerQueue.async { [weak self] in
            guard let self, let injector = self.currentWizardInjector() else { return }
            if injector.probeStaged, !injector.test_probeArmed {
                injector.armProbe(levelStepDB: self.micProbeLevelStep?() ?? 0)
                let started = self.micProbeStarted
                self.micProbeStarted = nil
                if let started { DispatchQueue.global(qos: .userInitiated).async(execute: started) }
            } else if self.companionProbeActive, !injector.probeStaged {
                // A prepared companion run: no probe yet, and no clicks either.
                // The stage that follows arms its probe at once.
                self.companionGateOpened = true
            } else {
                injector.armTicks(firstTickAfterFrames: firstTickAfterSeconds.map {
                    Int(($0 * injector.sampleRate).rounded())
                })
            }
        }
    }

    /// Stage the one-shot calibration probe on the live wizard injector
    /// (roadmap 064). Call AFTER ``setAlignTickMode(_:)`` has entered `.wizard`.
    /// `levelStepDB` is asked once, when the probe arms, for the level step
    /// the room needs. `onStarted` fires when the arm gate opens and the probe
    /// begins rendering into the feed; `onFinished` when its last frame has
    /// been rendered (air arrival lags by the sinks' pipeline delay). Both
    /// fire off-queue, at most once; a run torn down early fires neither —
    /// callers recover by timeout. A probe that stages after the gate has
    /// already opened starts immediately instead of being dropped, and the
    /// tick grid re-arms after the probe as usual.
    public func stageWizardMicProbe(levelStepDB: @escaping () -> Int,
                                    onStarted: @escaping () -> Void,
                                    onFinished: @escaping () -> Void) {
        pacerQueue.async { [weak self] in
            guard let self, let injector = self.currentWizardInjector() else { return }
            injector.stageProbe()
            self.micProbeLevelStep = levelStepDB
            if injector.test_isArmed {
                // The gate already opened and armed the by-ear ticks before this
                // probe finished staging (cold mic start can take seconds). Undo
                // that arm and start the probe right now instead of dropping
                // it — the completion handoff below (`emitWizardBlock`) arms
                // the tick grid again a clean interval after the probe, exactly
                // as the normal stage-before-arm path does.
                injector.disarmTicks()
                injector.armProbe(levelStepDB: self.micProbeLevelStep?() ?? 0)
                self.micProbeFinished = onFinished
                let started = onStarted
                DispatchQueue.global(qos: .userInitiated).async(execute: started)
                self.queue.async { Telemetry.log(.captureWS, "wizard_probe_late_armed", [:]) }
            } else {
                self.micProbeStarted = onStarted
                self.micProbeFinished = onFinished
            }
        }
    }

    /// Stage the calibration probe for a PHONE-driven run. Same feed, same
    /// arm gate and same callbacks as
    /// ``stageWizardMicProbe(levelStepDB:onStarted:onFinished:)``, with the
    /// differences the companion run needs:
    ///
    /// - `routed` puts both lanes on the Bluetooth fan-out in windows 0 and 1,
    ///   and `targetWindowUID`/`referenceWindowUID` name the Bluetooth sink
    ///   that is to HEAR each one. The fan-out then writes the probe-carrying
    ///   feed into that one sink's delay line and the probe-free feed into
    ///   every other, which is the only way to sequence two Bluetooth
    ///   speakers: gating at the output with gain cannot do it, because each
    ///   sink's delay line is exactly the unknown being measured. Either UID
    ///   may be `nil` — a Mac reference hears its lane through the engine
    ///   fan-out instead.
    /// - Completing the probe does NOT hand over to the by-ear tick grid.
    ///   The feed stays up until the backend's phone run ends, and that run
    ///   decides when the feed comes down.
    /// - The microphone is the phone's, at the listening position, so the
    ///   engine lane plays at full amplitude and at level step 0. Its usual
    ///   scale pays for a Mac speaker inches from the Mac's own mic, which is
    ///   not this run, and the Mac is not listening to the room.
    public func stageCompanionMicProbe(routed: Bool,
                                       referenceOnEngine: Bool,
                                       targetWindowUID: String?,
                                       referenceWindowUID: String?,
                                       onStarted: @escaping () -> Void,
                                       onFinished: @escaping () -> Void) {
        pacerQueue.async { [weak self] in
            guard let self, let injector = self.currentWizardInjector() else { return }
            injector.stageProbe(
                shape: routed ? .routedWindows(referenceOnEngine: referenceOnEngine)
                              : .perFanout,
                engineLaneScale: 1)
            self.companionProbeWindowUIDs = routed ? [targetWindowUID, referenceWindowUID] : []
            self.companionProbeActive = true
            self.micProbeLevelStep = nil
            self.micProbeFinished = onFinished
            if self.companionGateOpened {
                // Prepared, and the gate already opened: start the lanes now.
                injector.armProbe(levelStepDB: 0)
                DispatchQueue.global(qos: .userInitiated).async(execute: onStarted)
            } else {
                self.micProbeStarted = onStarted
            }
        }
    }

    /// Ready a phone-driven run before its probe is staged: the next arm gate
    /// is remembered instead of arming the click grid, so a
    /// ``stageCompanionMicProbe(routed:referenceOnEngine:targetWindowUID:referenceWindowUID:onStarted:onFinished:)``
    /// that follows starts its lanes at once. Call AFTER
    /// ``setAlignTickMode(_:)`` has entered `.wizard`.
    public func prepareCompanionMicProbe() {
        pacerQueue.async { [weak self] in
            self?.companionProbeActive = true
            self?.companionGateOpened = false
        }
    }

    /// Swap the wizard's beat interval mid-run (the estimator's search stage
    /// ticks every 3 s, its blocks stage at 72 BPM). Same pacer-queue
    /// confinement, same reason, as ``armWizardTicks()``.
    public func setWizardTempo(bpm: Double) {
        pacerQueue.async { [weak self] in self?.currentWizardInjector()?.setTempo(bpm: bpm) }
    }

    /// The live wizard injector, or `nil` if the run has ended. `pacerQueue`
    /// only — a plain blocking `lock()` is right here (this is not the RT path,
    /// and dropping the arm would leave the run silent forever).
    private func currentWizardInjector() -> AlignmentTickInjector? {
        snapshotLock.lock()
        let snapshot = _bufferSnapshot
        snapshotLock.unlock()
        guard snapshot.wizardActive else { return nil }
        return snapshot.tickInjector
    }

    /// Start the wizard's paced producer. Must hold `queue`, and must be called
    /// only AFTER the wizard snapshot is published — the timer reads that
    /// snapshot to find its injector.
    private func startWizardPacerLocked() {
        pacerQueue.async { [weak self] in
            self?.pacerStartNanos = 0
            self?.pacerEmittedFrames = 0
        }
        guard !suppressWizardPacerTimer else { return }
        let timer = DispatchSource.makeTimerSource(queue: pacerQueue)
        timer.schedule(
            deadline: .now() + Self.wizardPacerEngageDelay,
            repeating: Self.wizardPacerInterval,
            leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.pumpWizardTickIfDue() }
        timer.resume()
        pacerTimer = timer
    }

    /// Cancel the pacer and drain its queue, so the producer is provably idle
    /// by the time this returns. Must hold `queue`.
    private func stopWizardPacerLocked() {
        pacerTimer?.cancel()
        pacerTimer = nil
        pacerQueue.sync {}
        wizardActive = false
    }

    /// One pacer fire: emit however many frames real time now owes, capped.
    /// `pacerQueue` only.
    private func pumpWizardTickIfDue() {
        let now = Self.monotonicNanos()
        if pacerStartNanos == 0 { pacerStartNanos = now; pacerEmittedFrames = 0 }
        let owed = Int(
            (Double(now &- pacerStartNanos) * Self.wizardFeedRate / 1_000_000_000).rounded())
            - pacerEmittedFrames
        let frames = min(max(owed, 0), Self.wizardPacerMaxFramesPerFire)
        guard frames > 0 else { return }
        emitWizardBlock(frames: frames)
    }

    /// Synthesize one silent block, run the wizard injector over it, and hand it
    /// to the same delivery tail captured buffers use. `pacerQueue` only — that
    /// exclusivity is what lets the injector keep its lock-free cursor.
    private func emitWizardBlock(frames: Int) {
        let snapshot: BufferSnapshot
        snapshotLock.lock()
        snapshot = _bufferSnapshot
        snapshotLock.unlock()
        guard snapshot.wizardActive, let injector = snapshot.tickInjector else { return }

        // TWO variants off ONE cursor advance (live report, 2026-08-22 — "heavy
        // static on the Mac"): the keep-alive bed is there to stop a Bluetooth
        // speaker's amp power-gating between ticks, and on the Mac's own
        // speakers it is nothing but hiss. Same tick, same beat, both ways.
        var pcm = Data(count: frames * Self.wizardFeedChannels * MemoryLayout<Int16>.size)
        var bedded = Data()
        var beddedNoProbe = Data()
        let window = injector.mixWizardVariants(
            into: &pcm, bedded: &bedded, beddedNoProbe: &beddedNoProbe)
        if injector.takeProbeCompletion() {
            // The probe is fully in the feed: start the by-ear grid (a clean
            // interval away) and let the mic session know the tail is coming.
            // A COMPANION run skips the handover — the phone decides what
            // follows a measurement, and ticking on unasked would put a
            // metronome in the room while it is still thinking.
            if !companionProbeActive { injector.armTicks() }
            let finished = micProbeFinished
            micProbeFinished = nil
            if let finished { DispatchQueue.global(qos: .userInitiated).async(execute: finished) }
        }
        // Which Bluetooth sink, if any, is to hear the probe in THIS block.
        let sweepOwnerUID = window.flatMap { index -> String? in
            companionProbeWindowUIDs.indices.contains(index)
                ? companionProbeWindowUIDs[index] : nil
        }
        // Host clock only, never a device clock (the standing rule), on the same
        // CLOCK_MONOTONIC timeline `CapturedBuffer.pts` rides.
        let ptsNanos = pacerStartNanos
            &+ Int64((Double(pacerEmittedFrames) / Self.wizardFeedRate * 1_000_000_000).rounded())
        pacerEmittedFrames += frames
        deliver(pcm, pts: timespec(tv_sec: Int(ptsNanos / 1_000_000_000),
                                   tv_nsec: Int(ptsNanos % 1_000_000_000)),
                snapshot: snapshot, btPCM: bedded,
                btSweepFreePCM: beddedNoProbe.isEmpty ? nil : beddedNoProbe,
                btSweepOwnerUID: sweepOwnerUID)
    }

    private static func monotonicNanos() -> Int64 {
        var ts = Darwin.timespec()
        clock_gettime(CLOCK_MONOTONIC, &ts)
        return Int64(ts.tv_sec) &* 1_000_000_000 &+ Int64(ts.tv_nsec)
    }

    /// Test seam: engage `.wizard` with the pacer timer suppressed, leaving
    /// ``test_pumpWizardTick(frames:)`` the ONLY producer — otherwise the live
    /// timer starts emitting as soon as wall time overtakes the pumped frames,
    /// and a stalled machine slips an extra block into a pumped-block count.
    /// Stays suppressed for this coordinator's lifetime; production engages
    /// through ``setAlignTickMode(_:)`` and always runs the timer.
    func test_setWizardModeWithoutPacerTimer() {
        queue.sync { self.suppressWizardPacerTimer = true }
        setAlignTickMode(.wizard)
    }

    /// Deterministic seam: generate and deliver exactly one pacer block, on the
    /// pacer queue, without waiting for the timer.
    func test_pumpWizardTick(frames: Int) {
        pacerQueue.sync {
            if pacerStartNanos == 0 { pacerStartNanos = Self.monotonicNanos() }
            emitWizardBlock(frames: frames)
        }
    }

    /// Test seam: run `body` with the buffer-snapshot lock held, so a buffer
    /// delivered on ANOTHER thread meanwhile finds it busy and waits. `body`
    /// must not deliver a buffer itself: the unfair lock traps when the
    /// thread holding it locks it again. The only holder that does more than
    /// one load or store, and it exists only in tests.
    func test_withSnapshotLockHeld(_ body: () -> Void) {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        body()
    }

    /// How many buffers have found the snapshot lock busy and waited for it.
    var test_snapshotWaits: Int { captureHealth.snapshotWaits.pointee }

    /// Swap in the tone stages the delivery path applies (per-device + Main Out
    /// EQ). ADDITIVE seam, same shape as ``setAlignTickMode(_:)``: it swaps one
    /// snapshot field and touches neither the tap, the exclusion set, nor the
    /// per-app routing state. `queue.sync`, so the very next delivered buffer
    /// already carries the new plan.
    ///
    /// The processors inside `plan` are built (or retargeted) off-thread — an
    /// `EQProcessor` carries mutable filter state driven by the delivery thread
    /// alone, so a value change reaches a live one only through its own mailbox,
    /// which the delivery thread itself picks up.
    public func setEQPlan(_ plan: WholeSystemEQPlan) {
        let summary = "\(plan.isPassthrough) \(plan.main == nil) \(plan.telemetryStreamSummary)"
        let changed: Bool = queue.sync {
            self.eqPlan = plan
            self.publishBufferSnapshot()
            defer { self.lastEQPlanLogSummary = summary }
            return self.lastEQPlanLogSummary != summary
        }
        // What the delivery path will actually use, in the same shape as the
        // backend's `eq_plan` line: a plan that is shaped where it is built and
        // flat (or passthrough) here separates a backend fault from a delivery
        // one on two adjacent lines (ticket 04). Logged on CHANGE only — a
        // scrub republishes the plan per frame — and off the delivery thread,
        // which must never call `Telemetry.log` at all.
        if changed {
            Telemetry.log(.captureWS, "eq_plan_applied", [
                "passthrough": plan.isPassthrough ? "true" : "false",
                "main": plan.main == nil ? "off" : "on",
                "streams": plan.telemetryStreamSummary,
            ])
        }
    }

    /// Convert one captured buffer to the engine's fixed S16LE/44100/2ch format
    /// and forward it with a `pts` derived from the buffer's own `mHostTime`.
    /// Runs on the tap's delivery thread (in production, the consumer thread of
    /// the tap's ``TapDeliveryRing``, outside Core Audio's IO cycle).
    /// Allocation beyond the converter's own scratch is avoided on this path
    /// where practical.
    private func handleBuffer(_ buffer: CapturedBuffer) {
        let callStartNanos = Self.monotonicNanos()
        defer { captureHealth.noteHandleDuration(Self.monotonicNanos() &- callStartNanos) }
        captureHealth.noteRing(depth: buffer.ringMaxDepth, ioBlockNanos: buffer.maxIoBlockNanos,
                               wired: buffer.ringWired)
        // This is the tap's delivery thread: never take `queue` here, because
        // `start`/`stop`/`recreateTap`/`updateRouting` hold it while they do
        // slow work. See the policy at `startIOProc`'s IOProc block.
        //
        // What this path needs from the queue-confined state is published as
        // ONE immutable ``BufferSnapshot`` (see ``publishBufferSnapshot()``),
        // and `snapshotLock` guards only the reference to it. The whole object
        // is swapped, so a read sees the previous complete set or the next
        // one, never a converter from one and a sink from the other.
        //
        // Waiting for the lock is safe: every holder does one load or store
        // and nothing else, and the unfair lock raises a lower-priority holder
        // to this thread's priority while this thread waits, so the wait lasts
        // about as long as that one load or store.
        //
        // This path used to give up on a busy lock and return, throwing the
        // captured buffer away on the belief that a busy lock was vanishingly
        // rare. It was not: the leveled-app fallback timer took the same lock
        // every 10 ms, and a live capture on 2026-11-27 lost three 11.6 ms
        // cycles this way in ten minutes, each one heard as a tick on every
        // speaker at once. A busy lock is now counted in `snapshotWaits` (on
        // the `capture_health` and `tap_feed_gap` lines) and waited out.
        let snapshot: BufferSnapshot
        if snapshotLock.lockIfAvailable() {
            snapshot = _bufferSnapshot
            snapshotLock.unlock()
        } else {
            captureHealth.snapshotWaits.pointee &+= 1
            snapshotLock.lock()
            snapshot = _bufferSnapshot
            snapshotLock.unlock()
        }
        // The wizard drives the feed itself for the duration of a run, so the
        // captured content is deliberately delivered to NOBODY — `.wizard`
        // already replaces the program, and a wholesale gate here is what makes
        // the pacer the single producer.
        guard !snapshot.wizardActive else { return }
        guard let converter = snapshot.converter else { return }

        // The converter's own lock is the bounded, single-caller kind point 4
        // of the policy allows to be taken with `lock()`.
        var stageStart = Self.monotonicNanos()
        let converted = converter.convertToAirPlayPCM(buffer)
        // Sampled AFTER the convert attempt and BEFORE the failure early-out,
        // so a converter dropping every buffer still surfaces its counters
        // (throttled + delta-gated inside — see `sampleConversionFailuresIfDue`).
        converter.sampleConversionFailuresIfDue()
        captureHealth.noteStage(.convert, since: &stageStart)
        guard var pcm = converted, !pcm.isEmpty else { return }

        let health = captureHealth
        let io = buffer.ioCounters
        if io.callbacks < health.lastSeenCallbacks { health.restartForNewTap() }
        health.lastSeenCallbacks = io.callbacks

        // Leveled apps (per-app volume for un-redirected apps): each one's own
        // captured audio, already scaled by its slider, summed back into the
        // program HERE — before the Main Out EQ and therefore before every
        // fan-out, so the AirPlay streams, the synced-local sink, the BT sinks
        // and Cast all carry the identical attenuated mix. Deliberately BEFORE
        // the EQ, unlike the tick below: a leveled app is program material and
        // must be shaped by the user's tone. S16LE stereo == 4 bytes per frame.
        if let leveledInjector = snapshot.leveledInjector {
            stageStart = Self.monotonicNanos()
            leveledInjector.mix(into: &pcm, frameCount: pcm.count / 4)
            health.noteStage(.mix, since: &stageStart)
        }

        // Timed as one stage with the tick below: both run between the
        // leveled mix and the delivery.
        stageStart = Self.monotonicNanos()

        // Main Out EQ: the whole mix's own tone stage, applied BEFORE the tick
        // and before every fan-out, so the AirPlay streams, the synced-local
        // sink, the BT sinks and the meter all see the same shaped program.
        // `nil` (the default) is the byte-identical path — a flat EQ never
        // reaches an `EQProcessor`, because widen/requantize is not bit-exact.
        let plan = snapshot.eqPlan
        if let main = plan.main {
            main.process(&pcm)
        }

        // Align-by-ear tick (BT-OFFSET-UI): mixed in HERE — after conversion,
        // before the engine write and BOTH fan-outs — so the AirPlay engine,
        // the synced-local sink, and every BT sink all render the identical
        // tick through their own delays (that sameness is what makes nudging
        // the trim until the flam collapses a truthful alignment). It sits
        // AFTER the Main Out EQ deliberately: the tick is a measuring tool, not
        // program material, so it must not be coloured by the user's tone.
        if let tickInjector = snapshot.tickInjector {
            tickInjector.mix(into: &pcm)
        }
        health.noteStage(.eq, since: &stageStart)

        // First buffer after a tap rebuild: measure the hole the rebuild left in
        // the feed, and patch it before this buffer goes downstream (see
        // ``FeedGapTracker``). Nothing ever delivered (lastEndPts == 0) means
        // there is no baseline to measure from — the initial `start()`.
        if let gap = feedGap.consume(deliveredEpoch: snapshot.tapEpoch), gap.lastEndPtsNanos != 0 {
            let gapNanos = SyncTiming.monotonicNanos(buffer.pts) - gap.lastEndPtsNanos
            let cause = gap.cause
            // ALWAYS logged, fill or no fill — an over-cap or negative gap is the
            // most interesting line in the trail. Never inline: `Telemetry.log`
            // formats on the caller's thread under a lock and must not run on the
            // delivery thread (`Telemetry.swift`), so hand it to `queue`.
            queue.async {
                Telemetry.log(.captureWS, "tap_feed_gap", [
                    "cause": cause == .deviceOrRateChange ? "deviceOrRateChange" : "exclusionChange",
                    "gapMs": String(format: "%.1f", Double(gapNanos) / 1_000_000),
                ])
            }
            if gapNanos > 0, gapNanos <= Self.maxFeedGapFillNanos {
                fillFeedGap(nanos: gapNanos, from: gap.lastEndPtsNanos, snapshot: snapshot)
            }
        } else {
            // No rebuild, and still a hole: the IOProc itself loses a cycle now
            // and then (live diagnosis 2026-09-14: about one per 40 s with a
            // third Bluetooth link on the radio, one per hour the day before).
            // Nothing downstream notices on its own, because every sink is fed
            // by sample count. `BTSyncedSink` reads a pts only for its first
            // buffer, and the sender anchors packet time to samples too, so one
            // lost cycle plays all later audio 11.6 ms early on every speaker at
            // once: `write_cadence_drift`'s `netDriftTotalSeconds` climbs by that
            // much with no overrun to explain it, and five of them put the
            // arrival 55-66 ms early. Measuring every buffer against the last one
            // delivered, not just the first after a rebuild, keeps the sample
            // count honest against wall time.
            let lastEnd = feedGap.lastDeliveredEndPtsNanos
            let gapNanos = SyncTiming.monotonicNanos(buffer.pts) &- lastEnd
            // A lost cycle costs a whole block. Anything smaller is the
            // converter's own per-block rounding and clock jitter, which averages
            // out to nothing; filling only the positive half of it would itself
            // add silence that was never missing. Anything bigger than the cap is
            // a pause or an idle tap (both taps sleep until an app plays), where
            // the audio really did stop and padding would push the next real
            // block late.
            let blockFrames = pcm.count / (PCMFormat.airplay.channels * MemoryLayout<Int16>.size)
            let blockNanos = Int64(Double(blockFrames) * 1_000_000_000 / Double(PCMFormat.airplay.sampleRate))
            if lastEnd != 0, gapNanos >= blockNanos / 2, gapNanos <= Self.maxDroppedCycleFillNanos {
                // Logged only when it fills, unlike the rebuild arm above: an
                // unfilled hole here is the tap waking from idle, which happens
                // every time the music stops and says nothing worth a line.
                //
                // Reading the extra fields: `sampleStepFrames` is measured
                // between buffers that reached this point, so a step of two
                // cycles (1024 frames at 512 a cycle) with zero early returns
                // means Core Audio skipped the cycle; `ioOverloads` and
                // `maxHandleMs` above the cycle length say why. The same step
                // with an early return counted means our code dropped the
                // buffer. `snapshotWaits` counts buffers that waited for the
                // snapshot lock; they were delivered, so they never explain a
                // step. Counts are since the previous line of this kind (or
                // since start); `hostGapMs` is this buffer's pts against the
                // end of the previous captured buffer, ignoring fills.
                let sampleStep: Double? = buffer.sampleTime.flatMap { now in
                    health.lastSampleTime.map { now - $0 }
                }
                let hostGapNanos: Int64? = health.lastCapturedEndPtsNanos == 0
                    ? nil : SyncTiming.monotonicNanos(buffer.pts) &- health.lastCapturedEndPtsNanos
                let delta = io.since(health.gapBaseline)
                let waits = health.snapshotWaits.pointee
                let waitDelta = waits &- health.gapSnapshotWaitBase
                let maxHandleNanos = health.maxHandleNanosForGap.pointee
                let stageMaxima = health.takeStageMaxima(forGap: true)
                health.gapBaseline = io
                health.gapSnapshotWaitBase = waits
                health.maxHandleNanosForGap.pointee = 0
                queue.async {
                    Telemetry.log(.captureWS, "tap_feed_gap", CaptureHealthTracker.withStageFields(stageMaxima, [
                        "cause": "dropped_cycle",
                        "gapMs": String(format: "%.1f", Double(gapNanos) / 1_000_000),
                        "sampleStepFrames": sampleStep.map {
                            $0 == $0.rounded() ? String(format: "%.0f", $0) : String(format: "%.1f", $0)
                        } ?? "na",
                        "hostGapMs": hostGapNanos.map {
                            String(format: "%.1f", Double($0) / 1_000_000)
                        } ?? "na",
                        "snapshotWaits": "\(waitDelta)",
                        "emptyBufferListReturns": "\(delta.emptyBufferListReturns)",
                        "emptyInterleavedReturns": "\(delta.emptyInterleavedReturns)",
                        "emptyPlanarReturns": "\(delta.emptyPlanarReturns)",
                        "ioOverloads": "\(delta.overloads)",
                        "ringOverflows": "\(delta.ringOverflows)",
                        "maxHandleMs": String(format: "%.2f", Double(maxHandleNanos) / 1_000_000),
                    ]))
                }
                fillFeedGap(nanos: gapNanos, from: lastEnd, snapshot: snapshot)
            }
        }

        // Tell the fallback clock the tap is alive. While this or the tap's
        // capture stamp keeps updating, the fallback stays parked and this
        // remains the only producer.
        if leveledClockLock.try() {
            lastTapDeliveryNanos = Self.monotonicNanos()
            leveledClockLock.unlock()
        }

        let capturedFrames = pcm.count / (PCMFormat.airplay.channels * MemoryLayout<Int16>.size)
        health.lastSampleTime = buffer.sampleTime
        health.lastCapturedEndPtsNanos = SyncTiming.monotonicNanos(buffer.pts)
            &+ Int64((Double(capturedFrames) * 1_000_000_000 / Double(PCMFormat.airplay.sampleRate)).rounded())
        emitCaptureHealthIfDue(io: io, nowNanos: callStartNanos)

        deliver(pcm, pts: buffer.pts, snapshot: snapshot, timed: true)
    }

    /// Delivery thread only. Every 5 s of delivered buffers, one
    /// `capture_health` line with the counts for that interval. Handed to
    /// `queue` because `Telemetry.log` must not run on the delivery thread.
    private func emitCaptureHealthIfDue(io: TapIOCounters, nowNanos: Int64) {
        let health = captureHealth
        guard health.healthStartNanos != 0 else {
            health.healthStartNanos = nowNanos
            return
        }
        let intervalNanos = nowNanos &- health.healthStartNanos
        guard intervalNanos >= Self.captureHealthIntervalNanos else { return }
        let delta = io.since(health.healthBaseline)
        let waits = health.snapshotWaits.pointee
        let waitDelta = waits &- health.healthSnapshotWaitBase
        let maxHandleNanos = health.maxHandleNanosForHealth.pointee
        let maxIoBlockNanos = health.maxIoBlockNanosForHealth.pointee
        let ringMaxDepth = health.ringMaxDepthForHealth.pointee
        let ringWired = health.ringWired.pointee
        let stageMaxima = health.takeStageMaxima(forGap: false)
        health.healthStartNanos = nowNanos
        health.healthBaseline = io
        health.healthSnapshotWaitBase = waits
        health.maxHandleNanosForHealth.pointee = 0
        health.maxIoBlockNanosForHealth.pointee = 0
        health.ringMaxDepthForHealth.pointee = 0
        queue.async {
            Telemetry.log(.captureWS, "capture_health", CaptureHealthTracker.withStageFields(stageMaxima, [
                "callbacks": "\(delta.callbacks)",
                "maxHandleMs": String(format: "%.2f", Double(maxHandleNanos) / 1_000_000),
                "maxIoBlockMs": String(format: "%.2f", Double(maxIoBlockNanos) / 1_000_000),
                "ringOverflows": "\(delta.ringOverflows)",
                "ringOversize": "\(delta.ringOversize)",
                "ringMaxDepth": "\(ringMaxDepth)",
                "ringWired": ringWired ? "1" : "0",
                "snapshotWaits": "\(waitDelta)",
                "emptyBufferListReturns": "\(delta.emptyBufferListReturns)",
                "emptyInterleavedReturns": "\(delta.emptyInterleavedReturns)",
                "emptyPlanarReturns": "\(delta.emptyPlanarReturns)",
                "sampleStepAnomalies": "\(delta.sampleStepAnomalies)",
                "ioOverloads": "\(delta.overloads)",
                "intervalMs": String(format: "%.0f", Double(intervalNanos) / 1_000_000),
            ]))
        }
    }

    // MARK: - Leveled-app fallback clock
    //
    // A leveled app is muted at its own output and excluded from the whole-system
    // tap; its audio is meant to re-enter through `LeveledAppInjector` inside
    // `handleBuffer` above. That works only while the tap is producing blocks to
    // add to. When a leveled app is the ONLY thing making sound, excluding it
    // leaves the tap with nothing to capture, Core Audio stops calling us, and
    // the app's audio piles into the injector's ring and is thrown away — the
    // app goes silent everywhere (live diagnosis 2026-08-29: the tap sat in
    // `capturing` while `leveled_health` reported `mix_calls: 0` against a ring
    // pinned at capacity).
    //
    // So the program feed gets its own clock. While the tap is idle AND a leveled
    // app has audio waiting, this synthesizes the silent block the tap would have
    // produced and runs the identical injector → EQ → tick → deliver chain over
    // it. The tap remains the producer whenever it is producing; this only fills
    // the hole its own exclusion creates. "Producing" means Core Audio captured
    // a cycle or the delivery thread delivered one within the idle threshold:
    // the tap's ``TapCaptureStamp`` covers a delivery thread that stalls behind
    // the ring while capture continues, which would otherwise read as idle and
    // start a second feed.

    /// Start the fallback clock. Must hold `queue`.
    private func startLeveledClockLocked() {
        guard leveledClockTimer == nil else { return }
        leveledClockQueue.async { [weak self] in
            self?.leveledClockStartNanos = 0
            self?.leveledClockEmittedFrames = 0
        }
        let timer = DispatchSource.makeTimerSource(queue: leveledClockQueue)
        timer.schedule(deadline: .now() + Self.leveledClockInterval,
                       repeating: Self.leveledClockInterval,
                       leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.pumpLeveledFallbackIfDue() }
        timer.resume()
        leveledClockTimer = timer
    }

    /// Cancel the fallback clock and drain its queue, so it is provably idle by
    /// the time this returns. Must hold `queue`.
    private func stopLeveledClockLocked() {
        leveledClockTimer?.cancel()
        leveledClockTimer = nil
        leveledClockQueue.sync {}
    }

    /// One fallback fire. `leveledClockQueue` only.
    private func pumpLeveledFallbackIfDue() {
        let snapshot: BufferSnapshot
        snapshotLock.lock()
        snapshot = _bufferSnapshot
        snapshotLock.unlock()

        // The wizard replaces the program wholesale and drives its own pacer, so
        // it owns the feed for the duration of a run.
        guard !snapshot.wizardActive,
              let injector = snapshot.leveledInjector,
              snapshot.converter != nil,
              injector.hasPendingAudio
        else {
            leveledClockStartNanos = 0
            return
        }

        let now = Self.monotonicNanos()
        leveledClockLock.lock()
        let lastDelivery = lastTapDeliveryNanos
        leveledClockLock.unlock()
        // The later of the last delivery and the last capture. While the
        // delivery thread keeps up they are within a cycle of each other; when
        // it falls behind, Core Audio is still capturing and every cycle it
        // captured will be delivered, so the tap is still the producer.
        let lastProduced = max(lastDelivery, snapshot.tapCaptureStamp?.nanos ?? 0)

        // The tap is producing: it is the only producer, and a fresh idle period
        // must start its clock from scratch rather than owing frames for the
        // whole time the tap was healthy.
        guard lastProduced == 0 || now &- lastProduced > Self.leveledClockIdleThresholdNanos else {
            leveledClockStartNanos = 0
            return
        }

        if leveledClockStartNanos == 0 {
            leveledClockStartNanos = now
            leveledClockEmittedFrames = 0
        }
        let owed = Int((Double(now &- leveledClockStartNanos)
            * Self.wizardFeedRate / 1_000_000_000).rounded()) - leveledClockEmittedFrames
        let frames = min(max(owed, 0), Self.leveledClockMaxFramesPerFire)
        guard frames > 0 else { return }

        // The silent carrier the tap would have handed us, then the SAME chain
        // `handleBuffer` runs: leveled audio in before the Main Out tone stage
        // (it is program material), the align tick after it (it is not).
        var pcm = Data(count: frames * Self.wizardFeedChannels * MemoryLayout<Int16>.size)
        injector.mix(into: &pcm, frameCount: frames)
        if let main = snapshot.eqPlan.main { main.process(&pcm) }
        if let tickInjector = snapshot.tickInjector { tickInjector.mix(into: &pcm) }

        let ptsNanos = leveledClockStartNanos
            &+ Int64((Double(leveledClockEmittedFrames) / Self.wizardFeedRate * 1_000_000_000)
                .rounded())
        leveledClockEmittedFrames += frames
        deliver(pcm, pts: timespec(tv_sec: Int(ptsNanos / 1_000_000_000),
                                   tv_nsec: Int(ptsNanos % 1_000_000_000)),
                snapshot: snapshot)
    }

    /// The delivery tail every producer shares — the engine write, both
    /// fan-outs, and the metering emission. Captured buffers reach it through
    /// ``handleBuffer(_:)``; the wizard's paced blocks reach it through
    /// ``emitWizardBlock(frames:)``, so both land on exactly the same consumers.
    ///
    /// `btPCM` is the ONE deliberate divergence between consumers, and it exists
    /// for one caller: the wizard pacer hands the Bluetooth fan-out the same
    /// block with the keep-alive bed added, while the engine and the Mac's own
    /// fan-out get it tick-only. `nil` — every other caller — means one feed for
    /// everybody, which is the rule the align tick depends on.
    ///
    /// `btSweepFreePCM`/`btSweepOwnerUID` narrow that divergence one step
    /// further, for a phone-driven sync-calibration run whose sweeps are
    /// sequenced across two Bluetooth speakers: the named device's delay line
    /// takes `btPCM` (the block carrying the sweep), every other Bluetooth
    /// device's takes `btSweepFreePCM`. Both `nil` — every run that is not
    /// that one — leaves the fan-out the single write it has always been.
    ///
    /// `timed` is true only for calls made inside ``handleBuffer(_:)`` (its
    /// own block and any padding before it), so the per-stage maxima on the
    /// `capture_health` and `tap_feed_gap` lines describe the tap's delivery
    /// thread and nothing the pacer or the fallback clock did.
    private func deliver(_ pcm: Data, pts: timespec, snapshot: BufferSnapshot,
                         btPCM: Data? = nil,
                         btSweepFreePCM: Data? = nil,
                         btSweepOwnerUID: String? = nil,
                         timed: Bool = false) {
        let health = captureHealth
        var stageStart: Int64 = timed ? Self.monotonicNanos() : 0

        // CAST-SYNC: with a Cast device in the mix the engine is fed audio from
        // `D` seconds ago under the LIVE pts — one block out per block in, same
        // frame count, so the sender sees the identical (byteCount, pts)
        // sequence and only the samples are older. `airPlayPreDelay` is nil
        // unless ``setAirPlayPreDelay(ms:)`` ran with a positive delay, so with
        // no Cast device selected `enginePCM` IS `pcm` and the writes below are
        // the statements they always were. The line wraps ONLY the engine
        // write — the local, BT and Cast fan-outs below stay on the live `pcm`.
        // Exists only for Cast, so it is timed as Cast work.
        let enginePCM: Data
        if let preDelay = snapshot.airPlayPreDelay {
            enginePCM = preDelay.exchange(pcm)
            if timed { health.noteStage(.cast, since: &stageStart) }
        } else {
            enginePCM = pcm
        }

        // pts straight off the producer's capture clock (mHostTime → timespec).
        // EQ off is the LITERAL legacy line: one flag test on an already-loaded
        // struct, then the exact single stream-0 write this path always did.
        let plan = snapshot.eqPlan
        if plan.isPassthrough {
            sink.write(pcm: enginePCM, pts: pts)
        } else {
            // Per-device EQ diverges only here, per AirPlay stream: each entry
            // filters its OWN copy of the shared program, and all of them go out
            // in ONE batched call so they stay phase-aligned.
            var entries: [(pcm: Data, streamId: UInt32)] = []
            entries.reserveCapacity(plan.streams.count)
            for stream in plan.streams {
                guard let processor = stream.processor else {
                    entries.append((pcm: enginePCM, streamId: stream.streamID))
                    continue
                }
                var shaped = enginePCM
                processor.process(&shaped)
                entries.append((pcm: shaped, streamId: stream.streamID))
            }
            // The per-speaker copies are tone work, timed with the Main Out EQ.
            if timed { health.noteStage(.eq, since: &stageStart) }
            sink.write(streams: entries, pts: pts)
        }
        if timed { health.noteStage(.engineWrite, since: &stageStart) }

        // T-FANOUT: fan the SAME converted PCM (and its pts) to the delayed local
        // sink — ONE capture, two consumers. Widened to interleaved Float32 and
        // base-resampled from 44.1 kHz UP to the sink's device-native render rate
        // (T3 Part B) so the sink's engine runs at the output device's own rate.
        // Gated exactly like metering below: a nil sink (play-everywhere off), or
        // no base resampler, means no fan-out. The sink's own scheduling holds it
        // phase-aligned with AirPlay; its render process is self-excluded from this
        // tap (``resolveExcludedProcessObjectIDs()``) so this fanned-out audio
        // can't loop back as an echo.
        if let syncedSink = snapshot.syncedLocalSink,
           let baseResampler = snapshot.syncedLocalBaseResampler {
            Self.fanOutToSyncedLocal(pcm, pts: pts, into: syncedSink, resampler: baseResampler)
            if timed { health.noteStage(.localSink, since: &stageStart) }
        }

        // BT-FANOUT: the third consumer of the identical converted PCM+pts —
        // the Bluetooth sink manager, whose `enqueue` fans one block to every
        // active per-device delay line. Same widen/base-resample helper, its
        // own resampler instance (streaming filter state is per-consumer).
        // Gated exactly like the synced-local fan-out above; the BT sinks'
        // render process is excluded from this tap
        // (``resolveExcludedProcessObjectIDs()``) so their delayed output
        // can't loop back as an echo.
        // Reference retention (roadmap 085 ticket 01): the Bluetooth-bound
        // variant of this block, kept for passive-drift correlation. While
        // nothing has armed the ring this is one atomic word read and a
        // return — no lock, so a reader's copy can never stall delivery.
        // Timed with the Bluetooth fan-out it serves.
        if timed { stageStart = Self.monotonicNanos() }
        referenceRing.append(btPCM ?? pcm, pts: pts)

        if let btSink = snapshot.btSink, let btResampler = snapshot.btBaseResampler {
            if let btSweepFreePCM, btResampler.isIdentity {
                Self.fanOutSplitToBT(sweep: btPCM ?? pcm, sweepFree: btSweepFreePCM,
                                     pts: pts, into: btSink, ownerUID: btSweepOwnerUID)
            } else {
                // razor: the split needs BOTH variants base-resampled, and one
                // streaming resampler cannot carry two independent feeds
                // without corrupting its own filter state. The Bluetooth sink
                // manager renders at the airplay rate in production
                // (`makeBackend`'s factory takes `BTSyncedSink`'s 44.1 kHz
                // default), so identity is the real path and this arm is the
                // honest fallback: one feed for everybody, which measures the
                // two sweeps together instead of per speaker. Upgrade path if
                // a non-44.1 kHz manager ever ships: a second
                // `SyncedLocalBaseResampler` for the sweep-free variant.
                Self.fanOutToSyncedLocal(btPCM ?? pcm, pts: pts, into: btSink, resampler: btResampler)
            }
        }
        if timed { health.noteStage(.bluetooth, since: &stageStart) }

        // CAST-FANOUT: the fourth consumer of the identical converted PCM+pts.
        // No widen/base-resample step — a Cast receiver is fed the S16LE
        // 44.1 kHz stream verbatim. `castSink` is nil unless
        // ``setCastSink(_:renderProcessPID:)`` ran with a non-nil sink, so with
        // no Cast device selected this path costs one nil check and the engine
        // write above is byte-for-byte what it always was.
        if let castSink = snapshot.castSink {
            castSink.write(pcm: pcm, pts: pts)
            if timed { health.noteStage(.cast, since: &stageStart) }
        }

        // Level pass-through: compute RMS on the CONVERTED S16LE buffer once, for
        // the meter feature (identical for every fanned-out device) — but only
        // while metering is active (T-GATE): the popover is closed, so skip the
        // RMS pass entirely rather than compute a sample nobody reads.
        if snapshot.meteringActive, let onLevel {
            onLevel(Self.rmsOfS16LE(pcm))
        }

        // Where this block's audio ENDS on the capture timeline — `pts` is its
        // first frame's capture time, so add its own duration. The next rebuild
        // measures its feed hole from here (``FeedGapTracker``). Both producers
        // land here and they never run concurrently (the pacer is cancelled and
        // drained before any snapshot swap), so this stays single-writer.
        let frames = pcm.count / (PCMFormat.airplay.channels * MemoryLayout<Int16>.size)
        let endPts = SyncTiming.monotonicNanos(pts)
            &+ Int64((Double(frames) * 1_000_000_000 / Double(PCMFormat.airplay.sampleRate)).rounded())
        feedGap.noteDelivered(endPtsNanos: endPts)
    }

    /// Hand the delivery tail `nanos` worth of S16LE silence starting at
    /// `startPts`, so the sender's sample count stays honest across a tap rebuild
    /// and the anchored sink rings stay whole (see ``FeedGapTracker``). Zeroed
    /// `Data` IS S16LE silence — the same shape ``emitWizardBlock(frames:)`` starts
    /// from. Runs on the delivery thread inside ``handleBuffer(_:)``, ahead of the
    /// real buffer, so the single-producer constraint (roadmap 040) holds by
    /// construction; the allocation matches this path's existing per-buffer
    /// posture.
    private func fillFeedGap(nanos: Int64, from startPts: Int64, snapshot: BufferSnapshot) {
        let rate = Double(PCMFormat.airplay.sampleRate)
        let bytesPerFrame = PCMFormat.airplay.channels * MemoryLayout<Int16>.size
        var remaining = Int((Double(nanos) * rate / 1_000_000_000).rounded())
        var emitted = 0
        while remaining > 0 {
            let chunk = min(remaining, Self.feedGapFillChunkFrames)
            let ptsNanos = startPts
                &+ Int64((Double(emitted) / rate * 1_000_000_000).rounded())
            deliver(Data(count: chunk * bytesPerFrame),
                    pts: timespec(tv_sec: Int(ptsNanos / 1_000_000_000),
                                  tv_nsec: Int(ptsNanos % 1_000_000_000)),
                    snapshot: snapshot, timed: true)
            emitted += chunk
            remaining -= chunk
        }
    }

    /// The default output device changed under us (the tap follows it, so its
    /// real format may now differ — e.g. built-in 44100 → USB DAC 48000).
    /// Delegates to ``recreateTap()`` — the same "tear down + recreate while
    /// capturing" machinery T4 reuses for an exclusion-list change. Runs on
    /// the tap's own dedicated `listenerQueue` (non-RT — see
    /// ``CoreAudioSystemTap/listenerQueue``), never the IOProc thread.
    private func handleDeviceChange() {
        Telemetry.log(.captureWS, "device_change", ["trigger": "default_output_changed"])
        // A genuine device/nominal-rate change: the tapped device's clock moved out
        // from under the live RTP sessions, so the rebuild MUST reset the
        // whole-system AirPlay session (see `onDeviceRateRebuild`). This is the one
        // rebuild path that carries `.deviceOrRateChange`.
        recreateTap(cause: .deviceOrRateChange)
    }

    /// Why ``recreateTap(cause:)`` is rebuilding — decides whether the rebuild
    /// needs a whole-system AirPlay session reset (``onDeviceRateRebuild``). A
    /// device/nominal-rate change (``handleDeviceChange()``) moves the tapped
    /// device's clock out from under the live RTP sessions and desyncs the
    /// receivers; an exclusion-set change
    /// (``updateRouting(appRoutes:excludedBundleIDs:)`` /
    /// ``setSyncedLocalSink(_:renderProcessPID:)`` — the latter only via
    /// ``rebuildIfExclusionObjectsChanged()``, so it recreates ONLY for a genuinely
    /// changed resolved object set, never on a plain Mac-sink attach) rebuilds the
    /// tap but is EXPECTED
    /// to leave the device and its clock — and thus the receivers' timeline —
    /// untouched. "Expected", not guaranteed: ``recreateTap(cause:)`` verifies it
    /// against the tap that actually came up and resets anyway if the clock moved, so
    /// this cause is the default assumption, never the last word.
    enum RebuildCause { case deviceOrRateChange, exclusionChange }

    /// The tap-rebuild feed hole, measured and then patched
    /// (`dev/notes/test3-mac-join-desync-diagnosis.md`).
    ///
    /// A rebuild stops delivery for as long as the HAL takes to tear one aggregate
    /// down and bring the next one up (~200 ms live). That hole is NOT a hole in
    /// the receivers' timeline: the vendored sender anchors rtptime↔walltime to the
    /// sample COUNT it has been handed, so a feed that skips 200 ms of samples
    /// leaves every AirPlay receiver permanently that far late, while
    /// already-anchored FIFO sinks keep running to wall time. Handing the tail the
    /// missing samples as silence keeps the count honest and the anchored rings
    /// whole.
    ///
    /// Three single-writer heap words, the same idiom as ``InterleavedFloatRing``'s
    /// head/tail (aligned word loads/stores are atomic on Apple silicon, paired
    /// with `OSMemoryBarrier()` for ordering):
    /// - `lastEndPts` — written ONLY by the delivery thread, at the end of every
    ///   ``deliver(_:pts:snapshot:btPCM:)``. The one exception is ``reset()``,
    ///   which runs from `stop()` AFTER the tap's `teardown()` has blocked until
    ///   in-flight IO quiesced, so there is no delivery thread left to race.
    /// - `armed` — the pending rebuild cause (`0` = disarmed), written by the
    ///   control side and cleared by the delivery thread when it consumes it.
    /// - `armedEpoch` — the ``BufferSnapshot/tapEpoch`` the fill applies FROM,
    ///   written by the control side next to `armed`.
    ///
    /// The epoch is what makes the arm safe to publish from a *live* delivery
    /// path. `recreateTap(cause:)`'s claim nulls the converter, but a buffer that
    /// passed ``handleBuffer(_:)``'s converter guard microseconds EARLIER is still
    /// running, and would otherwise reach ``consume(deliveredEpoch:)`` after the
    /// arm — eating it, logging a ~0 ms gap against its own predecessor, and
    /// leaving the real rebuild hole disarmed and unfilled (i.e. the receiver slip
    /// this whole tracker exists to prevent). That in-flight buffer carries the
    /// PRE-rebuild epoch, so the gate leaves the arm standing for the first buffer
    /// of the new tap, which is the only one that can carry the post-commit epoch.
    private final class FeedGapTracker {
        private let lastEndPtsPtr = UnsafeMutablePointer<Int64>.allocate(capacity: 1)
        private let armedPtr = UnsafeMutablePointer<Int>.allocate(capacity: 1)
        private let armedEpochPtr = UnsafeMutablePointer<Int>.allocate(capacity: 1)

        /// `armed` word encoding. `RebuildCause` itself is not word-sized, and a
        /// plain `Int` is what makes the store a single aligned word.
        private static let disarmed = 0
        private static let armedExclusionChange = 1
        private static let armedDeviceOrRateChange = 2

        init() {
            lastEndPtsPtr.initialize(to: 0)
            armedPtr.initialize(to: Self.disarmed)
            armedEpochPtr.initialize(to: 0)
        }

        deinit {
            lastEndPtsPtr.deallocate()
            armedPtr.deallocate()
            armedEpochPtr.deallocate()
        }

        /// Delivery thread only: remember where the audio just handed downstream
        /// ends, so the next rebuild's hole can be measured from it.
        func noteDelivered(endPtsNanos: Int64) {
            lastEndPtsPtr.pointee = endPtsNanos
        }

        /// Delivery thread only: where the last block handed downstream ends, or
        /// 0 when nothing has been delivered since the last ``reset()``. Read
        /// without clearing the arm, so every buffer can be measured against it
        /// and not only the first one after a rebuild.
        var lastDeliveredEndPtsNanos: Int64 { lastEndPtsPtr.pointee }

        /// Control side only: the first buffer carrying `fromEpoch` or later is
        /// the first one after this rebuild, so it should measure and fill.
        /// Anything still in flight from before the claim carries an earlier epoch
        /// and leaves the arm alone.
        func arm(_ cause: RebuildCause, fromEpoch: Int) {
            armedEpochPtr.pointee = fromEpoch   // data...
            OSMemoryBarrier()   // release: epoch lands before the flag that publishes it
            armedPtr.pointee = (cause == .deviceOrRateChange)   // ...then the word that makes it live
                ? Self.armedDeviceOrRateChange : Self.armedExclusionChange
            OSMemoryBarrier()   // and the arm itself before delivery resumes
        }

        /// Control side only: a FAILED rebuild leaves a gap nobody should later
        /// fill — that silence is deliberate, not a hole to patch.
        func disarm() {
            armedPtr.pointee = Self.disarmed
            OSMemoryBarrier()
        }

        /// Control side only, with delivery quiesced (`stop()`, after teardown):
        /// back to the "nothing was ever delivered" state. The coordinator outlives
        /// any one capture session, so a surviving `lastEndPts` would let the first
        /// rebuild of the NEXT session measure its hole against the previous
        /// session's final buffer — injecting a stop-length slab of stale-pts
        /// silence, or logging a multi-second phantom gap.
        func reset() {
            lastEndPtsPtr.pointee = 0
            armedEpochPtr.pointee = 0
            armedPtr.pointee = Self.disarmed
            OSMemoryBarrier()
        }

        /// Delivery thread only: take the pending cause (`nil` when disarmed, or
        /// when this buffer predates the rebuild) together with the end pts of the
        /// last block delivered before the rebuild, and clear the arm so one
        /// rebuild is filled exactly once.
        func consume(deliveredEpoch: Int) -> (cause: RebuildCause, lastEndPtsNanos: Int64)? {
            let code = armedPtr.pointee
            guard code != Self.disarmed else { return nil }
            OSMemoryBarrier()   // acquire: see the control side's arm
            guard deliveredEpoch >= armedEpochPtr.pointee else { return nil }
            armedPtr.pointee = Self.disarmed
            return (code == Self.armedDeviceOrRateChange ? .deviceOrRateChange : .exclusionChange,
                    lastEndPtsPtr.pointee)
        }
    }

    private let feedGap = FeedGapTracker()

    /// Evidence for the `capture_health` line and the `dropped_cycle` arm of
    /// `tap_feed_gap`: whether a lost cycle was dropped by this code or never
    /// came from Core Audio.
    ///
    /// The snapshot-wait total, the two longest-call values and the per-stage
    /// maxima are written by every `handleBuffer` call, and two taps can be
    /// inside it at once (a make-before-break rebuild starts the new tap before
    /// the old one stops). Two threads writing one plain stored property would
    /// trip Swift's exclusivity check, so those live behind pointers, as
    /// ``FeedGapTracker``'s words do. Everything else is written only past the
    /// converter check, which one tap at a time gets through, so it stays plain.
    private final class CaptureHealthTracker {
        /// Buffers that found `snapshotLock` busy and waited for it.
        let snapshotWaits = UnsafeMutablePointer<Int>.allocate(capacity: 1)
        /// Longest `handleBuffer` call in nanoseconds since the last
        /// `capture_health` line, and since the last `tap_feed_gap` line.
        let maxHandleNanosForHealth = UnsafeMutablePointer<Int64>.allocate(capacity: 1)
        let maxHandleNanosForGap = UnsafeMutablePointer<Int64>.allocate(capacity: 1)
        /// Longest tap IO block in nanoseconds, and most entries seen waiting
        /// in the tap's delivery ring, since the last `capture_health` line.
        let maxIoBlockNanosForHealth = UnsafeMutablePointer<Int64>.allocate(capacity: 1)
        let ringMaxDepthForHealth = UnsafeMutablePointer<Int>.allocate(capacity: 1)
        /// Whether the last delivered buffer's ring had its memory pinned.
        let ringWired = UnsafeMutablePointer<Bool>.allocate(capacity: 1)

        var lastSeenCallbacks = 0
        /// Sample time of the last captured buffer handed downstream.
        var lastSampleTime: Double?
        /// Where the last captured buffer handed downstream ends (its pts plus
        /// its converted length); fills are not counted.
        var lastCapturedEndPtsNanos: Int64 = 0

        var healthStartNanos: Int64 = 0
        var healthBaseline = TapIOCounters()
        var healthSnapshotWaitBase = 0
        var gapBaseline = TapIOCounters()
        var gapSnapshotWaitBase = 0

        init() {
            snapshotWaits.initialize(to: 0)
            stageMaxNanos.initialize(repeating: 0, count: 2 * Self.stageCount)
            maxHandleNanosForHealth.initialize(to: 0)
            maxHandleNanosForGap.initialize(to: 0)
            maxIoBlockNanosForHealth.initialize(to: 0)
            ringMaxDepthForHealth.initialize(to: 0)
            ringWired.initialize(to: false)
        }

        deinit {
            snapshotWaits.deallocate()
            stageMaxNanos.deallocate()
            maxHandleNanosForHealth.deallocate()
            maxHandleNanosForGap.deallocate()
            maxIoBlockNanosForHealth.deallocate()
            ringMaxDepthForHealth.deallocate()
            ringWired.deallocate()
        }

        func noteHandleDuration(_ nanos: Int64) {
            if nanos > maxHandleNanosForHealth.pointee { maxHandleNanosForHealth.pointee = nanos }
            if nanos > maxHandleNanosForGap.pointee { maxHandleNanosForGap.pointee = nanos }
        }

        func noteRing(depth: Int, ioBlockNanos: Int64, wired: Bool) {
            ringWired.pointee = wired
            if depth > ringMaxDepthForHealth.pointee { ringMaxDepthForHealth.pointee = depth }
            if ioBlockNanos > maxIoBlockNanosForHealth.pointee { maxIoBlockNanosForHealth.pointee = ioBlockNanos }
        }

        /// The parts of a `handleBuffer` call timed separately, so a slow call
        /// names the part that was slow. `eq` covers the Main Out EQ, the align
        /// tick and the per-speaker EQ copies; `bluetooth` includes the
        /// reference ring the Bluetooth drift tracker reads; `cast` includes
        /// the delay line that holds the AirPlay feed back for Cast.
        enum Stage: Int, CaseIterable {
            case convert, mix, eq, engineWrite, bluetooth, localSink, cast

            var field: String {
                switch self {
                case .convert: return "maxConvertMs"
                case .mix: return "maxMixMs"
                case .eq: return "maxEqMs"
                case .engineWrite: return "maxEngineWriteMs"
                case .bluetooth: return "maxBluetoothMs"
                case .localSink: return "maxLocalSinkMs"
                case .cast: return "maxCastMs"
                }
            }
        }

        /// Stored once: `allCases` builds an array on every read, and
        /// ``noteStage(_:since:)`` runs several times per buffer.
        static let stageCount = Stage.allCases.count

        /// Longest single run of each stage in nanoseconds: the first
        /// `stageCount` words since the last `capture_health` line, the next as
        /// many since the last `tap_feed_gap` line. Behind a pointer for the
        /// same two-taps reason as the values above.
        let stageMaxNanos = UnsafeMutablePointer<Int64>.allocate(capacity: 2 * CaptureHealthTracker.stageCount)

        /// Record the stage that ran from `start` until now, and move `start`
        /// to now so the next stage can time from it.
        func noteStage(_ stage: Stage, since start: inout Int64) {
            let now = NativeCaptureCoordinator.monotonicNanos()
            let nanos = now &- start
            start = now
            let forHealth = stage.rawValue
            let forGap = Self.stageCount + stage.rawValue
            if nanos > stageMaxNanos[forHealth] { stageMaxNanos[forHealth] = nanos }
            if nanos > stageMaxNanos[forGap] { stageMaxNanos[forGap] = nanos }
        }

        /// Read one line's stage maxima, in `Stage` order, and clear them.
        func takeStageMaxima(forGap: Bool) -> [Int64] {
            let base = forGap ? Self.stageCount : 0
            return Stage.allCases.map { stage in
                defer { stageMaxNanos[base + stage.rawValue] = 0 }
                return stageMaxNanos[base + stage.rawValue]
            }
        }

        /// `fields` plus one `max…Ms` field per stage, two decimals.
        static func withStageFields(_ maxima: [Int64], _ fields: [String: String]) -> [String: String] {
            var out = fields
            for (stage, nanos) in zip(Stage.allCases, maxima) {
                out[stage.field] = String(format: "%.2f", Double(nanos) / 1_000_000)
            }
            return out
        }

        /// A buffer's tap counts went backwards: it comes from a new tap, whose
        /// counts and sample times restart, so the old baselines mean nothing.
        func restartForNewTap() {
            healthBaseline = TapIOCounters()
            gapBaseline = TapIOCounters()
            lastSampleTime = nil
        }
    }

    private let captureHealth = CaptureHealthTracker()
    private static let captureHealthIntervalNanos: Int64 = 5_000_000_000

    /// Rolling history of the Bluetooth-bound outgoing audio (roadmap 085
    /// ticket 01): the correlation reference for passive drift tracking.
    /// Disarmed by default — ``deliver`` feeds it one lock-free flag read per
    /// block until a tracker or re-sync capture arms it.
    let referenceRing = ReferenceAudioRing()

    /// Beyond this the hole is not a tap rebuild's — something else broke, and a
    /// fill that large would flood the downstream rings (``BTFrameRing`` drops
    /// over-large chunks wholesale). Measure it and log it, never fill it.
    private static let maxFeedGapFillNanos: Int64 = 2_000_000_000
    /// One fill block, capped at the same ~93 ms the wizard pacer uses per fire.
    private static let feedGapFillChunkFrames = 4_096
    /// Beyond this a hole with no rebuild behind it is not a lost IOProc cycle:
    /// it is a pause, a tap waking from idle, or a buffer in flight across a
    /// rebuild, and the audio genuinely stopped. Four lost cycles in a row
    /// (11.6 ms each at 512 frames / 44.1 kHz) still fit under it. The cap is
    /// also the worst a wrong fill can cost, since it delays everything after it
    /// by the length it patched.
    /// razor: one flat cap rather than a multiple of the cycle length measured
    /// per device. Upgrade path if a device ever runs cycles long enough for
    /// 50 ms to be one of them: derive it from the incoming block's duration.
    private static let maxDroppedCycleFillNanos: Int64 = 50_000_000

    /// Tear the current tap down and recreate it — against the (possibly
    /// new) default output device, and always with the LIVE exclusion process-
    /// object set (``resolveExcludedProcessObjectIDs()``, re-resolved fresh so a
    /// stale process object from before an app relaunch is never carried
    /// forward). Shared by two
    /// triggers: ``handleDeviceChange()`` (the tap's own
    /// `onDefaultDeviceChanged`) and ``updateRouting(appRoutes:excludedBundleIDs:)``
    /// (the routed/excluded bundle-ID set changed while capturing). Only
    /// takes effect if currently `.capturing`; a race with a concurrent
    /// `stop()`/failure is a no-op. Surfaced as a fresh `.capturing(format')`
    /// transition, or `.failed` if re-creation fails.
    ///
    /// ## Sibling implementation
    /// `PerAppCaptureCoordinator.handleDeviceChange(bundleID:)` runs the SAME
    /// claim-under-lock / teardown-off-the-lock / commit-under-lock shape, per
    /// bundle-ID slot instead of per coordinator. The two are deliberately kept
    /// as separate bodies rather than one parameterized template — see
    /// [TapRebuildLifecycle.swift](TapRebuildLifecycle.swift) for the step-by-step
    /// list of what actually differs and why a shared template would be a
    /// closure sandwich. The parts that are genuinely identical
    /// (``TapRebuildCoalescer``, ``TapReanchor``) DO live there and are used by
    /// both. **A behavioural fix to the choreography here almost certainly
    /// needs the same fix there** — that "same fix, written twice" is exactly
    /// the cost the architecture review priced (2026-07-26, defect A).
    private func recreateTap(cause: RebuildCause) {
        // Under the lock ONLY: check we're still capturing, claim the old tap,
        // and snapshot the current exclusion pids (queue-confined). The blocking
        // Core Audio teardown+recreate then happens OUTSIDE the lock, matching
        // the pattern stop() deliberately adopts ("teardown may block on Core
        // Audio"). Holding `queue` across those HAL calls would head-of-line
        // block the `state` getter and a concurrent stop(). (Before T8 it also
        // head-of-line blocked every buffer's `handleBuffer`, which read the
        // converter under this same lock; it now reads the published
        // `BufferSnapshot` instead and never touches `queue`.)
        // STABILITY(C6): if a rebuild trigger arrives while we're already
        // mid-rebuild (`.creatingTap`), don't drop it — mark it pending so the
        // in-flight rebuild replays a fresh `recreateTap()` once it lands back
        // in `.capturing`. Rapid device/sample-rate bounces (44.1 -> 48 -> 44.1)
        // mean the LAST notification can be the one that would otherwise be
        // dropped, leaving the tap rebuilt against a stale device/rate. See
        // dev/notes/stability-audit-2026-07-18.md §C6.
        let claim: (
            proceed: Bool, old: SystemAudioTap?, excludedProcessObjectIDs: Set<AudioObjectID>,
            previousRate: Int?, previousDeviceID: AudioObjectID?, inputs: ExclusionInputs?
        ) = queue.sync {
            guard case .capturing(let oldFormat) = _state else {
                if case .creatingTap = _state {
                    rebuildCoalescer.markPending()
                    // Telemetry (T2): STABILITY(C6) coalescing point — a
                    // rebuild trigger arrived while already mid-rebuild, so it
                    // is being deferred/coalesced rather than dropped (see the
                    // "rebuild_replay" line logged once it's replayed below).
                    Telemetry.log(.captureWS, "rebuild_coalesced", ["reason": "already_rebuilding"])
                }
                return (false, nil, [], nil, nil, nil)
            }
            let t = self.tap
            self.tap = nil
            self.converter = nil          // stop forwarding buffers through the dying tap
            self.publishBufferSnapshot()  // ...and make that visible to the RT path NOW
            self.transition(to: .creatingTap)
            // Arm the feed-gap fill for the tap generation the commit below will
            // publish (`tapEpoch + 1`) — NOT for whatever is in flight right now.
            // The converter null above stops all FUTURE deliveries, but a buffer
            // that cleared `handleBuffer`'s converter guard just before it is still
            // running and would otherwise consume this arm (``FeedGapTracker``).
            // Skipped during a wizard run: the pacer keeps feeding right through the
            // rebuild, so there is no hole in the sender's sample count to patch.
            if !self.wizardActive { self.feedGap.arm(cause, fromEpoch: self.tapEpoch + 1) }
            // Snapshot what the OUTGOING tap was anchored to, before `teardown()`
            // clears it — the baseline the post-commit compare needs to tell a
            // re-anchor from a like-for-like rebuild.
            return (
                true, t, resolveExcludedProcessObjectIDs(), oldFormat.sampleRate, t?.tappedDeviceID,
                exclusionInputsLocked())
        }
        // Not capturing (racing a stop()/failure): nothing to do.
        guard claim.proceed else { return }
        let old = claim.old

        // T7 EDGE 3, FIRST HALF — LEAVE THE OLD WORKGROUP BEFORE ANYTHING ELSE.
        //
        // The order is leave-then-join and it is not interchangeable. A thread can
        // hold ONE workgroup membership through this API, and `os_workgroup_join`
        // on a thread already in a non-nesting workgroup returns `EALREADY` and
        // joins nothing — and the old aggregate's workgroup and the new one do not
        // nest (they are different devices entirely; the plan measured `EALREADY`
        // for exactly this pair). So a join-then-leave shape would fail to join the
        // NEW aggregate and then drop the old membership, ending with the engine
        // thread in no workgroup at all — silently, since nothing here can observe
        // the join's return code. Leaving first can at worst cost us membership for
        // the duration of the rebuild, which is the same gap the rebuild itself
        // already imposes on the audio path.
        //
        // Placed before `old?.teardown()` for the same reason as in `stop()`: leave
        // while the publishing aggregate is still alive. The leave is delivered to
        // the engine thread, which serializes it ahead of the join below (FIFO), so
        // the ordering survives the hop off this queue.
        if old != nil { workgroup?.leave() }

        // MAKE-BEFORE-BREAK, gated to device-IDENTITY changes (audio-leak-on-device-
        // switch fix). The whole-system tap is `.mutedWhenTapped`: the mute that
        // keeps system audio OFF the local speakers is a property of the LIVE tap's
        // aggregate and engages only once the NEW tap's aggregate auto-starts. Break-
        // before-make tears the old tap down FIRST, so during the new aggregate's
        // create the NEW default device is tapped by nobody — unmuted — and system
        // audio audibly leaks out of it (AirPods drop -> built-in speakers blast).
        //
        // Fix: when the default device IDENTITY changed (new default != the device
        // the old tap was anchored to), build+start the new tap/aggregate — which
        // mutes the NEW device — BEFORE tearing the old one down. The two aggregates
        // then only ever sit on two DIFFERENT devices, which the HAL already runs
        // (4+ concurrent taps normally). This does NOT zero the leak: it removes the
        // old-tap teardown from the window, shrinking it to just the new aggregate's
        // `createAndStart` (during which the new device is briefly untapped/unmuted).
        //
        // A SAME-device rate-only rebuild KEEPS break-before-make: make-before-break
        // there would put two aggregates on ONE physical device mid-rate-
        // renegotiation — a novel/risky HAL config we deliberately avoid (the same-
        // device-rate leak is a documented lower-priority follow-up). Identity comes
        // off a fresh default-output-device read; a nil on either side (old tap had
        // no device, or the read failed) falls back to break-before-make.
        let newDefaultDeviceID = resolveDefaultOutputDeviceID()
        let makeBeforeBreak: Bool = {
            guard let previous = claim.previousDeviceID, let current = newDefaultDeviceID
            else { return false }
            return previous != current
        }()

        // Blocking HAL work OUTSIDE the lock. Break-before-make (same device, or an
        // unknown identity): tear the old tap down first, exactly as before.
        if !makeBeforeBreak { old?.teardown() }
        let newTap = makeTap()
        newTap.onDefaultDeviceChanged = { [weak self] in self?.handleDeviceChange() }
        // Wire delivery BEFORE createAndStart — the real IOProc snapshots `onBuffer`
        // by value at start (`let onBuffer = self.onBuffer`), so a handler assigned
        // AFTER createAndStart is never seen by the running IOProc and the tap
        // delivers nothing forever. An earlier make-before-break "guardrail" deferred
        // this to avoid double-capture during the old/new overlap, but that was both
        // unnecessary and a permanent-silence bug: `handleBuffer` already drops every
        // buffer while `snapshot.converter == nil` (nulled at claim, republished only
        // at commit), so neither tap's delivery reaches the sink until commit — the
        // empty-snapshot gate is the real single-delivery guarantee, on both paths.
        newTap.onBuffer = { [weak self] buffer in self?.handleBuffer(buffer) }

        do {
            let format = try newTap.createAndStart(
                muteBehavior: muteBehavior, excludedProcessObjectIDs: claim.excludedProcessObjectIDs)
            try Self.validate(format)
            // MAKE-BEFORE-BREAK second half: the new aggregate is up and already mutes
            // the NEW device, so tear the OLD device's tap down only now (leak window
            // = just the createAndStart above). Delivery was already wired before the
            // create; the converter gate (above) kept the overlap single-delivery.
            if makeBeforeBreak {
                old?.teardown()
            }
            let commit: (orphan: SystemAudioTap?, replay: Bool, inputsMoved: Bool) = queue.sync {
                // A stop() may have raced in while we were recreating: don't clobber
                // an idle/stopping state with a fresh capturing one.
                guard case .creatingTap = _state else {
                    // stop() won. Return the just-created tap and tear it down OUTSIDE
                    // this lock: teardown() blocks until in-flight IO quiesces, and a
                    // blocking HAL call under `queue` head-of-line blocks the `state`
                    // getter and every other lifecycle call (the file's one rule:
                    // "teardown OUTSIDE the state lock"). Before T8 it was an outright
                    // DEADLOCK — newTap's IO callback (handleBuffer) synchronously took
                    // `queue` — and while handleBuffer no longer touches `queue` at
                    // all, the rule is unchanged.
                    return (newTap, false, false)
                }
                self.tap = newTap
                self.converter = makeConverter(format)
                // New tap generation: from here on, a delivered buffer is provably
                // post-rebuild, which is what releases the arm above.
                self.tapEpoch += 1
                self.publishBufferSnapshot()
                self.lastExcludedObjects = claim.excludedProcessObjectIDs // W1-T7 compare-before-rebuild baseline
                self.transition(to: .capturing(format))
                // STABILITY(C6): a rebuild trigger landed while we were rebuilding —
                // replay it once now that we're capturing again, coalescing however
                // many were dropped into a single retry.
                return (nil, rebuildCoalescer.takePending(), claim.inputs != exclusionInputsLocked())
            }
            commit.orphan?.teardown()
            // T7 EDGE 3, SECOND HALF — join the NEW aggregate's workgroup, only once
            // the rebuild has actually committed (`orphan == nil`; a racing `stop()`
            // that won leaves the fresh tap orphaned and there is nothing to join).
            // We are guaranteed to have left the old one above, so this join starts
            // from no membership and cannot return `EALREADY`.
            if commit.orphan == nil, let id = newTap.workgroupDeviceID {
                workgroup?.join(deviceID: id)
            }
            // Fire the whole-system session-reset signal ONLY when this rebuild was
            // caused by a device/nominal-rate change AND actually committed a fresh
            // `.capturing` (orphan == nil; a racing stop() that won leaves `orphan`
            // set and no live session to reset). An exclusion-set rebuild
            // (`.exclusionChange`) leaves the receivers' RTP timeline intact and must
            // NOT reset — that spurious reset was the redundant per-connect RTP
            // re-establish (see `onDeviceRateRebuild`). Fired OFF the lock, matching
            // the "no HAL/handler work under `queue`" discipline the rest of this
            // method keeps.
            //
            // ...OR when the rebuild demonstrably re-anchored the clock anyway,
            // whatever it was nominally for. The cause alone cannot be trusted: the
            // default output device can move inside the window between the old tap's
            // `teardown()` (which takes its device listener with it) and the new tap
            // arming its own. Nobody delivers that notification, so an
            // `.exclusionChange` rebuild — a plain connect, an exclusion toggle —
            // silently comes back up on a DIFFERENT device's clock with the receivers
            // still on the old timeline, and stays silent until some later device/rate
            // event happens to fire a reset. Comparing what the outgoing tap was
            // anchored to against what the incoming one landed on closes that window
            // with a fact instead of an assumption. A tap that doesn't report its
            // device (`nil`) abstains from the identity half, leaving the rate compare.
            let reanchor = TapReanchor(
                previousRate: claim.previousRate, newRate: format.sampleRate,
                previousDeviceID: claim.previousDeviceID, newDeviceID: newTap.tappedDeviceID)
            if commit.orphan == nil, cause == .deviceOrRateChange || reanchor.didReanchor {
                if cause == .exclusionChange {
                    // Worth its own line: an exclusion-cause rebuild that turned out to
                    // re-anchor is exactly the silent-dropout window this compare exists
                    // to catch, and nothing else in the trail would show it.
                    Telemetry.log(.captureWS, "rebuild_reanchored", [
                        "cause": "exclusionChange",
                        "rateMoved": reanchor.rateMoved ? "true" : "false",
                        "deviceMoved": reanchor.deviceMoved ? "true" : "false",
                    ])
                }
                onDeviceRateRebuild?()
            }
            if commit.replay {
                // Telemetry (T2): the coalesced trigger(s) from the branch
                // above are being replayed now that the in-flight rebuild
                // landed back in `.capturing` — see "rebuild_coalesced".
                Telemetry.log(.captureWS, "rebuild_replay", [:])
                // A trigger coalesced while we were mid-rebuild (C6). It may have been
                // a device/rate change, so replay as `.deviceOrRateChange`: a missed
                // reset would reintroduce the dropout, whereas an extra reset here is
                // at worst harmless and this path only fires on rapid device/rate
                // bounces, never on a plain connect (the sink-attach rebuild lands
                // while `.capturing`, not `.creatingTap`, so it is never coalesced).
                recreateTap(cause: .deviceOrRateChange)
            } else if commit.orphan == nil && commit.inputsMoved {
                // A stored exclusion input that changed during the create is applied here.
                rebuildIfExclusionObjectsChanged()
            }
        } catch {
            // T7: nothing to unwind here — the old membership was already left at
            // the top of this method and the new aggregate never came up, so there
            // is no join to match. The engine thread simply runs without workgroup
            // membership until the next successful tap creation.
            newTap.teardown()   // createAndStart already tears down internally; idempotent.
            // MAKE-BEFORE-BREAK failure unwind: on this path the old tap is STILL
            // ALIVE (its teardown was deferred until after a successful create), so
            // tear it down too — never leave two taps or a dangling one. On the
            // break-before-make path the old tap was already torn down above; teardown
            // is idempotent, but this stays guarded to keep that path byte-identical.
            if makeBeforeBreak { old?.teardown() }
            let mapped: NativeCaptureError = (error as? NativeCaptureError)
                ?? .tapCreationFailed(reason: String(describing: error))
            queue.sync {
                guard case .creatingTap = _state else { return }
                self.tap = nil
                self.converter = nil
                self.publishBufferSnapshot()
                // Same reason as `stop()`: a rebuild that never came up leaves a
                // gap no later buffer should fill.
                self.feedGap.disarm()
                self.transition(to: .failed(mapped))
            }
        }
    }

    // MARK: Synced-local fan-out (T-FANOUT)

    /// Widen one interleaved S16LE airplay-format buffer (``PCMFormat/airplay`` —
    /// 44100 / 2ch, the exact bytes handed to the engine) to interleaved Float32 in
    /// −1.0…1.0, base-resample it UP to the sink's device-native render rate, and
    /// hand it to the delayed local sink with the capture `pts` (T3 Part B).
    ///
    /// Reuses the engine's already-resampled/channel-matched 44.1 kHz PCM rather
    /// than a second heavy pass off the raw tap buffer: one capture drives both
    /// consumers, plus this cheap integer→float widen and a fixed-ratio resample.
    /// The `resampler` carries the fixed ratio `44100 / renderSampleRate`; when the
    /// output device is itself 44.1 kHz that ratio is 1.0 and the widened samples
    /// pass through bit-for-bit (``SyncedLocalBaseResampler/isIdentity``), so this
    /// stays the same program the AirPlay receivers get — up-sampled only when the
    /// device runs faster (48/88.2/96/176.4/192 kHz).
    ///
    /// The resample is deliberately an INTERPOLATOR (Catmull-Rom), so output frame
    /// 0 equals input frame 0 and output frame `n` samples the input at position
    /// `n · ratio`: it introduces NO whole-sample timeline shift, so the sink can
    /// keep anchoring ring-sample-0 to this `pts` with no base-resample delay term
    /// to fold into `SyncTiming`. Runs on the tap delivery thread; allocation is
    /// the widen scratch plus the resampler's output buffer, matching the existing
    /// per-buffer allocation posture of this path (never the sink's RT render
    /// block, which stays alloc/lock-free).
    static func fanOutToSyncedLocal(
        _ s16le: Data, pts: timespec, into sink: SyncedLocalPCMSink, resampler: SyncedLocalBaseResampler
    ) {
        let channelCount = PCMFormat.airplay.channels
        let sampleCount = s16le.count / MemoryLayout<Int16>.size
        guard channelCount > 0, sampleCount >= channelCount else { return }
        let frameCount = sampleCount / channelCount
        let usableSamples = frameCount * channelCount
        var floats = [Float](repeating: 0, count: usableSamples)
        let scale: Float = 1.0 / 32768.0
        s16le.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: Int16.self)
            for i in 0..<usableSamples {
                floats[i] = Float(Int16(littleEndian: p[i])) * scale
            }
        }

        // Rates equal (44.1 kHz device): pass the widened samples straight through,
        // bit-exact and with no resampler priming lag — mirroring the converter's
        // "resample only when the rate differs from 44100" discipline upstream.
        if resampler.isIdentity {
            floats.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                sink.enqueue(interleavedFrames: base, frameCount: frameCount, pts: pts)
            }
            return
        }

        floats.withUnsafeBufferPointer { inBuf in
            guard let inBase = inBuf.baseAddress else { return }
            let out = resampler.resample(input: inBase, frameCount: frameCount)
            let outFrames = out.count / channelCount
            guard outFrames > 0 else { return }
            out.withUnsafeBufferPointer { outBuf in
                guard let outBase = outBuf.baseAddress else { return }
                sink.enqueue(interleavedFrames: outBase, frameCount: outFrames, pts: pts)
            }
        }
    }

    /// The identity-rate twin of ``fanOutToSyncedLocal(_:pts:into:resampler:)``
    /// for a companion sync run's sweep window: widen BOTH variants and hand
    /// them to the Bluetooth manager, which writes `sweep` into `ownerUID`'s
    /// delay line and `sweepFree` into every other. No resampling — the caller
    /// only takes this path when the manager already renders at the airplay
    /// rate, so widening is the whole conversion.
    static func fanOutSplitToBT(
        sweep: Data, sweepFree: Data, pts: timespec,
        into sink: SyncedLocalPCMSink, ownerUID: String?
    ) {
        let channelCount = PCMFormat.airplay.channels
        let sampleCount = min(sweep.count, sweepFree.count) / MemoryLayout<Int16>.size
        guard channelCount > 0, sampleCount >= channelCount else { return }
        let frameCount = sampleCount / channelCount
        let usableSamples = frameCount * channelCount
        let scale: Float = 1.0 / 32768.0
        func widen(_ s16le: Data) -> [Float] {
            var floats = [Float](repeating: 0, count: usableSamples)
            s16le.withUnsafeBytes { raw in
                let p = raw.bindMemory(to: Int16.self)
                for i in 0..<usableSamples {
                    floats[i] = Float(Int16(littleEndian: p[i])) * scale
                }
            }
            return floats
        }
        let sweepFloats = widen(sweep)
        let sweepFreeFloats = widen(sweepFree)
        sweepFloats.withUnsafeBufferPointer { sweepBuf in
            sweepFreeFloats.withUnsafeBufferPointer { sweepFreeBuf in
                guard let sweepBase = sweepBuf.baseAddress,
                      let sweepFreeBase = sweepFreeBuf.baseAddress else { return }
                sink.enqueue(sweepFrames: sweepBase, sweepFreeFrames: sweepFreeBase,
                             frameCount: frameCount, pts: pts, ownerUID: ownerUID)
            }
        }
    }

    // MARK: Level metering (RMS on S16LE, pure/testable)

    /// Root-mean-square level of an interleaved S16LE buffer, normalized to
    /// 0.0...1.0. Cheap and allocation-free; runs on the delivery thread.
    static func rmsOfS16LE(_ data: Data) -> Float {
        let sampleCount = data.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else { return 0 }
        var sumSquares: Double = 0
        data.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: Int16.self)
            for i in 0..<sampleCount {
                let v = Double(Int16(littleEndian: p[i])) / 32768.0
                sumSquares += v * v
            }
        }
        return Float((sumSquares / Double(sampleCount)).squareRoot())
    }

    /// Root-mean-square level of a captured tap buffer's RAW Float32 samples,
    /// normalized to 0.0...1.0 (a real tap's Float32 samples are nominally
    /// -1.0...1.0 already, so no scaling is applied beyond squaring). Cheap and
    /// allocation-free — walks each channel's raw bytes directly via
    /// `withUnsafeBytes`/`bindMemory`, no intermediate `Data`/array — matching
    /// `rmsOfS16LE`'s discipline. Used for the per-app (T10) meter, whose taps
    /// (``PerAppCaptureCoordinator``/``LocalPlaybackEngine``) deliver tap-native
    /// Float32, same as the whole-system tap.
    ///
    /// Handles BOTH of ``CapturedBuffer/channelData``'s layouts identically:
    /// planar (one `Data` per channel — `channelData.count > 1`, the common case
    /// for a stereo tap: `isInterleaved == false`) and interleaved
    /// (`channelData.count == 1`, one buffer holding every channel's samples back
    /// to back). Every entry's raw Float32 samples are pooled into one running
    /// sum-of-squares over the TOTAL sample count across all entries — for planar
    /// input that is "all channels combined"; for interleaved input the single
    /// entry already contains every channel's samples, so the same pooling gives
    /// the equivalent combined level. There is no per-entry channel count to
    /// average by (``CapturedBuffer`` does not carry channel count), so this is a
    /// single pooled RMS across every sample the buffer holds, not a per-channel
    /// average — the right combined level for a meter either way.
    static func rmsOfFloat32(_ buffer: CapturedBuffer) -> Float {
        var sumSquares: Double = 0
        var sampleCount = 0
        for data in buffer.channelData {
            let count = data.count / MemoryLayout<Float32>.size
            guard count > 0 else { continue }
            data.withUnsafeBytes { raw in
                let p = raw.bindMemory(to: Float32.self)
                for i in 0..<count {
                    let v = Double(p[i])
                    sumSquares += v * v
                }
            }
            sampleCount += count
        }
        guard sampleCount > 0 else { return 0 }
        return Float((sumSquares / Double(sampleCount)).squareRoot())
    }

    // MARK: Transition helper (on queue)

    private func transition(to newState: State) {   // must hold `queue`
        guard newState != _state else { return }
        let old = _state
        _state = newState
        // Telemetry (T2): non-blocking, formats on this (non-RT, queue-confined)
        // thread and hands off to Telemetry's own serial writer — never called
        // from the IOProc/render path (see `handleBuffer`, which never calls
        // `transition`). Every idle/creatingTap/capturing/stopping/failed move
        // funnels through here, so this one call site covers the whole
        // lifecycle for T2's "captureWS transition" line.
        Telemetry.log(.captureWS, "transition", Self.transitionFields(from: old, to: newState))
        onStateChange?(newState)
    }

    /// Fields for the `captureWS`/`transition` telemetry line above: both
    /// state labels, plus — when available — the tap format the new state
    /// carries (`.capturing`) or the failure reason (`.failed`). Enough for
    /// an agent reading the log cold (no repro, days later) to reconstruct
    /// what happened without cross-referencing the source.
    private static func transitionFields(from old: State, to newState: State) -> [String: String] {
        var fields: [String: String] = [
            "from": stateLabel(old),
            "to": stateLabel(newState),
        ]
        if case .capturing(let format) = newState {
            fields["format"] = "\(format.sampleRate)/\(format.channels)"
        }
        if case .failed(let error) = newState {
            fields["reason"] = String(describing: error)
        }
        return fields
    }

    /// Stable string label for a `State`, used only for the telemetry `from`/
    /// `to` fields above. An exhaustive switch so a future new case is a
    /// compile error here instead of silently logging nothing.
    private static func stateLabel(_ state: State) -> String {
        switch state {
        case .idle: return "idle"
        case .creatingTap: return "creatingTap"
        case .capturing: return "capturing"
        case .stopping: return "stopping"
        case .failed: return "failed"
        }
    }
}

// MARK: - Injected seams (protocols)

/// The real captured format read off the tap's ASBD, in neutral terms (no Core
/// Audio types leak so the state machine is testable). "config-follows-tap" reads
/// this; the converter consumes it.
public struct TapFormat: Equatable, Sendable {
    /// The tap's sample rate in Hz (tracks the default output device — often
    /// 44100 or 48000; NEVER assume).
    public var sampleRate: Int
    /// Channel count of the captured stream.
    public var channels: Int
    /// Bits per (per-channel) sample of the captured stream.
    public var bitsPerSample: Int
    /// Whether the captured samples are floating point (a system tap is typically
    /// Float32) vs signed integer.
    public var isFloat: Bool
    /// Whether the captured buffers are interleaved (false = planar/non-interleaved,
    /// N separate channel buffers, which the tap delivers for a stereo mixdown).
    public var isInterleaved: Bool

    public init(
        sampleRate: Int,
        channels: Int,
        bitsPerSample: Int,
        isFloat: Bool,
        isInterleaved: Bool
    ) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.bitsPerSample = bitsPerSample
        self.isFloat = isFloat
        self.isInterleaved = isInterleaved
    }
}

/// One buffer delivered by the tap: the raw captured PCM bytes (in the tap's real
/// format, interleaved or planar per ``TapFormat/isInterleaved``) plus the
/// presentation timestamp derived from the IOProc's `AudioTimeStamp.mHostTime`.
///
/// For a planar/non-interleaved tap, `channelData` holds one `Data` per channel;
/// for interleaved it holds a single element. The converter handles both.
public struct CapturedBuffer: Sendable {
    /// One entry per channel for planar; a single entry for interleaved.
    public var channelData: [Data]
    /// Frames per channel in this buffer.
    public var frameCount: Int
    /// Presentation timestamp of the first frame (from the capture clock).
    public var pts: timespec
    /// The IO cycle's `mSampleTime`, when Core Audio marked it valid.
    public var sampleTime: Double?
    /// The tap's IO counts as of this buffer (see ``TapIOCounters``).
    public var ioCounters: TapIOCounters
    /// Most entries seen waiting in the tap's ``TapDeliveryRing`` since the
    /// previous buffer, and the longest IO block in nanoseconds over the same
    /// span. Zero from a tap that has no ring.
    public var ringMaxDepth = 0
    public var maxIoBlockNanos: Int64 = 0
    /// Whether that ring's memory is pinned in RAM (``TapDeliveryRing/memoryWired``).
    /// False from a tap that has no ring.
    public var ringWired = false

    public init(channelData: [Data], frameCount: Int, pts: timespec,
                sampleTime: Double? = nil, ioCounters: TapIOCounters = TapIOCounters()) {
        self.channelData = channelData
        self.frameCount = frameCount
        self.pts = pts
        self.sampleTime = sampleTime
        self.ioCounters = ioCounters
    }
}

/// Running counts from one tap's IOProc, stamped into every buffer it delivers,
/// so the counts from callbacks that returned early ride on the next buffer that
/// gets through. Cumulative since the tap was created: a rebuilt tap is a new
/// object and starts again from zero.
public struct TapIOCounters: Sendable {
    var callbacks = 0
    var emptyBufferListReturns = 0
    var emptyInterleavedReturns = 0
    var emptyPlanarReturns = 0
    /// Callbacks whose sample time did not move by the previous callback's
    /// frame count (within half a frame).
    var sampleStepAnomalies = 0
    /// `kAudioDeviceProcessorOverload` notifications on the tap's aggregate.
    var overloads = 0
    /// Cycles the tap's ``TapDeliveryRing`` dropped because it was full, and
    /// because they were larger than one of its slots.
    var ringOverflows = 0
    var ringOversize = 0

    public init() {}

    /// The counts added since `base`. When `callbacks` went backwards, `base`
    /// belongs to an earlier tap, so the counts are returned as they stand.
    func since(_ base: TapIOCounters) -> TapIOCounters {
        guard callbacks >= base.callbacks else { return self }
        var delta = TapIOCounters()
        delta.callbacks = callbacks - base.callbacks
        delta.emptyBufferListReturns = emptyBufferListReturns - base.emptyBufferListReturns
        delta.emptyInterleavedReturns = emptyInterleavedReturns - base.emptyInterleavedReturns
        delta.emptyPlanarReturns = emptyPlanarReturns - base.emptyPlanarReturns
        delta.sampleStepAnomalies = sampleStepAnomalies - base.sampleStepAnomalies
        delta.overloads = overloads - base.overloads
        delta.ringOverflows = ringOverflows - base.ringOverflows
        delta.ringOversize = ringOversize - base.ringOversize
        return delta
    }
}

/// The mute mode for the tap (mirrors `CATapMuteBehavior` without leaking the
/// Core Audio type). `.mutedWhenTapped` silences local playback while capturing.
public enum TapMuteBehavior: Sendable {
    case unmuted
    case mutedWhenTapped
}

/// A no-op ``AudioProcessEnumerating``: reports no live processes, so an
/// ``AudioProcessResolver`` built on it always resolves every bundle id to the
/// empty set. Backs ``NativeCaptureCoordinator``'s default ``AudioProcessResolver``
/// — "nothing resolves" — until an AppKit-importing layer injects the real,
/// fully-wired one (T6). `public` (not `internal`) because it backs a default
/// argument value in `NativeCaptureCoordinator`'s `public` convenience init.
public struct EmptyAudioProcessEnumerator: AudioProcessEnumerating {
    public init() {}
    public func enumerateProcesses() -> [RawAudioProcess] { [] }
    public func parentPID(of pid: pid_t) -> pid_t? { nil }
}

/// The Core Audio process-tap seam. The production impl (``CoreAudioSystemTap``)
/// drives `CATapDescription` / `AudioHardwareCreateProcessTap` + an aggregate
/// device; tests inject a fake that pushes ``CapturedBuffer``s on demand.
public protocol SystemAudioTap: AnyObject {
    /// Called with each captured buffer, on the tap's delivery thread (for
    /// ``CoreAudioSystemTap``, the consumer thread of its ``TapDeliveryRing``).
    var onBuffer: (@Sendable (CapturedBuffer) -> Void)? { get set }
    /// Called when the default output device changes (the tap follows it, so its
    /// format may change and it must be recreated).
    var onDefaultDeviceChanged: (@Sendable () -> Void)? { get set }

    /// Create the tap, read its REAL format, build the aggregate device, register
    /// the IOProc, and start it. Returns the tap's real captured format. Throws
    /// ``NativeCaptureError`` on failure (most commonly TCC not granted).
    /// - Parameter excludedProcessObjectIDs: Core Audio process objects to leave
    ///   OUT of the whole-system mix (T4 — apps individually routed elsewhere, or
    ///   user-excluded via Settings). Already resolved to the FULL per-bundle
    ///   process set (main + every child/helper — see
    ///   ``AudioProcessResolver``) by the caller, so no further pid translation
    ///   happens here. Empty = the whole system, unchanged from pre-T4 behavior.
    func createAndStart(muteBehavior: TapMuteBehavior, excludedProcessObjectIDs: Set<AudioObjectID>) throws -> TapFormat

    /// Stop and destroy the IOProc, aggregate device, and tap (in that order).
    /// Idempotent and non-throwing so teardown always completes.
    func teardown()

    /// The `AudioObjectID` whose `kAudioDevicePropertyIOThreadOSWorkgroup`
    /// ('oswg') the engine thread should join (T7) — the AGGREGATE DEVICE this
    /// tap built, and never the default output device it is pinned to. Those two
    /// publish DISTINCT workgroups that do NOT nest (measured during planning:
    /// joining one and then the other returns `EALREADY`), so naming the wrong
    /// one puts the engine thread in a workgroup that has nothing to do with the
    /// cadence actually driving our audio.
    ///
    /// `nil` when there is no live aggregate (not created yet, already torn
    /// down) — the coordinator then simply has nothing to join. Defaulted to
    /// `nil` so a test fake that does not model workgroups needs no
    /// implementation; real hardware behaviour is not assertable hermetically
    /// anyway (plan risk #6).
    var workgroupDeviceID: AudioObjectID? { get }

    /// The output device this tap is currently anchored to, or nil when it isn't
    /// running / can't say. Read by ``NativeCaptureCoordinator`` across a rebuild to
    /// tell whether the tap actually re-anchored onto a DIFFERENT device's clock —
    /// which no rebuild *cause* can be trusted to report, because the default output
    /// device can move inside the window where the old tap is already torn down and
    /// the new one hasn't armed its listener yet. Defaulted to nil so a fake that
    /// doesn't model device identity keeps working (the compare simply abstains).
    var tappedDeviceID: AudioObjectID? { get }

    /// When this tap's IO block last captured a cycle, which can be later than
    /// the last ``onBuffer`` call while the delivery thread is behind. Defaulted
    /// to nil so a fake that does not model it keeps working; the fallback
    /// clock then goes by delivery alone.
    var captureStamp: TapCaptureStamp? { get }
}

public extension SystemAudioTap {
    var workgroupDeviceID: AudioObjectID? { nil }
    var tappedDeviceID: AudioObjectID? { nil }
    var captureStamp: TapCaptureStamp? { nil }
}

/// Monotonic nanoseconds of a tap's last captured cycle, 0 before the first.
/// One aligned heap word with a single writer (the tap's IO block) and any
/// number of readers, the idiom ``NativeCaptureCoordinator``'s
/// `FeedGapTracker` uses: a reader sees the previous value or the new one.
/// A separate object so the coordinator's buffer snapshot can carry it
/// without holding the tap, whose `deinit` tears Core Audio objects down.
public final class TapCaptureStamp: @unchecked Sendable {
    private let nanosPtr: UnsafeMutablePointer<Int64> = {
        let pointer = UnsafeMutablePointer<Int64>.allocate(capacity: 1)
        pointer.initialize(to: 0)
        return pointer
    }()

    init() {}

    deinit { nanosPtr.deallocate() }

    var nanos: Int64 {
        get { nanosPtr.pointee }
        set { nanosPtr.pointee = newValue }
    }
}

/// The audio I/O workgroup seam (T7). Implemented in production by
/// ``EngineIOWorkgroup`` over ``AirPlayEngine``; a spy in tests records the
/// ORDER and COUNT of calls, which is the only part of workgroup behaviour that
/// can be asserted without real Core Audio (plan risk #6).
///
/// The implementation is responsible for getting the call onto the thread that
/// must perform it — `os_workgroup_join`/`leave` act only on the calling thread,
/// and the coordinator's queues are emphatically not that thread.
public protocol AudioIOWorkgroupJoining: Sendable {
    /// Join the audio-carrying thread to `deviceID`'s I/O workgroup.
    func join(deviceID: AudioObjectID)
    /// Drop that thread's current membership, if any. Idempotent.
    func leave()
}

/// The PCM destination — the engine's `write(pcm:pts:)`. Injected so tests spy on
/// forwarded buffers without a real engine/session.
public protocol PCMSink: Sendable {
    /// Forward one buffer of interleaved S16LE / 44100 / 2ch PCM with its `pts`.
    func write(pcm: Data, pts: timespec)

    /// Forward several per-stream buffers sharing one `pts` — what a non-flat
    /// ``WholeSystemEQPlan`` produces, one entry per stream. Batching matters:
    /// the engine processes one shared `pts` per call, so N separate writes would
    /// let simultaneous streams drift apart.
    ///
    /// The default below is a TEST CONVENIENCE, not the real path: it loops
    /// ``write(pcm:pts:)`` per entry so existing fakes keep compiling and keep
    /// recording. ``EngineSink`` overrides it with the genuinely batched call.
    func write(streams: [(pcm: Data, streamId: UInt32)], pts: timespec)
}

extension PCMSink {
    public func write(streams: [(pcm: Data, streamId: UInt32)], pts: timespec) {
        for entry in streams { write(pcm: entry.pcm, pts: pts) }
    }
}

/// Converts a captured buffer (in the tap's real format) to the engine's fixed
/// S16LE / 44100 / 2ch format. Injected so the state machine is testable without
/// AVFoundation. Returns nil if this buffer can't be converted (it is dropped).
public protocol PCMConverting: Sendable {
    func convertToAirPlayPCM(_ buffer: CapturedBuffer) -> Data?

    /// Throttled, delta-gated telemetry flush of this converter's conversion-
    /// failure counters (see `AVFormatConverter`'s implementation). Called by
    /// the whole-system delivery path once per captured buffer — including
    /// buffers whose conversion just FAILED, so a 100%-failing converter still
    /// surfaces its failures. Default: no-op (fakes count nothing).
    func sampleConversionFailuresIfDue()
}

extension PCMConverting {
    public func sampleConversionFailuresIfDue() {}
}

/// Why `AVFormatConverter.convertToAirPlayPCM` dropped a buffer — one case per
/// silent nil-return site, so the previously-invisible failure modes are
/// individually countable (whole-system dropout investigation: a converter
/// failing every buffer was indistinguishable from silence with no cause).
enum ConversionFailureReason: Int, CaseIterable {
    /// `AVAudioConverter`/`AVAudioFormat` construction failed at init (bad tap
    /// format) — every subsequent convert fails here.
    case converterAbsent
    /// The captured buffer carried no frames (`frameCount <= 0`).
    case emptyInput
    /// `AVAudioPCMBuffer` allocation for the input side failed.
    case inputAllocFailed
    /// Interleaved source with no channel-0 data to copy.
    case missingChannelData
    /// Zero/non-finite sample rate — the fail-soft guard against a ratio trap.
    case badSampleRate
    /// `AVAudioPCMBuffer` allocation for the output side failed.
    case outputAllocFailed
    /// `AVAudioConverter.convert` errored or produced zero frames.
    case convertFailed
    /// Converted buffer had no extractable bytes.
    case extractionEmpty

    /// Static literal per case: telemetry field names allocate nothing.
    var telemetryKey: String {
        switch self {
        case .converterAbsent: return "converterAbsent"
        case .emptyInput: return "emptyInput"
        case .inputAllocFailed: return "inputAllocFailed"
        case .missingChannelData: return "missingChannelData"
        case .badSampleRate: return "badSampleRate"
        case .outputAllocFailed: return "outputAllocFailed"
        case .convertFailed: return "convertFailed"
        case .extractionEmpty: return "extractionEmpty"
        }
    }
}

/// The delayed-local-sink fan-out target (T-FANOUT). The whole-system tap feeds
/// the SAME captured audio it hands the engine (``PCMSink/write(pcm:pts:)``) to a
/// second consumer conforming to this, so the Mac's own speakers can play a
/// PTP-delayed copy phase-aligned with the AirPlay receivers ("play everywhere").
/// The concrete ``SyncedLocalSink`` conforms; tests inject a spy. Fed interleaved
/// Float32 at the airplay rate/channel-count (44100 / 2ch) — the coordinator
/// widens the already-converted S16LE airplay PCM, keeping the sink about
/// scheduling, not format bridging (see ``SyncedLocalSink/enqueue(interleavedFrames:frameCount:pts:)``).
public protocol SyncedLocalPCMSink: AnyObject, Sendable {
    func enqueue(interleavedFrames: UnsafePointer<Float>, frameCount: Int, pts: timespec)

    /// The sink's device-native render rate (Hz). The coordinator base-resamples
    /// the 44.1 kHz airplay feed UP to this once before enqueueing, so the ring —
    /// and the sink's `AVAudioEngine` — run at the output device's own rate and
    /// opening the sink never renegotiates it (plan Part B). Defaulted to the
    /// airplay rate so a test spy that doesn't care about rate conversion (its
    /// feed then passes straight through, ratio 1.0) needn't implement it.
    var renderSampleRate: Double { get }

    /// Fan one block with a PER-DEVICE split: the device named by `ownerUID`
    /// gets `sweepFrames`, every other device gets `sweepFreeFrames`. Only the
    /// Bluetooth sink manager implements it, and only a phone-driven sync run
    /// calls it — the gate has to be at the FEED (which buffer enters which
    /// delay line) rather than at the output, because each Bluetooth sink's
    /// delay line is exactly the quantity the run is measuring. Default:
    /// ignore the split and take the sweep-carrying feed, which is what every
    /// single-consumer sink should do with it.
    func enqueue(sweepFrames: UnsafePointer<Float>, sweepFreeFrames: UnsafePointer<Float>,
                 frameCount: Int, pts: timespec, ownerUID: String?)
}

extension SyncedLocalPCMSink {
    var renderSampleRate: Double { Double(PCMFormat.airplay.sampleRate) }

    public func enqueue(sweepFrames: UnsafePointer<Float>, sweepFreeFrames: UnsafePointer<Float>,
                        frameCount: Int, pts: timespec, ownerUID: String?) {
        enqueue(interleavedFrames: sweepFrames, frameCount: frameCount, pts: pts)
    }
}

/// ``SyncedLocalSink`` already exposes exactly this shape — both the AVFoundation
/// and the inert fallback variant — so conformance is declaration-only.
extension SyncedLocalSink: SyncedLocalPCMSink {}

/// A streaming, fixed-ratio 4-point cubic (Catmull-Rom) resampler for the
/// synced-local fan-out's ONE base-rate conversion: the 44.1 kHz airplay feed →
/// the sink's device-native render rate, done before the ring (T3 Part B).
///
/// Distinct from ``FractionalResampler`` on purpose. That one is the sink's ppm
/// DRIFT corrector — its ratio stays ≈ 1 under a PI loop and it is clamped to
/// [0.5, 2.0], a range base conversion up to 96/176.4/192 kHz would exceed. This
/// one takes a FIXED ratio spanning every real output rate and does no drift
/// work, keeping the two concerns separate (plan: keep the `FractionalResampler`
/// a 1 ± ppm drift corrector only; base conversion must not run through it). The
/// Catmull-Rom kernel is the same math the phase-lock spike validated
/// (`dev/notes/phase-lock-spike-findings.md`).
///
/// Sync-critical interpolator property: at the stream start (`frac == 0`) the
/// cubic collapses to the first input frame, so `output[0] == input[0]` exactly,
/// and thereafter output frame `n` samples the input at position `n · ratio`.
/// There is NO whole-sample group delay to compensate, so the caller anchors
/// ring-sample-0 to the input `pts` unchanged (no `SyncTiming` delay term for the
/// base resample).
///
/// Streaming across delivery buffers: the 4-tap register and the fractional phase
/// carry between ``resample(input:frameCount:)`` calls, so block boundaries are
/// seamless. Single-consumer (the tap delivery thread), like the ring it feeds.
final class SyncedLocalBaseResampler {

    let channelCount: Int
    /// Input frames consumed per output frame = `inputRate / outputRate`.
    let ratio: Double
    /// Input and output rates match → the feed passes through untouched.
    let isIdentity: Bool

    /// 4 taps (`d0..d3`) of `channelCount` interleaved samples each; carries the
    /// interpolation window across buffers.
    private var taps: [Float]
    private var frac: Double = 0
    private var primed = false

    init(inputRate: Double, outputRate: Double, channelCount: Int) {
        let cc = max(1, channelCount)
        self.channelCount = cc
        let inR = (inputRate.isFinite && inputRate > 0) ? inputRate : Double(PCMFormat.airplay.sampleRate)
        let outR = (outputRate.isFinite && outputRate > 0) ? outputRate : inR
        let r = inR / outR
        self.ratio = r
        self.isIdentity = abs(r - 1.0) < 1e-12
        self.taps = [Float](repeating: 0, count: 4 * cc)
    }

    /// Resample `frameCount` interleaved input frames (buffer length ≥
    /// `frameCount · channelCount`) to freshly-returned interleaved output at the
    /// output rate. Empty only when the very first call can't prime — a first
    /// block shorter than the 3-frame lookahead, which real converter blocks never
    /// are (guarded so a pathological tiny first buffer drops rather than traps).
    func resample(input: UnsafePointer<Float>, frameCount: Int) -> [Float] {
        let cc = channelCount
        guard frameCount > 0 else { return [] }
        if isIdentity {
            return Array(UnsafeBufferPointer(start: input, count: frameCount * cc))
        }

        // Upper bound on outputs producible from this block (see class note): the
        // loop always exhausts the input (`break outer`) before hitting this cap,
        // so no input frame is ever dropped; the tail is trimmed after.
        let maxOutFrames = Int((Double(frameCount) / ratio).rounded(.up)) + 4
        var out = [Float](repeating: 0, count: maxOutFrames * cc)
        var produced = 0

        out.withUnsafeMutableBufferPointer { ob in
            guard let obase = ob.baseAddress else { return }
            taps.withUnsafeMutableBufferPointer { tp in
                guard let d0 = tp.baseAddress else { return }
                let d1 = d0 + cc, d2 = d0 + 2 * cc, d3 = d0 + 3 * cc
                var inIdx = 0

                // Prime once: d0 = 0 (implicit pre-start history), d1/d2/d3 = the
                // first three input frames. `output[0]` then collapses to d1 =
                // input[0] at frac 0 — the exact-anchor property.
                if !primed {
                    guard frameCount >= 3 else { return }
                    for ch in 0..<cc {
                        d0[ch] = 0
                        d1[ch] = input[ch]
                        d2[ch] = input[cc + ch]
                        d3[ch] = input[2 * cc + ch]
                    }
                    inIdx = 3
                    frac = 0
                    primed = true
                }

                outer: while produced < maxOutFrames {
                    // Advance the window until frac ∈ [0, 1). If the block runs out
                    // mid-advance, stop and preserve the register + frac for the
                    // next call (seamless resume, no extrapolation past the taps).
                    while frac >= 1.0 {
                        if inIdx >= frameCount { break outer }
                        let src = inIdx * cc
                        for ch in 0..<cc {
                            d0[ch] = d1[ch]; d1[ch] = d2[ch]; d2[ch] = d3[ch]
                            d3[ch] = input[src + ch]
                        }
                        inIdx += 1
                        frac -= 1.0
                    }
                    let f = Float(frac)
                    let dst = obase + produced * cc
                    for ch in 0..<cc {
                        let x0 = d0[ch], x1 = d1[ch], x2 = d2[ch], x3 = d3[ch]
                        let a = -0.5 * x0 + 1.5 * x1 - 1.5 * x2 + 0.5 * x3
                        let b = x0 - 2.5 * x1 + 2.0 * x2 - 0.5 * x3
                        let c = -0.5 * x0 + 0.5 * x2
                        dst[ch] = ((a * f + b) * f + c) * f + x1
                    }
                    produced += 1
                    frac += ratio
                }
            }
        }

        out.removeLast((maxOutFrames - produced) * cc)
        return out
    }
}

/// Every way native capture can fail, shaped so a UI can render an actionable
/// message and the state machine can surface it.
public enum NativeCaptureError: Error, Equatable, Sendable {
    /// The process tap could not be created — on first run this almost always
    /// means the system-audio-recording (TCC) permission has not been granted.
    case tapCreationFailed(reason: String)
    /// The aggregate device pinning the tap to the default output could not be
    /// created (device disappeared mid-setup, or a HAL error).
    case aggregateDeviceFailed(reason: String)
    /// The tap's format could not be read.
    case formatReadFailed(reason: String)
    /// The default output device was lost and could not be replaced (capture
    /// cannot continue).
    case deviceLost(reason: String)
    /// The running macOS version predates the process-tap API entirely (< 14.2),
    /// so capture cannot start no matter what permission is granted. Distinct
    /// from `.tapCreationFailed` — that case is for a tap that COULD exist on
    /// this OS but didn't (usually a TCC denial); this one means the API isn't
    /// present at all, so permission advice would be actively wrong.
    case osUnsupported(minimum: String)

    /// Whether a fresh `start()` is expected to be worth retrying without user
    /// action (T16, E10 — the whole-system-tap `.failed` retry NativeBackend
    /// drives off `onStateChange`). Mirrors `PerAppCaptureError.isRetryable`'s
    /// exact split: every case except `.osUnsupported` describes a plausibly
    /// transient condition (a HAL hiccup building the tap/aggregate, the
    /// default output device disappearing mid-setup, a bad ASBD read) that a
    /// bounded backoff retry can recover from once the transient condition
    /// clears — an OS-version gate never resolves itself no matter how many
    /// times `start()` is retried, so permission advice (or a retry) would be
    /// actively wrong there.
    public var isRetryable: Bool {
        if case .osUnsupported = self { return false }
        return true
    }

    /// A human-readable, UI-renderable description of the failure and its remedy.
    /// The case name alone, for analytics. Deliberately NOT
    /// `String(describing:)`: every case but `.osUnsupported` carries a raw
    /// `reason` string straight from Core Audio, and PRODUCT.md's Data
    /// Collection fence allows enum-like strings only.
    public var kind: String {
        switch self {
        case .tapCreationFailed: return "tap_creation_failed"
        case .aggregateDeviceFailed: return "aggregate_device_failed"
        case .formatReadFailed: return "format_read_failed"
        case .deviceLost: return "device_lost"
        case .osUnsupported: return "os_unsupported"
        }
    }

    public var userMessage: String {
        switch self {
        case .tapCreationFailed:
            return "Couldn't start audio capture. Grant system-audio recording "
                + "permission in System Settings ▸ Privacy & Security ▸ Screen & "
                + "System Audio Recording, then try again."
        case .aggregateDeviceFailed:
            return "Couldn't set up audio capture for the current output device."
        case .formatReadFailed:
            return "Couldn't read the audio device's format."
        case .deviceLost:
            return "The audio output device was disconnected."
        case .osUnsupported(let minimum):
            return "Audio capture requires macOS \(minimum) or newer. "
                + "Please update macOS to use this feature."
        }
    }
}

// MARK: - Production seams (Core Audio + AVFoundation)
//
// These are compiled only where AudioToolbox is available (macOS). The unit test
// suite exercises the state machine through fakes and never touches them.

#if canImport(AudioToolbox)

/// The engine as a ``PCMSink``: forwards straight to
/// ``AirPlayEngine/AirPlayEngine/write(pcm:pts:)`` (nonisolated, fire-and-forget).
///
/// LIVE BUG (2026-07-26): this is the WHOLE-SYSTEM (stream 0) write path, and it
/// had ZERO backpressure visibility — `NativeBackend.sampleWriteBacklogIfDue()`
/// (the diagnostic that reads `engine.writeBacklogSnapshot()` and logs
/// `write_backlog_drop` when the engine's per-stream backpressure guard actually
/// discards a write) is called ONLY from the per-app mixer's `onMixedBuffer`
/// (stream ≥ 1). A session with no active `.device`-routed app therefore had
/// this diagnostic never fire at all, so a genuine engine-side drop on stream 0
/// was indistinguishable from a healthy stream: no rebuild, no error, no
/// telemetry anywhere — audio simply stopped. `EngineSink` now samples its OWN
/// backlog on the SAME throttled cadence, so stream 0 gets this visibility
/// whether or not any per-app stream exists.
///
/// `final class` (not the original `struct`) so this per-instance counter state
/// is a stored reference, not copied — `EngineSink` is constructed once and held
/// by ``NativeCaptureCoordinator``. `@unchecked Sendable`: for captured audio
/// `write(pcm:pts:)` runs on the consumer thread of the tap's
/// ``TapDeliveryRing`` (one per tap, serial within a tap), so the counter
/// needs no lock — the same single-caller discipline this file already uses
/// for e.g. `machToMonotonicOffsetNanos`.
final class EngineSink: PCMSink, @unchecked Sendable {
    let engine: AirPlayEngine
    init(engine: AirPlayEngine) { self.engine = engine }

    /// Sample interval and delta-gating: identical to
    /// `NativeBackend.sampleWriteBacklogIfDue()` — see that doc for why 500 and
    /// why only on a genuine change to `droppedWrites`.
    private static let backlogSampleInterval = 500
    private var backlogSampleCounter = 0
    private var lastReportedDroppedWrites: UInt64 = 0

    /// Write-CADENCE sampling (T-ENG-CADENCE-1, whole-system-dropout
    /// investigation): the mirror image of the backlog counters above, for
    /// `writeCadenceSnapshot()` instead of `writeBacklogSnapshot()`. Its own
    /// independent counter/baseline, same `backlogSampleInterval` — see
    /// `NativeBackend.sampleWriteCadenceIfDue()`'s doc for the shape this
    /// copies and why the per-app mixer's sampler alone couldn't cover this
    /// (stream 0) path.
    private var cadenceSampleCounter = 0
    private var lastReportedCadenceDeficitSeconds: Double = 0
    private var lastReportedCadenceOverrunSeconds: Double = 0

    func write(pcm: Data, pts: timespec) {
        engine.write(pcm: pcm, pts: pts)
        sampleWriteBacklogIfDue()
        sampleWriteCadenceIfDue()
    }

    /// The real batched write (per-device EQ): one engine call carrying every
    /// stream against a shared `pts`, so the EQ'd streams stay phase-aligned
    /// with each other and with stream 0. Samples the same two counters — one
    /// call is one write from the backlog/cadence diagnostics' point of view.
    func write(streams: [(pcm: Data, streamId: UInt32)], pts: timespec) {
        engine.write(streams: streams, pts: pts)
        sampleWriteBacklogIfDue()
        sampleWriteCadenceIfDue()
    }

    private func sampleWriteBacklogIfDue() {
        backlogSampleCounter &+= 1
        guard backlogSampleCounter % Self.backlogSampleInterval == 0 else { return }
        let snap = engine.writeBacklogSnapshot()
        guard snap.droppedWrites != lastReportedDroppedWrites else { return }
        let delta = snap.droppedWrites &- lastReportedDroppedWrites
        lastReportedDroppedWrites = snap.droppedWrites
        Telemetry.log(.captureWS, "write_backlog_drop", [
            "path": "wholeSystem",
            "droppedTotal": String(snap.droppedWrites),
            "droppedDelta": String(delta),
            "maxInFlightSeconds": String(format: "%.3f", snap.maxInFlightSeconds),
            "streamsTracked": String(snap.streamsTracked),
        ])
    }

    /// Mirrors `NativeBackend.sampleWriteCadenceIfDue()` exactly (own counter,
    /// own last-reported baseline, same `backlogSampleInterval`, same
    /// deficit-OR-overrun delta-gate) so the whole-system (stream 0) write
    /// path gets the identical `write_cadence_drift` visibility the per-app
    /// mixer path already has — closing the gap D3 flagged: a whole-system-
    /// only session (no active `.device` route) never drove the per-app
    /// sampler's trigger (`onMixedBuffer`) at all. `path: "wholeSystem"`
    /// distinguishes this call site from the per-app one's `path: "perApp"`
    /// in the same event.
    private func sampleWriteCadenceIfDue() {
        cadenceSampleCounter &+= 1
        guard cadenceSampleCounter % Self.backlogSampleInterval == 0 else { return }
        let snap = engine.writeCadenceSnapshot()
        guard snap.deficitSeconds != lastReportedCadenceDeficitSeconds
            || snap.overrunSeconds != lastReportedCadenceOverrunSeconds else { return }
        let deficitDelta = snap.deficitSeconds - lastReportedCadenceDeficitSeconds
        let overrunDelta = snap.overrunSeconds - lastReportedCadenceOverrunSeconds
        lastReportedCadenceDeficitSeconds = snap.deficitSeconds
        lastReportedCadenceOverrunSeconds = snap.overrunSeconds
        Telemetry.log(.captureWS, "write_cadence_drift", [
            "path": "wholeSystem",
            "writeCount": String(snap.writeCount),
            // THE drift number — deficit and overrun are one-sided sums that
            // both inflate under ordinary jitter; only their difference is real.
            "netDriftTotalSeconds": String(format: "%.3f", snap.netDriftSeconds),
            "netDriftDeltaSeconds": String(format: "%.3f", deficitDelta - overrunDelta),
            "deficitTotalSeconds": String(format: "%.3f", snap.deficitSeconds),
            "deficitDeltaSeconds": String(format: "%.3f", deficitDelta),
            "overrunTotalSeconds": String(format: "%.3f", snap.overrunSeconds),
            "overrunDeltaSeconds": String(format: "%.3f", overrunDelta),
            "lastGapSeconds": String(format: "%.4f", snap.lastGapSeconds),
            // Pauses, sleeps and tap rebuilds — kept out of the drift totals.
            "stalledTotalSeconds": String(format: "%.3f", snap.stalledSeconds),
            "stallCount": String(snap.stallCount),
            // How much of the deficit is the ENGINE's own drop site (writes the
            // backpressure guard refused) rather than a slow producer.
            "refusedWrites": String(snap.refusedWrites),
            "refusedTotalSeconds": String(format: "%.3f", snap.refusedSeconds),
        ])
    }
}

/// The engine as the ``AudioIOWorkgroupJoining`` target (T7): both calls hand off
/// to ``AirPlayEngine``, which marshals them onto its engine thread — the thread
/// that actually encodes/encrypts/sends our audio, and therefore the thread whose
/// membership matters. Fire-and-forget, exactly like ``EngineSink``: neither edge
/// is something the capture coordinator can meaningfully wait on or recover from,
/// and a failure degrades us to plain `.userInteractive` QoS rather than breaking
/// capture.
struct EngineIOWorkgroup: AudioIOWorkgroupJoining {
    let engine: AirPlayEngine
    func join(deviceID: AudioObjectID) { engine.joinIOWorkgroup(deviceID: UInt32(deviceID)) }
    func leave() { engine.leaveIOWorkgroup() }
}

/// Stand-in tap for macOS 14.0–14.1, where the process-tap API doesn't exist.
/// `createAndStart` throws immediately, so the coordinator lands in `.failed`
/// with a user-visible message instead of crashing.
final class UnavailableSystemTap: SystemAudioTap, @unchecked Sendable {
    var onBuffer: (@Sendable (CapturedBuffer) -> Void)?
    var onDefaultDeviceChanged: (@Sendable () -> Void)?

    func createAndStart(muteBehavior: TapMuteBehavior, excludedProcessObjectIDs: Set<AudioObjectID>) throws -> TapFormat {
        throw NativeCaptureError.osUnsupported(minimum: "14.2")
    }

    func teardown() {}
}

/// Pure compare-before-rebuild decision for the capture taps' Core Audio property
/// listeners, split out from the live HAL reads so the DECISION — the part that is
/// easy to get subtly wrong and the part that actually breaks the storm — is
/// unit-testable without mocking Core Audio (the same pure/live split
/// ``AppRouteMixer``'s sample math uses). Both ``CoreAudioSystemTap`` and
/// ``PerAppCaptureCoordinator``'s `CoreAudioProcessTap` call these from inside
/// their listener blocks AFTER reading the current device/rate live; the tap
/// rebuilds only when a call returns `true`. The live reads stay a thin,
/// hard-to-unit-test wrapper around this.
///
/// ## The storm these guards break (confirmed by live graph analysis)
/// Every live tap pins its private aggregate to the SAME physical output device,
/// so any one tap's teardown+rebuild can perturb that shared device and re-fire
/// these listeners on every OTHER live tap. Without a changed-value guard each of
/// those no-op notifications triggers a full rebuild, which perturbs the device
/// again — a self-sustaining live-lock (the diagnosed "coreaudiod pinned at high
/// CPU while audio plays"). Comparing the freshly-read value against what the tap
/// is already built on drops the no-op notifications and cuts the feedback loop.
/// This is STRUCTURAL, not a debounce: a debounce alone would still eventually
/// fire on a no-op change.
enum TapRebuildDecision {
    /// Device-identity guard (whole-system + per-app default-device listeners):
    /// rebuild only when the freshly-read default output device differs from the
    /// one the tap is pinned to. A failed live read (`nil`) is treated as "changed"
    /// (returns `true`): a failed read is not evidence of "no change," and the
    /// rebuild path handles a subsequently-failing device resolve via its own error
    /// path — so a `nil` current ID must NOT be treated as equal to a tracked ID
    /// and must NOT suppress the fire.
    static func shouldRebuild(currentDeviceID: AudioObjectID?, trackedDeviceID: AudioObjectID) -> Bool {
        guard let currentDeviceID else { return true }
        return currentDeviceID != trackedDeviceID
    }

    /// Nominal-sample-rate guard (per-app tap only — the whole-system tap has no
    /// rate listener): rebuild only when the tapped device's freshly-read nominal
    /// rate, rounded to `Int` to match how ``TapFormat/sampleRate`` is itself
    /// computed (`Int(mSampleRate.rounded())`), differs from the rate the tap is
    /// currently running at. This deliberately compares the RATE, not device
    /// identity — a silent-tap rate renegotiation happens with the device UID
    /// UNCHANGED, the exact case the identity guard cannot catch, so comparing
    /// identity here would silently reintroduce the silent-tap bug the rate
    /// listener exists to fix. A failed live read (`nil`) is treated as "changed"
    /// (returns `true`), same rule as the device guard.
    static func shouldRebuild(currentRate: Double?, trackedRateInt: Int) -> Bool {
        guard let currentRate else { return true }
        return Int(currentRate.rounded()) != trackedRateInt
    }
}

/// Pure "effective capture device" resolver — spike caveat A1
/// (`dev/spikes/aggregate-device/SPIKE-REPORT.md` §3). An aggregate device
/// cannot nest inside another aggregate: once the PUBLIC "Audiout" aggregate
/// (``AggregateOutputDevice/productUID``) is the default output, building the
/// PRIVATE tap-capture aggregate (`CoreAudioSystemTap.createAggregate`) on top
/// of it returns `noErr` but yields a ZOMBIE (0 output channels, nominal rate
/// 0.0) that silently captures nothing — the all-zero-tap family this repo has
/// been bitten by. So when the default output IS our public aggregate, resolve
/// THROUGH to the real device it wraps (its main sub-device) and pin the
/// tap-aggregate there; every other default passes through UNCHANGED, so the
/// capture topology is byte-identical to today for every non-aggregate default.
///
/// This MUST feed BOTH the tap-aggregate build AND the compare-before-rebuild
/// guard that ``DefaultOutputDeviceMonitor`` runs for each tap (the monitor
/// reads the RAW default, so each tap's `tracked` closure reconciles against
/// this resolver): pin one but compare the other and the guard reads
/// current=aggregate ≠ tracked=real-device on every notification and
/// rebuild-storms forever.
///
/// Pure (closures for the two CoreAudio reads) so T6 can unit-test both branches
/// — our-UID → sub-device, normal device → identity — with no CoreAudio, and
/// kept OUT of `CoreAudioSystemTap`'s `@available(macOS 14.2, *)` gate so it is
/// testable at the package's macOS 14 floor. If the default is our aggregate but
/// its main sub-device can't be read, it falls back to the default unchanged —
/// the same "can't prove otherwise, don't invent a device" safety the rebuild
/// guards use; the resolver stays deterministic either way, so the two wired
/// sites still agree and the listener never storms.
enum EffectiveCaptureDevice {
    static func resolve(
        default defaultDevice: AudioObjectID,
        uidOf: (AudioObjectID) -> String?,
        mainSubDeviceOf: (AudioObjectID) -> AudioObjectID?
    ) -> AudioObjectID {
        guard uidOf(defaultDevice) == AggregateOutputDevice.productUID,
              let sub = mainSubDeviceOf(defaultDevice) else {
            return defaultDevice
        }
        return sub
    }
}

/// The one process-wide ``DefaultOutputDeviceMonitor`` both capture taps
/// subscribe to (one owning component per shared resource, instead of every
/// tap installing its own pair of HAL
/// property listeners on the same system object and the same device).
///
/// razor: a lazily-created shared instance rather than constructor injection
/// from `NativeBackend`, because both taps are built by a default factory
/// closure inside their own coordinator — there is no dependency path down from
/// the composition root to reach them. Upgrade path: add a `monitor:` parameter
/// to ``NativeCaptureCoordinator``'s and ``PerAppCaptureCoordinator``'s public
/// inits, thread one instance from `NativeBackend`, and leave this holder as the
/// default argument only. Nothing calls `stop()`: the monitor is watcher-only and
/// process-lifetime by design, and its two listeners cost nothing while idle.
@available(macOS 14.2, *)
enum SharedDefaultOutputMonitor {
    static let instance = DefaultOutputDeviceMonitor()
}

/// The real Core Audio process tap (adapted from `dev/audiocap/TapEngine.swift`,
/// read-only reference). Creates a whole-system stereo-mixdown `CATapDescription`,
/// reads its true ASBD, builds a private aggregate device pinned to the default
/// output device, registers a realtime IOProc, and delivers buffers with a `pts`
/// taken from the IOProc's `AudioTimeStamp.mHostTime`.
///
/// It also subscribes to ``DefaultOutputDeviceMonitor`` so the coordinator can
/// recreate the tap when the default output device changes identity, or when the
/// device this tap is pinned to renegotiates its nominal sample rate in place.
///
/// NOT `kAudioHardwarePropertyDefaultSystemOutputDevice` — that selector names the
/// alert-sound device (System Preferences ▸ Sound ▸ "Play sound effects through"),
/// which is frequently NOT the device actually rendering audio. Pinning the
/// aggregate's sub-device to it silently taps the wrong hardware — the tap reports
/// success and the pipeline runs, but it captures near-silence because nothing
/// deliberately plays through the alert device. This selector was copied verbatim
/// from the `dev/audiocap/TapEngine.swift` reference sample; keep it pinned to
/// `DefaultOutputDevice` (the actual current output) everywhere below.
///
/// `AudioHardwareCreateProcessTap`/`AudioHardwareDestroyProcessTap` are macOS
/// 14.2+ (the package floor is 14.0); on 14.0–14.1 the coordinator gets an
/// ``UnavailableSystemTap`` instead.
@available(macOS 14.2, *)
final class CoreAudioSystemTap: SystemAudioTap, @unchecked Sendable {

    var onBuffer: (@Sendable (CapturedBuffer) -> Void)?
    var onDefaultDeviceChanged: (@Sendable () -> Void)?

    private let name: String
    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var tapDescription: CATapDescription?
    private var format = TapFormat(
        sampleRate: 44100, channels: 2, bitsPerSample: 32, isFloat: true, isInterleaved: false)
    private var tappedOutputDeviceID: AudioObjectID = kAudioObjectUnknown

    /// The device this tap is anchored to (``SystemAudioTap/tappedDeviceID``), or nil
    /// before `createAndStart` resolved one / after `teardown()` cleared it.
    var tappedDeviceID: AudioObjectID? {
        let id = tappedOutputDeviceID
        return id == kAudioObjectUnknown ? nil : id
    }

    /// The process-wide default-output watcher this tap observes through, and the
    /// handle for its one subscription (nil until `createAndStart`, and again
    /// after `teardown()`).
    private let monitor: DefaultOutputDeviceMonitor
    private var monitorToken: DefaultOutputDeviceMonitor.SubscriptionToken?

    /// D2 telemetry ONLY (whole-system-dropout investigation, see
    /// `aggregate_create`/`aggregate_destroy`): the correlation id for the
    /// CURRENT aggregate, so `teardown()`'s `aggregate_destroy` line can be
    /// matched back to the `aggregate_create` line that made it. Set in
    /// `createAggregate()`, cleared in `teardown()` — mirrors
    /// `tappedOutputDeviceID`'s own set/clear discipline.
    private var lastAggregateUID: String?

    /// D2 telemetry ONLY: the pending ~250ms delayed nominal-rate read for
    /// the CURRENT aggregate, if any (`scheduleDelayedRateTelemetry`).
    /// Cancelled and cleared in `teardown()`, mirroring
    /// `PerAppCaptureCoordinator.membershipDiffWork`'s cancellable-
    /// `DispatchWorkItem` pattern, so a stale read can never fire once this
    /// tap's aggregate is gone and never leaks a work item.
    private var delayedRateTelemetryWork: DispatchWorkItem?

    /// D2 telemetry ONLY: a dedicated queue for the delayed read above —
    /// never the RT IOProc thread, never `NativeCaptureCoordinator`'s own
    /// state queue (which is what calls `createAggregate()`/`teardown()`),
    /// so this diagnostic read can neither block nor be blocked by either.
    private static let telemetryQueue = DispatchQueue(
        label: "com.audiout.native.capture.telemetry", qos: .utility)

    /// Per-instance mach→CLOCK_MONOTONIC rebase offset (see `timespec(machNanos:offset:)`
    /// below). Resampled once at `startIOProc()` (i.e. every tap create/recreate,
    /// not once per process) and thereafter mutated ONLY from inside the IOProc
    /// block, which Core Audio dispatches serially onto `queue` in `startIOProc()`
    /// — so no lock is needed on this RT-adjacent path, matching this file's
    /// queue-confinement discipline elsewhere.
    private var machToMonotonicOffsetNanos: Int64 = 0

    /// Diagnostic IO counts and the previous callback's sample time and frame
    /// count. Touched only inside the IOProc block, which runs serially on this
    /// tap's own queue, so no lock (same confinement as the offset above).
    private var ioCounters = TapIOCounters()
    private var lastIOSampleTime: Double?
    private var lastIOFrameCount: Int?

    /// Carries each IO cycle from the IO block to this tap's consumer thread
    /// (see the policy at `startIOProc`). Built and started in `startIOProc`,
    /// stopped and dropped in `teardown()`.
    private var deliveryRing: TapDeliveryRing?

    /// Processor overloads reported on this tap's aggregate. Written by the
    /// overload listener on `telemetryQueue` and read by the IOProc, so it is
    /// one aligned heap word rather than a stored property, the idiom the
    /// coordinator's `FeedGapTracker` uses for the same cross-thread case.
    private let overloadCountPtr: UnsafeMutablePointer<Int> = {
        let pointer = UnsafeMutablePointer<Int>.allocate(capacity: 1)
        pointer.initialize(to: 0)
        return pointer
    }()
    private var overloadListener: AudioObjectPropertyListenerBlock?

    /// Written by the IO block for every cycle it hands to the ring, accepted
    /// or dropped, so the coordinator's fallback clock knows Core Audio is
    /// still capturing while the ring's consumer is behind.
    let captureStamp: TapCaptureStamp? = TapCaptureStamp()

    /// Overloads counted since the last `tap_io_overload` line. `telemetryQueue`
    /// only. A separate object so the delayed line still logs if this tap is
    /// released before it fires.
    private final class OverloadWindow: @unchecked Sendable { var count = 0 }
    private let overloadWindow = OverloadWindow()

    private static var overloadAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioDeviceProcessorOverload,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
    }

    /// T7: the AGGREGATE device's id, which is the object publishing the I/O
    /// workgroup the engine thread should join — deliberately NOT
    /// `tappedOutputDeviceID`. The default output device publishes a different,
    /// non-nesting workgroup; joining it instead would put the engine thread in the
    /// wrong one and make the (correct) later join return `EALREADY`. Same class of
    /// fact as the `DefaultOutputDevice`-vs-`DefaultSystemOutput` selector this file
    /// documents at length above: easy to "simplify" into the wrong object.
    ///
    /// `nil` before `createAggregate()` succeeds and again after `teardown()`, so a
    /// caller reading it mid-teardown gets "nothing to join" rather than a stale id.
    var workgroupDeviceID: AudioObjectID? {
        aggregateID == kAudioObjectUnknown ? nil : aggregateID
    }

    /// `monitor` defaults to the process-wide ``SharedDefaultOutputMonitor`` —
    /// the parameter exists so the hermetic suite can hand in a monitor built
    /// over a fake HAL.
    init(name: String, monitor: DefaultOutputDeviceMonitor = SharedDefaultOutputMonitor.instance) {
        self.name = name
        self.monitor = monitor
    }

    /// Backstop against leaking a system-wide process tap / aggregate device if
    /// this tap is dropped without an explicit `teardown()` — e.g. a partial
    /// `createAndStart` failure where the caller drops us, or a coordinator
    /// deallocated mid-capture. `teardown()` is idempotent and guards each object
    /// id, so a double teardown is safe.
    deinit {
        teardown()
        overloadCountPtr.deallocate()
    }

    func createAndStart(muteBehavior: TapMuteBehavior, excludedProcessObjectIDs: Set<AudioObjectID>) throws -> TapFormat {
        // Connect-latency diagnosis: brackets whole-system capture setup (tap +
        // aggregate + IOProc + rate reconciliation) — read alongside NativeBackend's
        // "connect_requested"/"connect_addoutput_*" telemetry to see whether this
        // app's own setup, vs. the AirPlay receiver's negotiation, vs. the sync
        // pre-roll, is where a slow connect's time actually goes.
        Telemetry.log(.captureWS, "create_and_start_begin")
        do {
            try createTapAndReadFormat(muteBehavior: muteBehavior, excludedProcessObjectIDs: excludedProcessObjectIDs)
            try createAggregate()
            try startIOProc()
            // The format read from `kAudioTapPropertyFormat` above was taken on the
            // BARE tap, before it joined the aggregate. The buffers the IOProc
            // actually delivers arrive on the AGGREGATE's clock, which can differ —
            // correct `format`/`asbd` to that real rate NOW, before the converter is
            // ever built from it (see `reconcileFormatWithAggregate`). Ordered after
            // `startIOProc` (aggregate live, rate settled) and before the monitor
            // subscription so its compare-before-rebuild uses the corrected rate.
            reconcileFormatWithAggregate()
            subscribeToDefaultOutput()
        } catch {
            // Any step after the tap/aggregate was created leaves live system
            // objects; tear them down before propagating so we never orphan a
            // process tap or aggregate device on a partial failure.
            teardown()
            throw error
        }
        Telemetry.log(.captureWS, "create_and_start_done", ["rate": "\(format.sampleRate)"])
        return format
    }

    // MARK: Tap creation + ASBD read

    private func createTapAndReadFormat(muteBehavior: TapMuteBehavior, excludedProcessObjectIDs: Set<AudioObjectID>) throws {
        // COLD-PROMPT GUARD (see ``SystemAudioCaptureTCC``): creating the tap is
        // what surfaces the macOS audio-capture prompt. Never do that
        // automatically — only the Setup screen's explicit "Allow…" may. If the
        // grant isn't already in place, refuse so a launch-time capture attempt
        // (a restored AirPlay selection) can't prompt cold.
        let granted = SystemAudioCaptureTCC.isGranted()
        // Telemetry (T2): the gate result itself, both outcomes — runs once
        // per tap creation/recreation, before the IOProc exists, never on the
        // RT delivery thread.
        Telemetry.log(.permission, "gate_check", [
            "site": "NativeCaptureCoordinator",
            "granted": granted ? "true" : "false",
        ])
        guard granted else {
            throw NativeCaptureError.tapCreationFailed(
                reason: "audio capture not authorized — awaiting the Setup grant")
        }
        // Whole-system stereo mixdown, excluding apps that are individually
        // routed elsewhere or user-excluded (T4 — avoids the double-send bug:
        // a routed app's audio going to its own destination AND leaking into
        // this system mix). The caller has already resolved each excluded
        // bundle id to its FULL Core Audio process-object set (main + every
        // child/helper, via ``AudioProcessResolver``) — no pid translation
        // needed here. Empty exclusion set = the whole system, unchanged.
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: Array(excludedProcessObjectIDs))
        desc.uuid = UUID()
        desc.muteBehavior = muteBehavior == .mutedWhenTapped ? .mutedWhenTapped : .unmuted
        self.tapDescription = desc

        var newTapID: AudioObjectID = kAudioObjectUnknown
        let err = AudioHardwareCreateProcessTap(desc, &newTapID)
        guard err == noErr else {
            throw NativeCaptureError.tapCreationFailed(reason: "AudioHardwareCreateProcessTap \(err)")
        }
        self.tapID = newTapID

        // Read the ACTUAL format — never assume 48k/2ch (config-follows-tap).
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var asbd = AudioStreamBasicDescription()
        let fErr = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &asbd)
        guard fErr == noErr else {
            throw NativeCaptureError.formatReadFailed(reason: "read kAudioTapPropertyFormat \(fErr)")
        }
        // Guard the sample rate before it reaches `Int(asbd.mSampleRate.rounded())`:
        // a misbehaving driver can hand back NaN/±inf, and `Int(Float.nan)` TRAPS
        // in Swift (mirrors `SystemOutputVolume.volumeInt(fromScalar:)`'s rationale).
        // A zero/negative rate is just as poisonous downstream — it makes the
        // converter's resample ratio infinite and its `AVAudioFrameCount`
        // conversion trap. Fail loud into `.formatReadFailed` instead.
        guard asbd.mSampleRate.isFinite, asbd.mSampleRate > 0 else {
            throw NativeCaptureError.formatReadFailed(
                reason: "invalid tap sample rate \(asbd.mSampleRate)")
        }
        self.asbd = asbd
        self.format = TapFormat(
            sampleRate: Int(asbd.mSampleRate.rounded()),
            channels: Int(asbd.mChannelsPerFrame),
            bitsPerSample: Int(asbd.mBitsPerChannel),
            isFloat: (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0,
            isInterleaved: (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0)
    }

    private var asbd = AudioStreamBasicDescription()

    private func createAggregate() throws {
        guard let desc = tapDescription else {
            throw NativeCaptureError.aggregateDeviceFailed(reason: "no tap description")
        }
        let outputID: AudioObjectID
        let outputUID: String
        do {
            // A1 (spike §3): if the default output is our PUBLIC aggregate, an
            // aggregate cannot nest in an aggregate — resolve THROUGH to the real
            // device it wraps and build the tap-aggregate on THAT. Identity
            // passthrough for every non-aggregate default.
            let rawDefault = try Self.defaultOutputDeviceID()
            outputID = EffectiveCaptureDevice.resolve(
                default: rawDefault,
                uidOf: { try? Self.readDeviceUID($0) },
                mainSubDeviceOf: Self.aggregateMainSubDeviceID)
            outputUID = try Self.readDeviceUID(outputID)
        } catch {
            throw NativeCaptureError.deviceLost(reason: String(describing: error))
        }
        self.tappedOutputDeviceID = outputID
        let aggregateUID = UUID().uuidString
        lastAggregateUID = aggregateUID

        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey as String:          "Tap-\(name)",
            kAudioAggregateDeviceUIDKey as String:           aggregateUID,
            kAudioAggregateDeviceMainSubDeviceKey as String: outputUID,
            kAudioAggregateDeviceIsPrivateKey as String:     true,
            kAudioAggregateDeviceIsStackedKey as String:     false,
            // `kAudioAggregateDeviceTapAutoStartKey` makes `AudioDeviceStart`
            // wait until a tapped process actually plays, which is deliberate
            // here for CPU. An idle speaker session is kept alive by the
            // sender shim's silence fill (AirPlayEngine, shims/outputs.c),
            // never by keeping this tap awake.
            kAudioAggregateDeviceTapAutoStartKey as String:  true,
            kAudioAggregateDeviceSubDeviceListKey as String: [
                [ kAudioSubDeviceUIDKey as String: outputUID ]
            ],
            kAudioAggregateDeviceTapListKey as String: [
                [
                    kAudioSubTapDriftCompensationKey as String: true,
                    kAudioSubTapUIDKey as String: desc.uuid.uuidString
                ]
            ]
        ]

        // D2 telemetry ONLY (whole-system-dropout investigation): read the
        // sub-device's rate immediately BEFORE the create call below — the
        // other half of the "did our own create flip the rate" comparison
        // `aggregate_create` reports. A read, never a write — cannot itself
        // perturb anything, and cannot slow the create down (no I/O, no wait).
        let rateBeforeCreate = Self.readNominalSampleRate(outputID)

        var newAggregateID: AudioObjectID = kAudioObjectUnknown
        let err = AudioHardwareCreateAggregateDevice(description as CFDictionary, &newAggregateID)
        guard err == noErr else {
            throw NativeCaptureError.aggregateDeviceFailed(reason: "AudioHardwareCreateAggregateDevice \(err)")
        }
        self.aggregateID = newAggregateID

        // D2 telemetry ONLY: answers "which of the four live aggregates
        // (whole-system + one per routed app) is this, does its sub-device
        // look like Bluetooth, and does it hand our aggregate an INPUT (mic)
        // stream alongside its output" — the datum that would explain a BT
        // HFP/A2DP profile flap as self-inflicted rather than the headset
        // flapping on its own. Logged once, synchronously, right here —
        // never on the RT IOProc path, which does not exist yet at this
        // point (`startIOProc()` runs after this function returns).
        Telemetry.log(.captureWS, "aggregate_create", [
            "coordinator": name,
            "aggregateUID": aggregateUID,
            "transport": Self.describeTransportType(outputID),
            "inputStreams": Self.describeStreamCount(Self.streamCount(outputID, scope: kAudioObjectPropertyScopeInput)),
            "outputStreams": Self.describeStreamCount(Self.streamCount(outputID, scope: kAudioObjectPropertyScopeOutput)),
            "rateBeforeCreate": Self.describeRate(rateBeforeCreate),
            "rateAfterCreate": Self.describeRate(Self.readNominalSampleRate(outputID)),
        ])
        scheduleDelayedRateTelemetry(deviceID: outputID, aggregateUID: aggregateUID)
    }

    /// D2 telemetry ONLY: the ~250ms-delayed half of `aggregate_create`'s
    /// nominal-rate comparison — the read that would reveal "our own create
    /// call flipped the rate" (a renegotiation that settles shortly AFTER
    /// creation, not synchronously during the API call itself). Deliberately
    /// off `createAggregate()`'s own call stack: this function schedules and
    /// returns immediately, so the 250ms wait can never slow down the create
    /// it's measuring. Runs on `telemetryQueue` — never the RT IOProc thread,
    /// never the coordinator's own state queue. `[weak self]` + the stored,
    /// cancellable `delayedRateTelemetryWork` mirror
    /// `PerAppCaptureCoordinator.membershipDiffWork`'s exact pattern:
    /// `teardown()` cancels it so a stale read can never fire once this tap
    /// is gone, and it can never leak a work item.
    private func scheduleDelayedRateTelemetry(deviceID: AudioObjectID, aggregateUID: String) {
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            Telemetry.log(.captureWS, "aggregate_create_rate_delayed", [
                "coordinator": self.name,
                "aggregateUID": aggregateUID,
                "rateDelayed": Self.describeRate(Self.readNominalSampleRate(deviceID)),
            ])
        }
        delayedRateTelemetryWork = work
        Self.telemetryQueue.asyncAfter(deadline: .now() + .milliseconds(250), execute: work)
    }

    /// Count `kAudioDeviceProcessorOverload` on the aggregate: Core Audio's own
    /// report that an IO cycle ran out of time. Registered before
    /// `AudioDeviceStart` so the first cycles are covered; removed in
    /// `teardown()`. Diagnostic only, so a failed registration never fails the
    /// tap.
    private func installOverloadListener() {
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.noteOverload()
        }
        var address = Self.overloadAddress
        let err = AudioObjectAddPropertyListenerBlock(aggregateID, &address, Self.telemetryQueue, block)
        guard err == noErr else {
            AudioDiag.log("CoreAudioSystemTap overload listener install failed: \(err)")
            return
        }
        overloadListener = block
    }

    /// `telemetryQueue` only. The first overload in a window schedules one
    /// `tap_io_overload` line a second later carrying every overload counted
    /// by then: at most one line a second, and no overload left uncounted.
    private func noteOverload() {
        overloadCountPtr.pointee += 1
        let window = overloadWindow
        window.count += 1
        guard window.count == 1 else { return }
        let name = self.name
        Self.telemetryQueue.asyncAfter(deadline: .now() + .seconds(1)) {
            Telemetry.log(.captureWS, "tap_io_overload", [
                "coordinator": name,
                "count": "\(window.count)",
            ])
            window.count = 0
        }
    }

    private func startIOProc() throws {
        let channels = Int(asbd.mChannelsPerFrame)
        let bytesPerFrame = Int(asbd.mBytesPerFrame)
        let nonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let onBuffer = self.onBuffer

        // The ring's size, from the aggregate's real buffer list and the
        // largest IO buffer it can be asked to run. A planar list is copied
        // whole (every non-empty buffer, as `CapturedBuffer` has always
        // carried it), so a slot holds every input buffer the aggregate has;
        // an interleaved list contributes buffer 0 only.
        let shape = Self.readInputBufferShape(aggregateID)
        let bytesPerSample = max(4, Int(asbd.mBitsPerChannel) / 8)
        let chunkCount = nonInterleaved ? max(shape?.buffers ?? 0, channels, 1) : 1
        let frameBytes = max(bytesPerFrame * (nonInterleaved ? max(1, channels) : 1),
                             (shape?.channels ?? 0) * bytesPerSample, 1)
        // razor: 16 384 frames is the largest cycle the ring is built for and
        // 32 MiB the most one ring holds; a larger cycle is dropped and counted
        // in `ringOversize`. Upgrade path if that count ever moves: size the
        // slot from the cycle Core Audio is running now and rebuild the ring
        // when the buffer size changes.
        let maxFrames = min(Self.readMaxBufferFrameSize(aggregateID) ?? 4_096, 16_384)
        let slotCount = TapDeliveryRing.defaultSlotCount
        let slotBytes = min(maxFrames * frameBytes, 32 * 1_048_576 / slotCount)
        let ring = TapDeliveryRing(slotCount: slotCount, chunkCount: chunkCount, slotBytes: slotBytes)
        deliveryRing = ring
        ring.start(threadName: "com.audiout.native.capture.delivery.\(name)") { buffer in
            onBuffer?(buffer)
        }

        // Seed the rebase offset fresh for THIS tap instance (not a process-wide
        // one-time sample) — see `machToMonotonicOffsetNanos` doc. This write
        // happens-before `AudioDeviceStart` below, which happens-before the
        // IOProc block below ever runs, so no lock is needed for this initial
        // handoff either.
        self.machToMonotonicOffsetNanos = Self.sampleMachToMonotonicOffsetNanos()

        var newProcID: AudioDeviceIOProcID?
        let queue = DispatchQueue(label: "com.audiout.native.capture", qos: .userInitiated)

        let err = AudioDeviceCreateIOProcIDWithBlock(
            &newProcID, aggregateID, queue
        ) { [weak self] _, inInputData, inInputTime, _, _ in
            // ---- THE REAL-TIME POLICY FOR TAP DELIVERY (the one place it
            // is written down; every other site points here) ----
            //
            // 1. This block runs on the serial queue it was registered on just
            //    above, not on the HAL's own real-time thread, but the HAL
            //    waits for it ("All IOBlocks are dispatched synchronously",
            //    `AudioHardware.h`), so its wall time counts against the
            //    device's IO cycle: 11.6 ms at 512 frames and 44.1 kHz. A block
            //    that overruns makes Core Audio skip the next cycle, which every
            //    speaker hears as a tick.
            // 2. So this block does bounded work only: count the callback, turn
            //    the host time into a pts, store the capture time in this tap's
            //    ``TapCaptureStamp`` (one word, no lock), copy the cycle's bytes
            //    into this tap's ``TapDeliveryRing`` (memory allocated once, in
            //    `startIOProc`, and pinned in RAM so this block cannot page-fault
            //    on it; see the ring's own comment for the measured fault and
            //    `ringWired` on `capture_health` for whether the pin held),
            //    wake the ring's consumer thread, and return. It
            //    never allocates, never creates an array or `Data`, never logs,
            //    never `sync`s onto a queue, and takes only the ring's own lock,
            //    whose two holders each read or write a few integers.
            // 3. Everything after capture runs on the ring's consumer thread, a
            //    `.userInteractive` thread this tap owns, one entry at a time in
            //    capture order: building the `CapturedBuffer`, the `onBuffer`
            //    closure, `handleBuffer`, the converter, EQ, the engine write
            //    and every fan-out. A slow entry there delays later entries; it
            //    no longer delays Core Audio. A full ring drops the cycle and
            //    counts it in `ringOverflows` on the `capture_health` and
            //    `tap_feed_gap` lines.
            // 4. The consumer path still never waits on a serial queue (above
            //    all `NativeCaptureCoordinator.queue`, whose holders do slow
            //    work: `teardown()` waits for this consumer to exit, and `stop()`
            //    and `recreateTap` take `queue` right after it returns), or on
            //    any lock whose holder may do unbounded work (build a converter,
            //    recompute routes, fire callbacks, log). Queue-confined state is
            //    published as one immutable snapshot whose lock guards only the
            //    reference, so every holder does one load or store. The consumer
            //    waits for that lock when it is busy and never drops the buffer.
            //    A lock whose EVERY holder does only bounded in-memory work may
            //    be taken with `lock()`: the converter's own lock, and the
            //    mixers' timeline and ring locks. Allocation and the
            //    `AVAudioConverter` run are accepted costs on the consumer.
            // 5. The per-app tap (`PerAppCaptureCoordinator`) still runs its
            //    whole path inside its IO block, so `AppRouteMixer` and
            //    `LeveledAppInjector` run inside Core Audio's IO block and rule
            //    4 binds them there. Their snapshot read used to be a
            //    non-blocking try that dropped the buffer on a miss; it is now
            //    a wait for the lock, inside that IO block. The wait is
            //    accepted because every holder of those locks does one load or
            //    one store and nothing else (the publisher swaps the old
            //    snapshot out and releases it after unlocking), and the lock is
            //    an unfair lock, which raises a lower-priority holder while the
            //    IO block waits. A wait that short costs less than the dropped
            //    buffer did.
            let blockStartNanos = Self.currentMonotonicNanos()
            defer {
                ring.noteIoBlock(nanos: Int64(clamping: Self.currentMonotonicNanos() &- blockStartNanos))
            }
            guard let self else { return }
            // Diagnostic counts (see ``TapIOCounters``), bumped before any early
            // return so a callback that delivers nothing is still on the record.
            self.ioCounters.callbacks += 1
            let timeStamp = inInputTime.pointee
            let sampleTime: Double? = timeStamp.mFlags.contains(.sampleTimeValid)
                ? timeStamp.mSampleTime : nil
            if let sampleTime, let previousTime = self.lastIOSampleTime,
               let previousFrames = self.lastIOFrameCount,
               abs(sampleTime - previousTime - Double(previousFrames)) > 0.5 {
                self.ioCounters.sampleStepAnomalies += 1
            }
            self.lastIOSampleTime = sampleTime
            self.lastIOFrameCount = nil

            let mutablePtr = UnsafeMutablePointer(mutating: inInputData)
            let listPtr = UnsafeMutableAudioBufferListPointer(mutablePtr)
            let bufCount = listPtr.count
            if bufCount == 0 {
                self.ioCounters.emptyBufferListReturns += 1
                return
            }

            // pts from the IOProc's own capture clock (host time → timespec),
            // stamped here and carried through the ring unchanged.
            // Drift self-heal: if the cached offset has fallen out of step with
            // reality (e.g. the box slept mid-tap), resample it before use —
            // two clock reads, cheap, and confined to this same serial queue so
            // no lock is needed. `machToMonotonicOffsetNanos` is only ever
            // touched from this block after the initial seed in `startIOProc`.
            let hostTime = inInputTime.pointee.mHostTime
            let machNanos = Self.machNanoseconds(fromHostTime: hostTime)
            if Self.shouldResample(
                machNanos: machNanos,
                offset: self.machToMonotonicOffsetNanos,
                monotonicNowNanos: Self.currentMonotonicNanos()
            ) {
                self.machToMonotonicOffsetNanos = Self.sampleMachToMonotonicOffsetNanos()
            }
            let pts = Self.timespec(machNanos: machNanos, offset: self.machToMonotonicOffsetNanos)

            // Frame count from the first non-empty buffer (planar) or buffer 0
            // (interleaved), without copying anything yet.
            var frameCount = 0
            if nonInterleaved {
                var firstBytes = 0
                for i in 0..<bufCount where listPtr[i].mData != nil && listPtr[i].mDataByteSize > 0 {
                    firstBytes = Int(listPtr[i].mDataByteSize)
                    break
                }
                guard firstBytes > 0 else {
                    self.ioCounters.emptyPlanarReturns += 1
                    return
                }
                if bytesPerFrame > 0 { frameCount = firstBytes / bytesPerFrame }
            } else {
                let b = listPtr[0]
                guard b.mData != nil, b.mDataByteSize > 0 else {
                    self.ioCounters.emptyInterleavedReturns += 1
                    return
                }
                frameCount = Int(b.mDataByteSize) / max(1, bytesPerFrame)
            }
            // Set for a cycle the ring drops too: Core Audio did deliver it, so
            // the next cycle's sample step is measured against it.
            self.lastIOFrameCount = frameCount
            var counters = self.ioCounters
            counters.overloads = self.overloadCountPtr.pointee
            self.captureStamp?.nanos = Int64(clamping: blockStartNanos)
            ring.push(listPtr, nonInterleaved: nonInterleaved, frameCount: frameCount,
                      pts: pts, sampleTime: sampleTime, counters: counters)
        }
        guard err == noErr else {
            throw NativeCaptureError.aggregateDeviceFailed(reason: "AudioDeviceCreateIOProcIDWithBlock \(err)")
        }
        self.ioProcID = newProcID

        installOverloadListener()

        let startErr = AudioDeviceStart(aggregateID, ioProcID)
        guard startErr == noErr else {
            throw NativeCaptureError.aggregateDeviceFailed(reason: "AudioDeviceStart \(startErr)")
        }
    }

    // MARK: Aggregate-rate reconciliation (converter input-rate correctness)
    //
    // ROOT CAUSE of the single-AirPlay pitch-shift bug. `createTapAndReadFormat`
    // reads `kAudioTapPropertyFormat` off the BARE process tap, before it is placed
    // in the aggregate device. The buffers the IOProc ultimately delivers, however,
    // arrive on the AGGREGATE's clock: the aggregate runs at its main sub-device's
    // nominal rate (the tapped output device) and, with sub-tap drift compensation
    // ON (`kAudioSubTapDriftCompensationKey`, set in `createAggregate`), the tap's
    // audio is sample-rate-converted ONTO that clock. So a tap whose bare-tap format
    // read back 44100 while it sits on a 48000 output device actually delivers
    // 48000-rate frames. The IOProc's frame-count math is rate-INDEPENDENT
    // (`byteSize / bytesPerFrame`), so buffers keep flowing at full cadence — but
    // building the `AVAudioConverter` from the stale 44100 makes it reinterpret
    // every 48000-rate buffer as 44100: a sustained ~8.8% (48000/44100) pitch-UP,
    // exactly the live symptom the owner heard on the simplest single-AirPlay
    // selection.
    // Read the aggregate's REAL nominal rate here — after it exists and its IOProc
    // has started, so it has settled — and correct `format`/`asbd` to it so the
    // converter's assumed input rate can never diverge from what the hardware is
    // actually delivering. The aggregate's nominal rate (not a second
    // `kAudioTapPropertyFormat` re-read) is authoritative precisely because drift
    // compensation resamples the sub-tap ONTO the aggregate clock — that is the
    // cadence the IOProc sees. If the aggregate rate can't be read we keep the
    // pre-aggregate format (no regression vs. the prior behaviour).
    private func reconcileFormatWithAggregate() {
        guard aggregateID != kAudioObjectUnknown else { return }
        let aggregateRate = Self.readNominalSampleRate(aggregateID)
        let reconciled = Self.reconciledFormat(declared: format, aggregateRate: aggregateRate)
        guard reconciled != format else { return }
        Telemetry.log(.captureWS, "format_reconciled", [
            "declaredRate": "\(format.sampleRate)",
            "aggregateRate": "\(reconciled.sampleRate)",
        ])
        self.asbd.mSampleRate = Double(reconciled.sampleRate)
        self.format = reconciled
    }

    /// Correct a pre-aggregate tap ``TapFormat`` against the aggregate device's real
    /// nominal sample rate. Pure so it is unit-testable without a live aggregate
    /// (where the real divergence only exists). Keeps every rate-INDEPENDENT field
    /// (channels / bit-depth / float / interleave — unaffected by drift
    /// compensation, which only resamples); rewrites ONLY the sample rate, and only
    /// when the aggregate rate is readable, valid, and actually different. A
    /// nil/non-finite/≤0 aggregate rate returns `declared` unchanged (trust the
    /// pre-aggregate read over a bad one).
    static func reconciledFormat(declared: TapFormat, aggregateRate: Double?) -> TapFormat {
        guard let aggregateRate, aggregateRate.isFinite, aggregateRate > 0 else { return declared }
        let corrected = Int(aggregateRate.rounded())
        guard corrected > 0, corrected != declared.sampleRate else { return declared }
        return TapFormat(
            sampleRate: corrected,
            channels: declared.channels,
            bitsPerSample: declared.bitsPerSample,
            isFloat: declared.isFloat,
            isInterleaved: declared.isInterleaved)
    }

    /// Compare-before-rebuild loop-breaker for the nominal-sample-rate listener
    /// (mirrors the known (deviceID, nominalRate) compare-before-rebuild idiom from
    /// the CPU/coreaudiod-storm work). Rebuild ONLY when the notified rate actually
    /// differs from the rate the converter is currently built on; a notification
    /// that re-announces the SAME rate (Core Audio posts these for a set-to-same-
    /// value) must not tear down and recreate the tap. An unreadable notified rate
    /// returns `true` — we can't prove it's a no-op, so fall back to the safe
    /// rebuild rather than risk missing a real change. Pure/testable.
    static func shouldRebuildForNominalRate(notifiedRate: Double?, currentEffectiveRate: Int) -> Bool {
        guard let notifiedRate, notifiedRate.isFinite, notifiedRate > 0 else { return true }
        return Int(notifiedRate.rounded()) != currentEffectiveRate
    }

    /// Read a device's current nominal sample rate
    /// (`kAudioDevicePropertyNominalSampleRate`), or nil if unreadable/degenerate.
    /// Used both to reconcile the converter rate against the aggregate and to
    /// compare-before-rebuild inside the rate listener.
    static func readNominalSampleRate(_ deviceID: AudioObjectID) -> Double? {
        guard deviceID != kAudioObjectUnknown else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        let err = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &rate)
        guard err == noErr, rate.isFinite, rate > 0 else { return nil }
        return rate
    }

    /// The largest IO buffer, in frames, a device can be asked to run
    /// (`kAudioDevicePropertyBufferFrameSizeRange`'s maximum), or nil.
    static func readMaxBufferFrameSize(_ deviceID: AudioObjectID) -> Int? {
        guard deviceID != kAudioObjectUnknown else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSizeRange,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var range = AudioValueRange()
        var size = UInt32(MemoryLayout<AudioValueRange>.size)
        let err = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &range)
        guard err == noErr, range.mMaximum.isFinite, range.mMaximum >= 1 else { return nil }
        return Int(min(range.mMaximum, 1_048_576))
    }

    /// The shape of the input buffer list a device's IO block receives
    /// (`kAudioDevicePropertyStreamConfiguration`, input scope): how many
    /// buffers, and how many channels they carry in total. Nil if unreadable.
    static func readInputBufferShape(_ deviceID: AudioObjectID) -> (buffers: Int, channels: Int)? {
        guard deviceID != kAudioObjectUnknown else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr,
              Int(size) >= MemoryLayout<AudioBufferList>.size else { return nil }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, raw) == noErr else { return nil }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        let channels = list.reduce(0) { $0 + Int($1.mNumberChannels) }
        return (list.count, channels)
    }

    // MARK: D2 telemetry helpers (whole-system-dropout investigation)
    //
    // Read-only HAL property probes + string formatters feeding
    // `aggregate_create`/`aggregate_create_rate_delayed`/`aggregate_destroy`
    // above and their `PerAppCaptureCoordinator.CoreAudioProcessTap`
    // counterparts (which call these directly, cross-file, the same way they
    // already call `readNominalSampleRate`/`readDeviceUID`). Every helper
    // degrades to nil/"unreadable" on failure rather than throwing — this is
    // diagnostics-only and must never affect tap creation/teardown.

    /// A device's current transport type (`kAudioDevicePropertyTransportType`)
    /// — e.g. `kAudioDeviceTransportTypeBluetooth`/`.bluetoothLE` vs.
    /// everything else — or nil if unreadable.
    static func readTransportType(_ deviceID: AudioObjectID) -> UInt32? {
        guard deviceID != kAudioObjectUnknown else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let err = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transport)
        guard err == noErr else { return nil }
        return transport
    }

    /// How many streams `deviceID` exposes in `scope`
    /// (`kAudioObjectPropertyScopeInput`/`.Output`), or nil if unreadable.
    /// This is the key datum the whole-system-dropout investigation needs: a
    /// nonzero INPUT count on the device our aggregate wraps means it is
    /// handing us a MIC stream alongside its speaker — a live candidate for
    /// forcing a Bluetooth headset's HFP/A2DP profile switch.
    static func streamCount(_ deviceID: AudioObjectID, scope: AudioObjectPropertyScope) -> Int? {
        guard deviceID != kAudioObjectUnknown else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let err = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size)
        guard err == noErr else { return nil }
        return Int(size) / MemoryLayout<AudioObjectID>.size
    }

    /// `readTransportType(_:)` rendered as its 4-character code (e.g.
    /// `"blue"`, `"airp"`, `"bltn"`) — the human/greppable form Core Audio's
    /// own `AudioDeviceTransportType` constants are defined in — or
    /// `"unreadable"` on any read failure.
    static func describeTransportType(_ deviceID: AudioObjectID) -> String {
        guard let raw = readTransportType(deviceID) else { return "unreadable" }
        let bytes: [UInt8] = [
            UInt8((raw >> 24) & 0xff), UInt8((raw >> 16) & 0xff),
            UInt8((raw >> 8) & 0xff), UInt8(raw & 0xff),
        ]
        return String(bytes: bytes, encoding: .ascii) ?? String(raw)
    }

    /// `streamCount(_:scope:)`'s result as a log-ready string, or
    /// `"unreadable"` for `nil`.
    static func describeStreamCount(_ count: Int?) -> String {
        guard let count else { return "unreadable" }
        return String(count)
    }

    /// A `readNominalSampleRate(_:)` result as a whole-Hz log-ready string,
    /// or `"unreadable"` for `nil`.
    static func describeRate(_ rate: Double?) -> String {
        guard let rate else { return "unreadable" }
        return String(Int(rate.rounded()))
    }

    // MARK: Default-output subscription (device identity + nominal sample rate)
    //
    // Both changes this tap must react to used to be two private HAL property
    // listeners installed right here:
    //
    //  * `kAudioHardwarePropertyDefaultOutputDevice` — the system default output
    //    changing identity, so the tap has to re-pin its aggregate; and
    //  * `kAudioDevicePropertyNominalSampleRate` on the tapped device — the
    //    documented process-tap silent-buffer case. A process tap keeps
    //    delivering buffers at full cadence but goes SILENT (all-zero PCM) when
    //    the tapped output device renegotiates its nominal rate (44.1 ↔ 48 kHz)
    //    — classically another app taking the mic and forcing voice-processing
    //    mode, or (synced-local) a local sink opening the built-in speakers at a
    //    different rate. Apple-unresolved (Developer Forums thread 825780); the
    //    only reliable recovery is a FULL teardown + rebuild of tap AND
    //    aggregate, which `handleDeviceChange` performs. The catch is that this
    //    happens with the device's UID UNCHANGED, so the identity listener above
    //    never fires — hence the second, rate-specific one.
    //
    // Both are now observed ONCE for the whole process by
    // ``DefaultOutputDeviceMonitor`` and fanned out to this tap (architecture
    // review 2026-07-26, defect D). The compare-before-rebuild guards did NOT
    // move: the monitor evaluates the SAME pure ``TapRebuildDecision`` per
    // subscriber, against the values `tracked` reports for THIS tap, so
    // `onChange` runs only when this tap's own pinned device or effective rate
    // genuinely diverged. That is what keeps the rebuild storm broken — one
    // tap's own rebuild can perturb the shared device and re-announce these
    // properties on every other live tap, and those no-op announcements must
    // stay no-ops.
    func subscribeToDefaultOutput() {
        monitor.start()
        monitorToken = monitor.subscribe(
            label: "captureWS",
            tracked: { [weak self] in
                // READ LIVE at every notification — never a value snapshotted
                // here at subscribe time. The monitor compares against each
                // subscriber's OWN current device/rate precisely so that a tap
                // whose format drifted independently still gets told even when
                // the device's rate looks unchanged from the monitor's point of
                // view; a captured snapshot would silently reintroduce the
                // silent-tap dropout this whole path exists to fix.
                guard let self else {
                    return DefaultOutputDeviceMonitor.Tracked(
                        deviceID: kAudioObjectUnknown, rate: 0)
                }
                // A1 (spike §3): the monitor reads the RAW default output
                // device, but `createAggregate` pins `tappedOutputDeviceID`
                // through ``EffectiveCaptureDevice/resolve(default:uidOf:mainSubDeviceOf:)``
                // — so when the default IS our PUBLIC aggregate the tap is
                // pinned to the real device it wraps, and reporting that pinned
                // id here would read raw-aggregate ≠ tracked-real-device on
                // every notification and rebuild-storm forever. Report the raw
                // default instead whenever it still resolves to the device this
                // tap is pinned to: the guard then compares the same value the
                // monitor just read and correctly no-ops. Anything else — a
                // genuine re-pin, or an unreadable default — reports the pinned
                // id, so the guard still fires. Net effect is identical to
                // comparing resolve(live) against `tappedOutputDeviceID`, and
                // byte-identical to today for every non-aggregate default.
                let pinned = self.tappedOutputDeviceID
                let rawDefault = try? Self.defaultOutputDeviceID()
                let reported: AudioObjectID
                if let rawDefault, EffectiveCaptureDevice.resolve(
                    default: rawDefault,
                    uidOf: { try? Self.readDeviceUID($0) },
                    mainSubDeviceOf: Self.aggregateMainSubDeviceID) == pinned {
                    reported = rawDefault
                } else {
                    reported = pinned
                }
                return DefaultOutputDeviceMonitor.Tracked(
                    deviceID: reported, rate: self.format.sampleRate)
            },
            onChange: { [weak self] snapshot in
                guard let self else { return }
                // The rebuild below is unconditional: the monitor only delivers
                // here when a guard already said this tap diverged. The two
                // Telemetry events are preserved verbatim from the rate listener
                // this replaced (the live-diagnosis workflow greps them by name)
                // and now distinguish WHICH divergence drove the delivery — a
                // rate change, or a device-identity change at an unchanged rate.
                let rate = self.format.sampleRate
                if Self.shouldRebuildForNominalRate(
                    notifiedRate: snapshot.nominalRate, currentEffectiveRate: rate) {
                    Telemetry.log(.captureWS, "rate_changed_rebuild_triggered", [
                        "oldRate": "\(rate)",
                        "newRate": snapshot.nominalRate.map { String(Int($0.rounded())) } ?? "unreadable",
                    ])
                } else {
                    Telemetry.log(.captureWS, "rate_notification_no_op", ["rate": "\(rate)"])
                }
                self.onDefaultDeviceChanged?()
            })
    }

    private func unsubscribeFromDefaultOutput() {
        guard let token = monitorToken else { return }
        monitor.unsubscribe(token)
        monitorToken = nil
    }

    /// Test seam (hermetic suite only): seed the device/rate a live
    /// `createAndStart` would have resolved, so the monitor subscription can be
    /// exercised without real Core Audio.
    func test_seedTrackedState(deviceID: AudioObjectID, sampleRate: Int) {
        tappedOutputDeviceID = deviceID
        format = TapFormat(
            sampleRate: sampleRate, channels: 2, bitsPerSample: 32,
            isFloat: true, isInterleaved: false)
    }

    // MARK: Teardown (order matters: stop → destroy IOProc → destroy aggregate → destroy tap)

    func teardown() {
        // D2 telemetry ONLY: cancel any pending ~250ms delayed-rate read
        // before anything else, so it can never fire after teardown starts,
        // and snapshot what `aggregate_destroy` below needs to report before
        // the fields it reads from are cleared by this same function.
        delayedRateTelemetryWork?.cancel()
        delayedRateTelemetryWork = nil
        let telemetryDeviceID = tappedOutputDeviceID
        let telemetryAggregateUID = lastAggregateUID

        unsubscribeFromDefaultOutput()
        tappedOutputDeviceID = kAudioObjectUnknown
        if let block = overloadListener, aggregateID != kAudioObjectUnknown {
            var address = Self.overloadAddress
            AudioObjectRemovePropertyListenerBlock(aggregateID, &address, Self.telemetryQueue, block)
        }
        overloadListener = nil
        if aggregateID != kAudioObjectUnknown, let proc = ioProcID {
            let stopErr = AudioDeviceStop(aggregateID, proc)
            if stopErr != noErr { AudioDiag.log("CoreAudioSystemTap.teardown AudioDeviceStop failed: \(stopErr)") }
            let destroyIOErr = AudioDeviceDestroyIOProcID(aggregateID, proc)
            if destroyIOErr != noErr {
                AudioDiag.log("CoreAudioSystemTap.teardown AudioDeviceDestroyIOProcID failed: \(destroyIOErr)")
            }
            ioProcID = nil
        }
        // The IO block can no longer run, so nothing more enters the ring. Wait
        // for the consumer to finish the buffer it is on and exit; cycles still
        // waiting are discarded. After this, `onBuffer` is never called again,
        // which `stop()` and `recreateTap` rely on.
        deliveryRing?.stop()
        deliveryRing = nil
        if aggregateID != kAudioObjectUnknown {
            // D2 telemetry ONLY: same shape as `aggregate_create`, read
            // BEFORE the destroy call below so a reader can compare "at
            // create" vs. "at destroy" for the SAME `aggregateUID`. We never
            // destroy the physical sub-device itself (only our own private
            // aggregate wrapper), so it is still live and readable here.
            Telemetry.log(.captureWS, "aggregate_destroy", [
                "coordinator": name,
                "aggregateUID": telemetryAggregateUID ?? "unreadable",
                "transport": Self.describeTransportType(telemetryDeviceID),
                "inputStreams": Self.describeStreamCount(Self.streamCount(telemetryDeviceID, scope: kAudioObjectPropertyScopeInput)),
                "outputStreams": Self.describeStreamCount(Self.streamCount(telemetryDeviceID, scope: kAudioObjectPropertyScopeOutput)),
                "rate": Self.describeRate(Self.readNominalSampleRate(telemetryDeviceID)),
            ])
            let destroyAggErr = AudioHardwareDestroyAggregateDevice(aggregateID)
            if destroyAggErr != noErr {
                AudioDiag.log("CoreAudioSystemTap.teardown AudioHardwareDestroyAggregateDevice failed: \(destroyAggErr)")
            }
            aggregateID = kAudioObjectUnknown
        }
        lastAggregateUID = nil
        if tapID != kAudioObjectUnknown {
            let destroyTapErr = AudioHardwareDestroyProcessTap(tapID)
            if destroyTapErr != noErr {
                AudioDiag.log("CoreAudioSystemTap.teardown AudioHardwareDestroyProcessTap failed: \(destroyTapErr)")
            }
            tapID = kAudioObjectUnknown
        }
    }

    // MARK: mHostTime → timespec

    /// Convert a Core Audio host time (mach ticks) to a `CLOCK_MONOTONIC`-based
    /// `timespec` presentation timestamp — the timescale
    /// ``AirPlayEngine/AirPlayEngine/write(pcm:pts:)`` actually consumes it on.
    ///
    /// CRITICAL (clock-domain fix): `AudioTimeStamp.mHostTime` is on the
    /// `mach_absolute_time` / `CLOCK_UPTIME_RAW` timescale, which does NOT advance
    /// while the machine is asleep. The engine forwards this pts to the vendored
    /// `timestamp_set()` which stores it as the player clock and compares it
    /// against `clock_gettime(CLOCK_MONOTONIC, …)` (airplay.c sync/progress paths).
    /// On Darwin `CLOCK_MONOTONIC` INCLUDES sleep time, so a raw mach-time pts
    /// trails "now" by the machine's total accumulated sleep since boot — every
    /// sync packet then advertises a position receding into the past and the
    /// receiver schedules nothing (the "Sonos light green, never white, no audio"
    /// failure the engine-probe warns about). We rebase mach time onto
    /// `CLOCK_MONOTONIC` using an offset that is (1) per-tap-instance — reseeded
    /// at every `startIOProc()`, i.e. every tap create/recreate, not sampled once
    /// for the whole process (a process-lifetime offset goes stale across ANY
    /// sleep and silences every reconnect until relaunch) — and (2) self-healed
    /// per buffer via `shouldResample`, which catches a sleep that happens
    /// mid-tap between recreations. `machNanos` and `offset` are handled in
    /// signed `Int64` nanosecond space throughout (`offset` can be negative when
    /// the box has slept), and the final result is clamped at zero.
    static func timespec(machNanos: UInt64, offset: Int64) -> timespec {
        let monotonicNanos = Int64(machNanos) &+ offset
        let clamped = monotonicNanos < 0 ? 0 : monotonicNanos
        return Darwin.timespec(tv_sec: Int(clamped / 1_000_000_000),
                               tv_nsec: Int(clamped % 1_000_000_000))
    }

    /// Test/convenience entry point: derives a fresh offset every call (no
    /// caching), so unlike the production RT path above it can never itself go
    /// stale across a sleep. Production code must go through the instance path
    /// (seeded in `startIOProc`, healed in the IOProc block) or the `offset:`
    /// overload below, instead, since resampling both clocks on every single
    /// call is not something we want to pay for on every real captured buffer.
    static func timespec(fromHostTime hostTime: UInt64) -> timespec {
        let machNanos = machNanoseconds(fromHostTime: hostTime)
        let offset = sampleMachToMonotonicOffsetNanos()
        return timespec(machNanos: machNanos, offset: offset)
    }

    /// Production entry point for a caller that owns a cached mach-to-monotonic
    /// offset (a synced sink's render block). Pays for one `clock_gettime` call
    /// per invocation to check the drift heal (`shouldResample`), and only pays
    /// for a fresh two-clock resample when the cached offset has fallen more
    /// than 1s out of step with reality — e.g. the box slept. `offset` is
    /// updated in place when a resample happens, so the caller's cached value
    /// stays current across calls.
    static func timespec(fromHostTime hostTime: UInt64, offset: inout Int64) -> timespec {
        let machNanos = machNanoseconds(fromHostTime: hostTime)
        if shouldResample(machNanos: machNanos, offset: offset, monotonicNowNanos: currentMonotonicNanos()) {
            offset = sampleMachToMonotonicOffsetNanos()
        }
        return timespec(machNanos: machNanos, offset: offset)
    }

    /// mach host ticks → nanoseconds on the mach-absolute timescale.
    static func machNanoseconds(fromHostTime hostTime: UInt64) -> UInt64 {
        let timebase = cachedTimebase
        return hostTime &* UInt64(timebase.numer) / UInt64(max(1, timebase.denom))
    }

    /// The mach timebase, read once (it never changes for the life of a process).
    static let cachedTimebase: mach_timebase_info_data_t = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return tb
    }()

    /// Current `CLOCK_MONOTONIC` reading in nanoseconds.
    static func currentMonotonicNanos() -> UInt64 {
        var ts = Darwin.timespec()
        clock_gettime(CLOCK_MONOTONIC, &ts)
        return UInt64(ts.tv_sec) &* 1_000_000_000 &+ UInt64(ts.tv_nsec)
    }

    /// `CLOCK_MONOTONIC_nanos - mach_absolute_nanos`, sampled fresh on each call
    /// by reading both clocks back-to-back. Adding the result to a mach-time
    /// nanosecond value rebases that value onto the `CLOCK_MONOTONIC` timescale
    /// the engine/receiver compare against. Callers cache this (per tap instance,
    /// re-seeded on create/recreate and drift-healed per buffer — see
    /// `timespec(machNanos:offset:)`) rather than calling this on every buffer,
    /// so a captured buffer's `mHostTime` maps to a stable, monotonically-
    /// advancing `CLOCK_MONOTONIC` position. Can be negative (CLOCK_MONOTONIC <
    /// mach-absolute when the box has slept), which is why all offset arithmetic
    /// in this file is signed.
    static func sampleMachToMonotonicOffsetNanos() -> Int64 {
        // Sample both clocks as close together as possible.
        let mach = machNanoseconds(fromHostTime: mach_absolute_time())
        let monotonic = currentMonotonicNanos()
        return Int64(monotonic) &- Int64(mach)
    }

    /// Drift self-heal decision (finding B6a): true when the cached `offset`
    /// no longer agrees with reality — i.e. `machNanos + offset` (the pts this
    /// buffer would get) has drifted from an actual fresh `CLOCK_MONOTONIC`
    /// reading by more than ~1s. This is exactly what a mid-tap sleep produces
    /// (mach halts, CLOCK_MONOTONIC keeps advancing), and is the seam a caller
    /// resamples `machToMonotonicOffsetNanos` from. Pure/signed so it is testable
    /// without a real clock.
    static func shouldResample(machNanos: UInt64, offset: Int64, monotonicNowNanos: UInt64) -> Bool {
        let predicted = Int64(machNanos) &+ offset
        let diff = predicted &- Int64(monotonicNowNanos)
        return diff.magnitude > 1_000_000_000
    }

    // MARK: Device reads (adapted from CAHelpers.swift)

    static func defaultOutputDeviceID() throws -> AudioObjectID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var deviceID: AudioObjectID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let err = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)
        guard err == noErr, deviceID != kAudioObjectUnknown else {
            throw NativeCaptureError.deviceLost(reason: "no default output device (\(err))")
        }
        return deviceID
    }

    static func readDeviceUID(_ deviceID: AudioObjectID) throws -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<CFString?>.size)
        var uid: CFString? = nil
        let err = withUnsafeMutablePointer(to: &uid) { ptr -> OSStatus in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, ptr)
        }
        guard err == noErr, let uid = uid else {
            throw NativeCaptureError.deviceLost(reason: "read device UID (\(err))")
        }
        return uid as String
    }

    /// A1 CoreAudio shell for ``EffectiveCaptureDevice``: the id of `aggregateID`'s
    /// MAIN sub-device (`kAudioAggregateDevicePropertyMainSubDevice`, a CFString
    /// UID), translated to an `AudioObjectID`, or `nil` if either read fails.
    /// Reads the aggregate's ACTUAL main sub-device rather than hardcoding
    /// built-in speakers, so it stays correct if our public aggregate ever wraps
    /// a different device (the spike says it always wraps built-in today, but the
    /// property read costs nothing and removes the assumption).
    static func aggregateMainSubDeviceID(_ aggregateID: AudioObjectID) -> AudioObjectID? {
        guard aggregateID != kAudioObjectUnknown else { return nil }
        var mainAddr = AudioObjectPropertyAddress(
            mSelector: kAudioAggregateDevicePropertyMainSubDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<CFString?>.size)
        var subUID: CFString?
        let readErr = withUnsafeMutablePointer(to: &subUID) { ptr -> OSStatus in
            AudioObjectGetPropertyData(aggregateID, &mainAddr, 0, nil, &size, ptr)
        }
        guard readErr == noErr, let subUID else { return nil }

        var translateAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var cfUID: CFString? = subUID
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var idSize = UInt32(MemoryLayout<AudioObjectID>.size)
        let translateErr = withUnsafePointer(to: &cfUID) { qualifier -> OSStatus in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &translateAddr,
                UInt32(MemoryLayout<CFString?>.size), qualifier, &idSize, &deviceID)
        }
        guard translateErr == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }
}

/// AVAudioConverter-backed ``PCMConverting``: converts the tap's real format to
/// the engine's fixed S16LE / 44100 / 2ch. Handles rate conversion (resample only
/// when the tap rate ≠ 44100), Float32→Int16, channel matching, and interleaving.
final class AVFormatConverter: PCMConverting, @unchecked Sendable {

    private let sourceFormat: TapFormat
    private let inputAVFormat: AVAudioFormat?
    private let outputAVFormat: AVAudioFormat?
    private let converter: AVAudioConverter?
    /// Taken by ``convertToAirPlayPCM(_:)`` on the delivery thread and by the
    /// `conversionFailureCount` test seam only — no two production threads ever
    /// contend it.
    private let lock = NSLock()

    // Conversion-failure counters, one slot per ``ConversionFailureReason``
    // (whole-system dropout investigation): every `return nil` below was a
    // silently dropped buffer with zero visibility — a converter failing 100%
    // of buffers looked identical to healthy silence. Increment-only, fixed
    // storage, in-place mutation (no allocation); written inside the existing
    // locked convert body and read by `sampleConversionFailuresIfDue()` on the
    // SAME tap delivery thread — the single-caller discipline `EngineSink`'s
    // samplers (above) already rely on, so no extra lock is taken to read.
    private var failureCounts = [UInt64](repeating: 0, count: ConversionFailureReason.allCases.count)

    /// Sampler state for ``sampleConversionFailuresIfDue()`` — same throttle
    /// interval and delta-gate shape as `EngineSink.sampleWriteBacklogIfDue()`
    /// / `sampleWriteCadenceIfDue()` (this event joins that family; see those
    /// docs for why 500 and why only on a genuine change).
    private static let failureSampleInterval = 500
    private var failureSampleCounter = 0
    private var lastReportedFailureTotal: UInt64 = 0

    init(from format: TapFormat) {
        self.sourceFormat = format

        // Input format from the real tap ASBD.
        var inASBD = AudioStreamBasicDescription()
        inASBD.mSampleRate = Double(format.sampleRate)
        inASBD.mFormatID = kAudioFormatLinearPCM
        inASBD.mChannelsPerFrame = UInt32(max(1, format.channels))
        inASBD.mBitsPerChannel = UInt32(format.bitsPerSample)
        inASBD.mFramesPerPacket = 1
        var inFlags: AudioFormatFlags = kAudioFormatFlagIsPacked
        inFlags |= format.isFloat ? kAudioFormatFlagIsFloat : kAudioFormatFlagIsSignedInteger
        if !format.isInterleaved { inFlags |= kAudioFormatFlagIsNonInterleaved }
        inASBD.mFormatFlags = inFlags
        let bytesPerSample = UInt32(format.bitsPerSample / 8)
        if format.isInterleaved {
            inASBD.mBytesPerFrame = bytesPerSample * inASBD.mChannelsPerFrame
            inASBD.mBytesPerPacket = inASBD.mBytesPerFrame
        } else {
            inASBD.mBytesPerFrame = bytesPerSample
            inASBD.mBytesPerPacket = bytesPerSample
        }
        self.inputAVFormat = AVAudioFormat(streamDescription: &inASBD)

        // Output = the engine's one accepted format (S16LE / 44100 / 2ch, interleaved).
        let out = PCMFormat.airplay
        self.outputAVFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Double(out.sampleRate),
            channels: AVAudioChannelCount(out.channels),
            interleaved: true)

        if let i = inputAVFormat, let o = outputAVFormat {
            self.converter = AVAudioConverter(from: i, to: o)
        } else {
            self.converter = nil
        }
    }

    /// Count one dropped buffer against its reason and return nil — every
    /// failure path below funnels through here so no `return nil` can silently
    /// escape counting again. In-place scalar bump, no allocation; called with
    /// `lock` held (inside the convert body).
    private func failed(_ reason: ConversionFailureReason) -> Data? {
        failureCounts[reason.rawValue] &+= 1
        return nil
    }

    /// Read one reason's cumulative dropped-buffer count (test seam).
    func conversionFailureCount(_ reason: ConversionFailureReason) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        return failureCounts[reason.rawValue]
    }

    /// Throttled (1-in-`failureSampleInterval`), delta-gated flush of the
    /// failure counters as ONE `convert_failure` telemetry event — emitted only
    /// when failures actually accrued since the last sample, so a healthy
    /// converter logs nothing, ever. Runs on the tap delivery thread by design,
    /// exactly like `EngineSink`'s samplers above: the per-buffer cost is one
    /// increment + one compare; the (allocating) field formatting happens only
    /// on the rare nonzero-delta emission. Driven from `handleBuffer` AFTER the
    /// convert attempt — including failed attempts — so a converter dropping
    /// EVERY buffer (e.g. `converterAbsent`) still gets surfaced.
    func sampleConversionFailuresIfDue() {
        failureSampleCounter &+= 1
        guard failureSampleCounter % Self.failureSampleInterval == 0 else { return }
        var total: UInt64 = 0
        for count in failureCounts { total &+= count }
        guard total != lastReportedFailureTotal else { return }
        let delta = total &- lastReportedFailureTotal
        lastReportedFailureTotal = total
        var fields: [String: String] = [
            "failedTotal": String(total),
            "failedDelta": String(delta),
        ]
        for reason in ConversionFailureReason.allCases where failureCounts[reason.rawValue] > 0 {
            fields[reason.telemetryKey] = String(failureCounts[reason.rawValue])
        }
        Telemetry.log(.captureWS, "convert_failure", fields)
    }

    func convertToAirPlayPCM(_ buffer: CapturedBuffer) -> Data? {
        lock.lock(); defer { lock.unlock() }
        guard let converter, let inFmt = inputAVFormat, let outFmt = outputAVFormat else {
            return failed(.converterAbsent)
        }
        guard buffer.frameCount > 0 else { return failed(.emptyInput) }

        guard let inBuf = AVAudioPCMBuffer(pcmFormat: inFmt,
                                           frameCapacity: AVAudioFrameCount(buffer.frameCount)) else {
            return failed(.inputAllocFailed)
        }
        inBuf.frameLength = AVAudioFrameCount(buffer.frameCount)

        // Copy captured bytes into the input buffer (planar → per-channel, interleaved → single).
        if sourceFormat.isInterleaved {
            guard let src = buffer.channelData.first else { return failed(.missingChannelData) }
            let dst = inBuf.audioBufferList.pointee.mBuffers
            copy(src, into: dst.mData, cap: Int(dst.mDataByteSize))
        } else {
            let abl = UnsafeMutableAudioBufferListPointer(inBuf.mutableAudioBufferList)
            for ch in 0..<min(abl.count, buffer.channelData.count) {
                let dst = abl[ch]
                copy(buffer.channelData[ch], into: dst.mData, cap: Int(dst.mDataByteSize))
            }
        }

        // Output capacity sized for the resampled frame count (round up). Guard the
        // input rate: a zero/non-finite `inFmt.sampleRate` makes `ratio` infinite
        // and the `AVAudioFrameCount(...)` conversion below TRAP. The tap-format
        // guard in `createTapAndReadFormat` should prevent this ever being reached,
        // but a converter built from a bad format must fail soft (drop the buffer),
        // never crash the capture thread.
        guard inFmt.sampleRate.isFinite, inFmt.sampleRate > 0,
              outFmt.sampleRate.isFinite else { return failed(.badSampleRate) }
        let ratio = Double(outFmt.sampleRate) / Double(inFmt.sampleRate)
        let outCapacity = AVAudioFrameCount(Double(buffer.frameCount) * ratio) + 1
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: outCapacity) else {
            return failed(.outputAllocFailed)
        }

        var supplied = false
        var conversionError: NSError?
        let status = converter.convert(to: outBuf, error: &conversionError) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return inBuf
        }
        guard status != .error, conversionError == nil, outBuf.frameLength > 0 else {
            return failed(.convertFailed)
        }

        // Extract interleaved S16LE bytes.
        let outABL = outBuf.audioBufferList.pointee.mBuffers
        guard let outData = outABL.mData, outABL.mDataByteSize > 0 else {
            return failed(.extractionEmpty)
        }
        return Data(bytes: outData, count: Int(outABL.mDataByteSize))
    }

    private func copy(_ src: Data, into dst: UnsafeMutableRawPointer?, cap: Int) {
        guard let dst else { return }
        let n = min(src.count, cap)
        src.withUnsafeBytes { raw in
            if let base = raw.baseAddress { memcpy(dst, base, n) }
        }
    }
}

#endif
