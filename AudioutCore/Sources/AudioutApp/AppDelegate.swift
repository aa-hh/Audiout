// SPDX-License-Identifier: GPL-2.0-or-later

import AppKit
import AudioutCore
// Companion wire constants (`CompanionGoodbyeReason`) — the command cases
// already arrive transitively via AudioutCore's server/dispatcher API.
import AudioutProtocol
import AudioutPopoverUI
import AudioutWindowUI
import AudioutSettingsUI
import AudioutSharedUI
import AudioutOnboardingUI
import PostHog
import Sparkle
import UniformTypeIdentifiers

/// Writes `message` to `STDERR_FILENO` with a raw `write(2)`, retrying on
/// `EINTR` and otherwise ignoring failures.
///
/// `FileHandle.write(_:)` raises an uncatchable `NSException` (not a Swift
/// error) when the underlying fd is closed or broken — e.g. a dev launch
/// from a terminal whose pipe has gone away. That turns routine logging into
/// a crash. This helper never throws and never raises: a lost log line is
/// acceptable, a crashed logger is not. Shared by `main.swift`'s uncaught
/// exception handler and `AppDelegate.log(_:)`.
func audioutEmergencyWriteStderr(_ message: String) {
    var bytes = Array(message.utf8)
    var offset = 0
    while offset < bytes.count {
        let written = bytes.withUnsafeMutableBytes { buf -> Int in
            write(STDERR_FILENO, buf.baseAddress!.advanced(by: offset), buf.count - offset)
        }
        if written >= 0 {
            offset += written
        } else if errno != EINTR {
            return // Broken/closed fd or other unrecoverable error — drop the log line.
        }
        // EINTR: retry the same write.
    }
}

/// The real per-app-capture process resolver the native backend needs: Core
/// can't import AppKit, so the AppKit layer builds it and supplies it via
/// `makeBackend(resolver:)`. `bundleIDForPID` (`NSRunningApplication`) and
/// `bundlePathForBundleID` (`NSWorkspace`) are the two AppKit-only steps of the
/// resolver's four-layer catch-all attribution (`AudioProcessResolver`'s own doc
/// comment) — everything else (enumerating Core Audio process objects, walking
/// parent pids, reading responsible pids and executable paths) is pure Core
/// Audio + Darwin and lives in `AudioProcessResolver` itself, already wired by
/// its own defaults. A free value (not an instance property) so it can be used
/// in `AppDelegate`'s `backend` property initializer, which runs before `self`
/// exists.
private let audioProcessResolver = AudioProcessResolver(
    enumerator: CoreAudioProcessEnumerator(),
    bundleIDForPID: { pid in
        NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
    },
    bundlePathForBundleID: { bundleID in
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)?.path
    })

/// Owns app lifecycle: activation policy, the status item, the backend, and the
/// event-stream consumer that holds the app's device model.
///
/// The dropdown is the one-surface panel (SPEC §9): the status button's action
/// drives `AppSurfaceController`'s click policy, and the surface hosts the
/// Mixer panel built by `PopoverController`.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, SPUUpdaterDelegate {

    /// The one place that talks to a concrete backend type. Resolved via
    /// `makeBackend()`: explicit arg (none) → `AIRPLAY_BACKEND` env → `.native`.
    /// Everything downstream holds an `OutputBackend`, never a concrete type.
    /// `resolver` threads the real `AudioProcessResolver` (AppKit-backed
    /// `bundleIDForPID`) into the native backend's per-app capture AND
    /// whole-system-exclusion paths.
    private let backend: OutputBackend = makeBackend(resolver: audioProcessResolver)

    private func configurePostHog() {
        guard !HeadlessRuntime.isActive else { return }

        // A missing variable WARNS rather than asserts. `assertionFailure` traps
        // in debug, and both variables come from the gitignored root `.env` that
        // only `make-app.sh` sources — so asserting here kills every bare
        // `swift run`, and every run from a worktree, on an EXC_BREAKPOINT that
        // reads like a real crash. Analytics is optional and consent-gated; it
        // has no business bricking a dev run, and stderr serves the same stated
        // purpose: say loudly that events are being missed.
        let environment = ProcessInfo.processInfo.environment
        guard let projectToken = environment["POSTHOG_PROJECT_TOKEN"], !projectToken.isEmpty else {
#if DEBUG
            log("POSTHOG_PROJECT_TOKEN is missing or empty — analytics is OFF and events are being silently missed. Set it (the repo root's .env carries it) to silence this.")
#endif
            return
        }
        guard let host = environment["POSTHOG_HOST"], !host.isEmpty else {
#if DEBUG
            log("POSTHOG_HOST is missing or empty — analytics is OFF and events are being silently missed. Set it (the repo root's .env carries it) to silence this.")
#endif
            return
        }

        let config = PostHogConfig(projectToken: projectToken, host: host)
        config.errorTrackingConfig.autoCapture = true
        config.captureScreenViews = false
        config.optOut = !settings.telemetryEnabled
        // The SDK's /flags request fires on setup() regardless of optOut, carrying
        // the install id, bundle id, OS and app version — and this project has no
        // feature flags to preload, so there is nothing for it to fetch.
        config.preloadFeatureFlags = false
        let installID = settings.installID
        config.getAnonymousId = { UUID(uuidString: installID) ?? $0 }
        PostHogSDK.shared.setup(config)
        analyticsAvailable = true
        postHogProjectToken = projectToken
        postHogHost = host
        // GeoIP is enrichment PostHog does SERVER-side from the request IP, so
        // it lands on every event unless each one opts out — which put a city,
        // a postal code and a lat/long on every feature count. Registering the
        // opt-out as a super property turns it off for everything, and
        // `captureCoarseLocationOnce()` is then the ONE event per launch that
        // allows it (owner's call, 2026-08-29: "get the geoip on load or something,
        // not with every event").
        PostHogSDK.shared.register([Self.geoipDisableKey: true])
        // Owner's Macs mark themselves once with
        //   mkdir -p ~/Library/Application\ Support/Audiout && touch ~/Library/Application\ Support/Audiout/internal
        // and every build on that machine — any bundle id, any install id —
        // then stamps `internal: true` on its events, so PostHog's test-account
        // filter can exclude them. A machine-level file, not a defaults key,
        // because each bundle id has its own defaults domain and install ids
        // churn with every fresh test build.
        let internalMarker = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?.appendingPathComponent("Audiout/internal")
        if let internalMarker, FileManager.default.fileExists(atPath: internalMarker.path) {
            PostHogSDK.shared.register(["internal": true])
            postHogAppProperties["internal"] = true
        }
        // `distribution` separates the copies we ship from copies built out of
        // the public repository. The project token is committed (it is a
        // write-only public key, as on any website), so a plain checkout
        // reports too; only a binary signed by our Developer ID team can be
        // an official release, so the team id is the tell. Source builds
        // never get a licence server, so they never appear in a purchase
        // funnel: filter every insight by this property or the two
        // populations blend.
        let distribution = CodeSignature.teamIdentifier() == Self.officialTeamIdentifier ? "official" : "source"
        PostHogSDK.shared.register(["distribution": distribution])
        postHogAppProperties["distribution"] = distribution
        Analytics.install(Analytics.Sink(
            capture: { PostHogSDK.shared.capture($0, properties: $1) },
            captureError: { name, properties in
                // A plain `NSError` reaches PostHog's error tracking with its
                // DOMAIN as the exception type and its localized description
                // as the value, so the domain is what groups these in the
                // issue list — hence the literal name straight from
                // `Analytics.captureError`, and a fixed description rather
                // than a Cocoa one (those carry local file paths).
                let error = NSError(domain: name, code: 0, userInfo: [
                    NSLocalizedDescriptionKey: name,
                ])
                PostHogSDK.shared.captureException(error, properties: properties)
            },
            consentChanged: { granted in
                guard granted else { PostHogSDK.shared.optOut(); return }
                PostHogSDK.shared.optIn()
                // Consent given DURING this launch — the location event that
                // normally rides startup was suppressed by the opt-out, so it
                // fires here instead. Without this, anyone who opts in from
                // the Setup card would never contribute one.
                Self.captureCoarseLocationOnce()
            },
            captureAt: { PostHogSDK.shared.capture($0, properties: $1, timestamp: $2) },
            captureStructured: { PostHogSDK.shared.capture($0, properties: $1.mapValues { $0 as Any }) },
            anonymousID: { PostHogSDK.shared.getDistinctId() }
        ), consent: settings.telemetryEnabled)
        if settings.telemetryEnabled { Self.captureCoarseLocationOnce() }
    }

    /// PostHog's per-event escape hatch from server-side GeoIP enrichment.
    private static let geoipDisableKey = "$geoip_disable"
    /// The Apple Developer team every official Audiout release is signed with.
    private static let officialTeamIdentifier = "TGT8D69RZ4"

    /// The one event per launch that carries coarse location. It overrides the
    /// registered opt-out for itself only; every other event stays clean.
    ///
    /// Called directly rather than through ``Analytics`` because the
    /// `$geoip_disable` override has to reach the SDK on this one event — and
    /// because `AppDelegate` is the one place allowed to touch `PostHogSDK`. The SDK's own opt-out still gates it, so a build
    /// without consent sends nothing.
    private nonisolated static func captureCoarseLocationOnce() {
        PostHogSDK.shared.capture("app:launched", properties: [geoipDisableKey: false])
    }

    /// True once `configurePostHog()` has successfully called `setup(_:)` —
    /// guards every other PostHog touch point (`applyLicenseState()`,
    /// `applicationShouldTerminate`) so they no-op when analytics never came
    /// up (headless runtime, or missing env config).
    private var analyticsAvailable = false
    /// The PostHog project token and host `configurePostHog()` set up with;
    /// the expired-trial survey is fetched with the same pair.
    private var postHogProjectToken = ""
    private var postHogHost = ""
    /// What a `survey sent` posted outside the SDK carries to match the SDK's
    /// own stamps, so PostHog's test-account filter still sees it: bundle id,
    /// app version, the GeoIP opt-out, and `internal` / `distribution` as
    /// registered in `configurePostHog()`.
    private var postHogAppProperties: [String: any Sendable] = [
        "$app_namespace": Bundle.main.bundleIdentifier ?? "",
        "$app_version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
        "$geoip_disable": true,
    ]

    private lazy var localPrice = LocalPrice(settings: settings)
    private lazy var trialSurveyFetcher = ExpiredTrialSurvey.Fetcher(settings: settings) { [weak self] completion in
        guard let self else { completion(nil); return }
        ExpiredTrialSurvey.fetch(host: self.postHogHost, token: self.postHogProjectToken,
                                 surveyID: ExpiredTrialSurvey.surveyID) { survey in
            DispatchQueue.main.async { completion(survey) }
        }
    }
    /// Every remote survey (`RemoteSurvey`), fetched with the same token and
    /// host; it decides who is asked.
    private lazy var remoteSurveyFetcher = RemoteSurvey.Fetcher(
        settings: settings,
        appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
        expiredTrialInviteAvailable: { [weak self] in self?.trialSurveyFetcher.invite != nil }
    ) { [weak self] completion in
        guard let self else { completion(nil); return }
        RemoteSurvey.fetch(host: self.postHogHost, token: self.postHogProjectToken) { surveys in
            DispatchQueue.main.async { completion(surveys) }
        }
    }

    /// Owns the status item's `.button` (SPEC §9 / brief §4 — customize ONLY
    /// via `.button`, never the deprecated `.view`/`.title`/`.image`).
    private var statusItemController: StatusItemController!

    /// The Mixer panel's controller (SPEC §9 revised). Owns, via the
    /// injected `GroupController`, all group/master/mute/routing interaction.
    /// Wired with an explicit production `AppRoutingController` so app routes
    /// persist to Application Support (T-11).
    private var popoverController: PopoverController!

    /// UI-agnostic mixer model (groups, master gain, mute) shared
    /// by the menu and the mixer window (T-U4). Built lazily in
    /// `applicationDidFinishLaunching` so it binds to the resolved `backend`.
    private var groupController: GroupController!

    /// Owns the Scenes and Speakers screens' content (SPEC §9). Created lazily
    /// the first time either tab is visited, then reused; it is a pure content
    /// controller (its standalone window was retired in U6). Holds the same
    /// `GroupController` as the Mixer, so the two screens stay in lockstep.
    private var mixerWindowController: MixerWindowController?

    /// The Settings screen and its Licence pane, once built
    /// (`makeSettingsRoot` runs on the first visit). Weak — the surface owns
    /// them; these references let `audiout://register` reach the license sheet
    /// without the user navigating to the Licence pane first.
    private weak var settingsRootController: SettingsRootViewController?
    private weak var licenseSettingsController: LicenseSettingsViewController?

    /// The one surface (U4): a single window hosting the Mixer, Groups and
    /// Settings screens behind the header's tab switcher. Owns the menu-bar
    /// click policy, so this class only forwards clicks to it.
    private var surface: AppSurfaceController!

    /// Scalar user preferences (theme, density, …), backed by `UserDefaults`.
    /// The app reads `theme` at launch to apply the appearance override, and the
    /// Settings screen writes it back.
    private let settings = AppSettings()

    /// Sparkle's updater, created at launch ONLY in a bundle that carries a
    /// `SUFeedURL` — the notarised paid build. A build run from source has no
    /// feed and no signing key, so it gets no updater at all and Settings hides
    /// the "Check for Updates…" button (`GeneralSettingsViewController
    /// .onCheckForUpdates`). Nil here is the whole gate.
    private var updaterController: SPUStandardUpdaterController?

    /// Watches for the network coming back so a trial that started offline can
    /// still reach the licence server. Held here because it owns a monitor that
    /// has to outlive `applicationDidFinishLaunching`; it also reports every
    /// usable network path to `licenseProofRefresher`.
    private var trialReachability: TrialReachability?

    /// Re-checks the licence before the phones' 14-day proof runs out; started
    /// by the launch check's answer.
    private var licenseProofRefresher: LicenseProofRefresher?

    /// Fires at the end of a running trial, which no licence change marks,
    /// and re-asks the server before anything acts on the trial being over.
    /// Re-armed by `applyLicenseState()`; never armed under tests.
    private var trialEndTimer: Timer?

    /// The resolved backend kind (same resolution `makeBackend()` used). The
    /// first-run setup flow only presents on `.native` — the sole path that taps
    /// audio in-process and discovers under the app's own identity, so the sole
    /// path that needs the two OS grants.
    private let backendKind = BackendKind.resolved()

    /// The four OS permission seams (audio capture, Local Network, Accessibility,
    /// PTP helper), resolved ONCE from `AIRPLAY_PERMISSIONS` (see
    /// ``PermissionMode``). Default `.system` = the real production probes, so a
    /// plain launch is unchanged; `granted`/`denied` inject simulated seams so
    /// the whole permission flow can be driven without touching real TCC (which
    /// re-pins to the binary on every ad-hoc rebuild — the iteration tax this
    /// knob removes). Threaded into BOTH `SetupModel` construction sites,
    /// `registerPTPHelperIfNeeded()`, and `MediaKeyController` so nothing reads a
    /// real grant behind the simulation's back.
    private let permissionProviders = PermissionMode.resolved().makeProviders()

    /// The About/Credits window behind the status menu's "About Audiout".
    /// Lazily built and then reused, the same lifecycle the Settings pane's
    /// own About button uses — the two are separate instances, which costs
    /// nothing (the window is stateless) and keeps this target from reaching
    /// into a Settings screen that may never have been built.
    private lazy var aboutWindowController = AboutWindowController()

    /// The first-run onboarding/permission-priming window, retained while open
    /// (first launch, or "Open Setup…" from Settings ▸ General).
    private var onboardingWindowController: OnboardingWindowController?
    /// The first-open licence gate while it is drawn over the surface.
    private var licenseGateController: LicenseGateViewController?
    /// `whenStatusItemPlaced`'s waiting body and its window-move observer.
    private var pendingStatusItemPlacement: (@MainActor (NSRect, Bool) -> Void)?
    private var statusItemMoveObserver: NSObjectProtocol?
    /// Set when the gate is owed but Setup opened first: Setup's finish
    /// mounts it, once.
    private var licenseGateAwaitsSetup = false

    /// First-run Setup on an install with no stored `app-config.json`, held
    /// until the launch fetch answers so the iPhone card can be in it. The
    /// fetch's 5 s timeout bounds the wait.
    private var setupAwaitsRemoteConfig: (@MainActor () -> Void)?
    /// Set when the launch fetch of `app-config.json` has answered, either way.
    private var launchRemoteConfigFetched = false

    /// The `SetupModel` behind the last-presented onboarding window, kept alive
    /// after the window closes and REUSED by every subsequent automatic
    /// revocation audit (see `auditRequiredPermissionsIfNeeded`) rather than
    /// rebuilding a blank one each time. `SetupModel` never re-probes Local
    /// Network from `.unknown` (that would spring an untouched prompt — see
    /// `SetupModel.auditRequiredPermissions()`'s doc comment), so throwing the
    /// model away between audits would permanently disable Local Network
    /// revocation detection for the rest of the run; reusing it means the
    /// first audit after Local Network was actually engaged (during onboarding,
    /// or a previous audit) can see it change.
    private var permissionAuditModel: SetupModel?

    /// True while an automatic revocation audit's async probes are in flight —
    /// guards against a second `didBecomeActive`/wake firing before the first
    /// audit's Local Network browse resolves.
    private var isAuditingRequiredPermissions = false

    /// Set right after a `.permissionLost` onboarding window is dismissed;
    /// automatic audits are skipped until this elapses. Local Network's status
    /// can read a false "not reachable right now" for reasons that have nothing
    /// to do with the permission (speakers off, Wi-Fi hiccup — see
    /// `PermissionStatus`'s doc comment on why it never reports a hard
    /// `.denied`), so without this a transient blip could reopen the window
    /// again on the very next reactivate/wake and nag the user in a loop. A
    /// real, sustained revocation is still caught on the next audit once the
    /// cooldown elapses.
    private var permissionAuditCooldownUntil: Date?
    private let permissionAuditCooldown: TimeInterval = 30

    /// Bumped every time `presentSetup` actually constructs a NEW controller
    /// (never on the re-front branch). The constructing call captures the
    /// post-increment value into a plain `let` at closure-creation time (no
    /// chicken-egg timing problem, unlike trying to capture `controller`
    /// itself before it exists) and its `onFinished` compares that snapshot
    /// against the live counter before clearing `onboardingWindowController`
    /// — so a finish callback can only ever nil out the reference to the
    /// controller IT belongs to, never a newer one built after it. Defensive
    /// belt-and-suspenders on top of `presentSetup`'s own reentrancy guard
    /// (see that method's doc comment for the bug this whole pair of guards
    /// closes): even if some future caller reintroduces reentrancy, a stale
    /// finish can no longer wipe a live controller's reference out from
    /// under it.
    private var onboardingPresentationGeneration = 0

    /// True once EITHER the launch-time check or the popover-open check
    /// (T4/B3) has auto-presented the friendly `.firstRun` Setup window for
    /// an `.undetermined` audio-capture verdict this session. Both call
    /// sites discover `.undetermined` completely independently of each
    /// other (one at launch, one on click), so a single shared flag — set by
    /// whichever fires first, in ``presentSetupForUndeterminedIfNeeded()`` —
    /// is what stops the other from popping a second window later in the
    /// same session. Never reset: this is a one-shot-per-launch guard, not a
    /// cooldown (see `permissionAuditCooldownUntil` for the separate,
    /// time-based guard against fighting the reactivate/wake audit).
    private var didAutoPresentSetupForUndetermined = false

    /// Detects the system-audio grant ARRIVING mid-session (T6-rev). Retained
    /// for the app's lifetime because the `CFNotificationCenter` registration it
    /// owns holds an unretained pointer back to it — see
    /// ``PermissionStateObserver``'s `deinit`. Armed at launch only when the
    /// grant isn't already in place, and kicked (never polled) by wake, popover
    /// open, and every routing action.
    private let permissionObserver = PermissionStateObserver()

    /// Whether `backend.start()` has run. On first-run native the backend start
    /// (and its Bonjour discovery, which triggers the Local Network prompt) is
    /// DEFERRED until onboarding is dismissed, so the prompt is primed by the
    /// setup screen rather than sprung at launch. Guards against double-start.
    private var backendStarted = false

    /// Per-app routing model (Applications card). Held here (not just handed to
    /// the popover) so the app can enforce the excluded-apps precedence — pruning
    /// a route when its app is excluded.
    private var appRouting: AppRoutingController!

    /// Per-device icon overrides (T-14). One shared instance so an icon edited
    /// in the mixer window's device detail pane reflects immediately in the
    /// menu popover, and vice versa. Persists to Application Support alongside
    /// `GroupStore` (mirrors how `AppRouteStore`/`ExcludedAppsStore` pick their
    /// directory) — `loadPersisted: true` so overrides survive relaunch.
    ///
    /// `lazy` because that load is a SYNCHRONOUS Application Support read, and
    /// a stored property runs it before `NSApplicationMain` — i.e. before the
    /// status item exists. Every real first touch is inside
    /// `applicationDidFinishLaunching`, so deferring it costs nothing and
    /// takes the disk read off the path to the first pixel.
    private lazy var deviceIconController = DeviceIconController(loadPersisted: true)

    /// The excluded-apps denylist (Settings › Audio, "never captured"). Shared
    /// between the Settings window (edits it) and the popover (reads it to hide /
    /// filter excluded apps); the app coordinates the "excluded ⇒ un-routable"
    /// precedence between it and `appRouting`.
    ///
    /// `lazy` for the same reason as `deviceIconController` above: a
    /// synchronous Application Support read that a stored property would run
    /// before `NSApplicationMain`. First touch is
    /// `pruneRoutesForExcludedApps()`, inside `applicationDidFinishLaunching`.
    private lazy var excludedApps = ExcludedAppsController(store: ExcludedAppsStore())

    /// Shared speaker identity and Mixer visibility, loaded after app startup.
    private lazy var speakerLibrary = SpeakerLibraryController()
    private var updatingSpeakerSnapshot = false
    /// Built at launch, not with the Speakers page, so its once-per-launch
    /// counts event fires for people who never open that page.
    private lazy var speakerSearch = SpeakerSearch(library: speakerLibrary)
    private var primingSpeakerBluetooth = false

    /// The app's device model, kept as a pure function of backend events. Keyed
    /// by `Device.id`. T-U2 reads this to build rows; it also feeds the menu bar
    /// icon, which `updateStatusItem()` refreshes.
    private var devicesByID: [String: Device] = [:] {
        // The Touch Bar play button pulses while any speaker is still starting
        // (a Cast receiver loading). The bar drops repeats of the same value.
        didSet {
            if hasTouchBar {
                touchBarFullBar.setAwaitingPlayback(devicesByID.values.hasDeviceStillConnecting)
            }
        }
    }

    /// The live per-device CONFIRMED per-app streaming map (`BackendEvent
    /// .routedApps`), mirroring `PopoverController`'s own `liveRoutedAppNames`
    /// bookkeeping — kept here too because the status item's idle/streaming
    /// decision (`MenuBarStatus.isStreaming`) needs it and has no other route
    /// to it (the popover's copy is private). An empty `appNames` clears the
    /// entry for that device, same discipline as the popover's copy.
    private var routedAppNamesByDeviceID: [String: [String]] = [:]

    /// The iPhone companion's Mac-side wiring (PLAN-COMPANION-APP T7): the
    /// server's lifecycle, the command path, the per-phone approval gate, the
    /// coalesced snapshot broadcast and the sync-calibration actuators. It
    /// lives in `AudioutCore` so the test suite can reach it; this file is its
    /// AppKit host (`CompanionCoordinatorHost`, conformed to at the end of
    /// this file). Built lazily: it binds to `groupController`/`appRouting`,
    /// which `applicationDidFinishLaunching` resolves.
    private lazy var companionCoordinator = CompanionCoordinator(
        backend: backend,
        groupController: groupController,
        appRouting: appRouting,
        settings: settings,
        excludedBundleIDs: { [excludedApps] in excludedApps.excludedBundleIDs },
        speakerLibrary: speakerLibrary,
        serverName: Host.current().localizedName ?? "Mac",
        host: self)

    /// Open T24 approval alerts, keyed by clientID — lets
    /// `withdrawApprovalPrompt(clientID:)` find and close the one whose
    /// connection just died.
    private var companionApprovalAlerts: [String: NSAlert] = [:]

    /// AIRPLAY_DEBUG_LEVELS=1 → log capture RMS ~1/sec (see the `.level` case).
    private let debugLevels = ProcessInfo.processInfo.environment["AIRPLAY_DEBUG_LEVELS"] == "1"
    private var lastLevelLog = Date.distantPast

    /// AUDIOUT_DEBUG_EVENTS=1 → log every backend event. Off by default: each
    /// line is a BLOCKING `write(2)` to stderr, and a device that flaps or a
    /// busy routing session produces them steadily, on the main thread, in a
    /// shipping build where nobody is reading stderr at all. Sibling of
    /// `debugLevels`.
    private let debugEvents = ProcessInfo.processInfo.environment["AUDIOUT_DEBUG_EVENTS"] == "1"

    /// The task consuming the backend event stream. Cancelled on teardown so the
    /// stream finishes cleanly and we don't leak it past app exit.
    private var eventTask: Task<Void, Never>?

    /// Turns a transport key pressed ON A SPEAKER (`BackendEvent.remoteTransport`)
    /// into a Mac media key so the frontmost player responds. Owns the one-time
    /// Accessibility prompt the feature needs.
    private lazy var mediaKeyController = MediaKeyController(
        remoteControl: permissionProviders.remoteControl)

    /// Catches the hardware volume keys while the Mac's default output cannot take
    /// a volume write — our aggregate, or plain HDMI — and drives Main Out with
    /// them, because macOS's own key handling is dead in exactly that state.
    /// Installed and torn down by `.systemVolumeOwnershipChanged`; shares the
    /// Accessibility seam with `mediaKeyController` so there is one grant path.
    private lazy var volumeKeyInterceptor: VolumeKeyInterceptor = {
        let interceptor = VolumeKeyInterceptor(remoteControl: permissionProviders.remoteControl)
        interceptor.onAction = { [weak self] action in
            guard let self else { return }
            switch action {
            case .setMainVolume(let volume):
                // The read-back arm: bring Main into agreement and re-push every
                // dependent gain, writing NO hardware — which is right here, since
                // the premise is that this output cannot take a volume write.
                self.groupController.applyExternalSystemVolume(volume)
            case .toggleMainMute:
                self.groupController.setMainOutMuted(!self.groupController.isMainOutMuted)
            }
            // This path never enters the backend event stream, so nothing else
            // will repaint the master readout for it.
            self.repaintFromCurrentState()
            self.showVolumeHUD()
        }
        interceptor.onAccessibilityMissing = { [weak self] in
            guard let self else { return }
            self.log("volume keys: Accessibility not granted — they stay dead until it is")
            // A log line is not a user-visible state, and this failure is
            // otherwise completely silent: macOS has already stopped handling the
            // volume keys (that is what made us take over), so the user just finds
            // dead keys with nothing to explain them. Send them to the permission
            // rows, which read the live grant and offer the prompt. Once per
            // launch — this fires on every ownership change, and a window that
            // reopens each time would be its own bug.
            guard !self.didSurfaceAccessibilityGap else { return }
            self.didSurfaceAccessibilityGap = true
            self.presentSetup()
        }
        return interceptor
    }()

    /// Whether this Mac physically has a Touch Bar. Guarded on at EVERY
    /// `touchBarFullBar` access below, so the lazy bar — and the private-API
    /// probing it does on construction — never comes into existence at all on
    /// the overwhelming majority of Macs, which have no Touch Bar to take over.
    private let hasTouchBar = TouchBarHardware.isPresent

    /// Our own Touch Bar — the everyday Control Strip controls, but with volume
    /// buttons that work. Apple's grey out on our aggregate and post no event
    /// when tapped, so they can be neither intercepted nor revived; presenting a
    /// whole bar means every control on it is one we drive.
    private lazy var touchBarFullBar: TouchBarFullBar = {
        let bar = TouchBarFullBar()
        bar.slowOutputDelay = { [weak self] reply in
            guard let native = self?.backend as? NativeBackend else { return reply(nil) }
            native.slowOutputDelayMs { ms in
                DispatchQueue.main.async { reply(ms.map { TimeInterval($0) / 1000 }) }
            }
        }
        bar.onPresentedChange = { [weak self] presented in
            (self?.backend as? MeteringControlling)?.setDeviceLevelsWanted(presented)
        }
        bar.onVolumeStep = { [weak self] up in
            guard let self else { return }
            // Same step feel as the volume keys — one shared definition, so the
            // Touch Bar and the keyboard can never drift apart.
            let target = VolumeStep.next(
                from: self.groupController.mainOutMasterVolume, up: up, fineStep: false)
            self.groupController.applyExternalSystemVolume(target)
            self.repaintFromCurrentState()
            self.showVolumeHUD()
        }
        bar.onToggleMute = { [weak self] in
            guard let self else { return }
            self.groupController.setMainOutMuted(!self.groupController.isMainOutMuted)
            self.repaintFromCurrentState()
            self.showVolumeHUD()
        }
        return bar
    }()

    /// The volume readout shown for every input this app drives that has no
    /// value readout of its own — the swallowed hardware keys and the Touch
    /// Bar's volume/mute buttons — because macOS draws its own HUD for the
    /// brightness and keyboard-backlight buttons sitting beside them and
    /// would otherwise leave Audiout's the only silent ones. The row
    /// sliders do NOT show it — they already display the value they moved.
    private lazy var volumeHUD = VolumeHUDPanel()

    /// Show the volume HUD, anchored to the status item's own screen (where
    /// the user's eyes are). Called for every input this app drives that has
    /// no value readout of its own — a hardware volume/mute key we swallowed
    /// (macOS draws no HUD for a key it never saw) and the Touch Bar's
    /// volume/mute buttons — so the press isn't left with no visible
    /// feedback at all.
    private func showVolumeHUD() {
        let anchor = statusAnchorRect()
        let screen = anchor.flatMap { rect in
            NSScreen.screens.first { $0.frame.intersects(rect) }
        }
        volumeHUD.show(volumePercent: groupController.mainOutMasterVolume,
                        isMuted: groupController.isMainOutMuted,
                        on: screen)
    }

    /// True once we've sent the user to the permission rows over a missing
    /// Accessibility grant this launch, so repeated ownership changes can't
    /// reopen the window under them.
    private var didSurfaceAccessibilityGap = false

    /// Take our Touch Bar down so the user's own comes back.
    ///
    /// Idempotent — the paths into it overlap (a Quit fires
    /// `applicationShouldTerminate`; a logout may fire `willPowerOff` too).
    /// Cheap insurance rather than load-bearing now that we persist nothing: a
    /// missed call costs a stale bar until the process dies, not a setting the
    /// user is stranded with.
    private func releaseTouchBar() {
        guard hasTouchBar else { return }
        touchBarFullBar.setOwnsVolume(false)
    }

    /// Set once `applicationShouldTerminate` has begun tearing down (C1). A second
    /// Quit while the first is still waiting on `stopAndWait` must not re-enter
    /// `backend.stop()` or reply to `NSApp` a second time — AppKit only expects one
    /// `reply(toApplicationShouldTerminate:)` per terminate request.
    var isTerminating = false

    /// The "Disconnecting…" indicator shown while the terminate reply is pending
    /// (C1, user-requested). Owned here so it can be closed before the reply fires.
    private var quittingIndicator: QuittingIndicatorPanel?

    /// Set by the first ``presentStoreDataAlertOnce(message:info:)`` of the launch.
    private var storeDataAlertShown = false

    /// Plain-language name for each settings file that ``StoreRecovery`` can
    /// quarantine, keyed by its on-disk filename. Filenames mean nothing to a
    /// user, so the quarantine alert (below) shows these instead. Falls back
    /// to the bare filename for anything not listed here, so a store added
    /// later never drops silently out of the message.
    private static let quarantinedFileDescriptions: [String: String] = [
        "groups.json": "your saved scenes",
        "app-routes.json": "your per-app audio settings",
        "routing.json": "your Main Audio settings",
        "device-eq.json": "your equalizer settings",
        "device-icons.json": "your speaker icons",
        "excluded-apps.json": "your excluded apps list",
        "bt-sync-trims.json": "your Bluetooth speaker offsets",
        "cast-sync-offsets.json": "your Cast speaker offsets",
    ]

    private static func describeQuarantinedFiles(_ fileNames: [String]) -> String {
        fileNames.map { quarantinedFileDescriptions[$0] ?? $0 }.joined(separator: ", ")
    }

    /// Tell the user, at most once per launch, that a settings file could not be
    /// read or written. ONE alert covers both kinds and every store: a full or
    /// failing disk takes them all down together, and a stack of modals saying
    /// so in turn would be hostile. First event wins; the rest are dropped.
    private func presentStoreDataAlertOnce(message: String, info: String) {
        guard !storeDataAlertShown else { return }
        storeDataAlertShown = true
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        alert.informativeText = info
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    // MARK: Lifecycle

    func applicationWillFinishLaunching(_ notification: Notification) {
        // A regular app: Dock icon, ⌘-Tab, Force Quit and the menu bar, beside
        // the status item (owner's call, 2026-10-19; was menu-bar-only).
        NSApp.setActivationPolicy(.regular)
        // `audiout://` (CFBundleURLTypes, written by scripts/make-app.sh).
        // Registered HERE, not in didFinishLaunching: a link that LAUNCHES the
        // app delivers its Apple Event as part of finishing launch, and a
        // handler installed afterwards never sees it.
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleGetURLEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL))
    }

    /// `audiout://register?key=<key>` — the purchase flow's return link. Event
    /// plumbing only; what counts as a key is `LicenseDeepLink.parse` (Core, so
    /// it is testable — this target is not).
    @objc private func handleGetURLEvent(_ event: NSAppleEventDescriptor,
                                         withReplyEvent reply: NSAppleEventDescriptor) {
        guard let text = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let url = URL(string: text),
              let key = LicenseDeepLink.parse(url)
        else { return }
        openLicenseSheet(registering: key)
    }

    /// A key that arrived before there was any UI to show it in — a link that
    /// LAUNCHES the app delivers its Apple Event while `applicationDidFinish
    /// Launching` is still building the surface. Drained at the end of it.
    private var pendingLicenseKeyFromURL: String?

    /// Bring up Settings ▸ License with the license sheet open on `key`.
    @MainActor
    private func openLicenseSheet(registering key: String) {
        // While the first-open gate is up it IS the licence surface: the
        // purchase link lands straight in its field, over the Mixer.
        if let gate = licenseGateController {
            gate.submit(key: key)
            showSurface(.mixer)
            return
        }
        guard surface != nil else {
            pendingLicenseKeyFromURL = key
            return
        }
        showSurface(.settings)
        // The first open of the process DEFERS the window until discovery
        // settles, so the surface may not be on screen yet. Submitting into a
        // sheet that was never presented would validate the key with no UI at
        // all — and a REJECTED key would then leave the sheet held but
        // invisible, wedging "Enter licence…" for the rest of the session.
        surface.whenRevealed { [weak self] in
            // The Licence section has to be the MOUNTED one: an unmounted
            // pane has no window to host a sheet. A build with no license
            // server has no Licence section, and nothing to register against.
            guard let root = self?.settingsRootController,
                  let index = root.sectionTitles.firstIndex(of: "Licence") else { return }
            root.selectSection(at: index)
            self?.licenseSettingsController?.presentLicenseSheet(registering: key)
        }
    }

    /// Decided policy (P3/W7): a menu-bar app with no window restoration —
    /// every window sets `isRestorable = false` — so opting into secure state
    /// restoration is free and silences the macOS secure-coding warning.
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    /// The app's SECOND door. A menu-bar-only app has exactly one way in — the
    /// status item — and the notch, a crowded menu bar or a menu-bar manager
    /// can all hide it, at which point a running Audiout looks like a dead
    /// one. Double-clicking the app in Finder or opening it from Spotlight is
    /// the gesture people reach for then, and it now lands on the Mixer.
    ///
    /// Setup, when open, owns the interaction outright — the same rule the
    /// menu-bar click follows — so a reopen re-fronts that window instead.
    /// Returns `false` either way: we have opened what there is to open, and
    /// AppKit must not go looking for an untitled window to make.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if onboardingWindowController != nil {
            onboardingWindowController?.present()
            return false
        }
        showSurface(.mixer)
        return false
    }

    @MainActor
    func applicationDidFinishLaunching(_ notification: Notification) {
        // First, before the licence gate, Setup, or any permission prompt:
        // if the user takes the move, this process quits here and the
        // /Applications copy runs the whole launch itself, so nobody sees
        // onboarding twice (owner's call, 2026-09-12).
        offerMoveToApplicationsIfTranslocated()

        configurePostHog()

        // The copy that just moved itself into /Applications set this before
        // quitting (`moveToApplicationsAndRelaunch()`); this is that copy's
        // first launch, so send the event now, where consent can actually
        // exist. With no sink yet (a dev run without a PostHog token) the
        // flag waits for a later launch; with a sink but no consent yet,
        // Analytics holds the event until Setup's opt-in in this process,
        // and a decline drops it, which is correct.
        if settings.installMoveUnreported, analyticsAvailable {
            Analytics.capture("onboarding:moved_to_applications")
            settings.installMoveUnreported = false
        }

        // T1 diagnostic (`AUDIOUT_TCC_DIAG=1`, off by default): starts a
        // once-per-second raw-bucket poll as early as possible so a fresh
        // `open`-launch is captured before any permission prompt can fire.
        // See `TCCBucketDiagnostic` for what it settles and why.
        TCCBucketDiagnostic.startIfEnabled()

        // Apply the persisted appearance override BEFORE building any UI, so the
        // status item and popover pick it up on first paint (Settings ›
        // Appearance). `.system` is a no-op (`NSApp.appearance = nil`).
        applyAppearance(settings.theme)

        // Seed the accent dial's live token remap (W1, spec §1.3) before any
        // UI paints — the token module defaults to `.fullGold`, so this only
        // matters when the user has dialed it elsewhere. Changes made later in
        // Settings › Appearance apply themselves (the pane writes
        // `Tokens.accentStyle` directly); this is the launch-time read of the
        // persisted choice.
        Tokens.accentStyle = settings.accentStyle

        // Logout, restart and shutdown do not always route through
        // `applicationShouldTerminate`, so take the same exit here.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.releaseTouchBar() } }

        installStatusItemAndStoreAlerts()
        installUpdatesAndLicence()
        wireBackendAndPopover()
        wireSystemObservers()
        runGateOrStart()
        // The Touch Bar opt-out (Settings › General). Pushed now, and re-pushed
        // whenever any default changes — the write is a plain bool assignment
        // and re-pushing is idempotent, so watching the whole store is cheaper
        // than threading a callback across two targets, and it makes the toggle
        // take effect the moment the user flips it.
        if hasTouchBar {
            touchBarFullBar.setEnabled(settings.touchBarControlsEnabled)
            NotificationCenter.default.addObserver(
                forName: UserDefaults.didChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.touchBarFullBar.setEnabled(self.settings.touchBarControlsEnabled)
                }
            }
        }

        // Companion server (PLAN-COMPANION-APP T7). Wired LAST: the broadcast
        // triggers it claims (`onStateDidChange`, `excludedApps.onChange`, the
        // icon-controller chain-wrap) must attach after the popover/controllers
        // above are fully configured — in particular after
        // `popoverController.deviceIconController = deviceIconController`,
        // whose `didSet` installs the popover's own `onChange` wrapper that
        // this wiring chains onto (risk R2; same idiom as
        // `MixerWindowController`, which chain-wraps later, on first open, and
        // therefore wraps this wiring's closure in turn).
        //
        // These three triggers stay HERE rather than in `CompanionCoordinator`:
        // they mix Mac-surface repaints with the broadcast, and
        // `DeviceIconController` is an `AudioutSharedUI` type the library
        // cannot see.

        // Group/Main-Out/mute state — the broadest snapshot input, and the only
        // signal behind a USER-driven Main Out master move: that emits no
        // `BackendEvent`, so `apply(event:)`'s repaint tail never runs for one (a
        // phone-driven master change left the Mac's popover frozen until some
        // unrelated device event arrived). Repaint the two Mac surfaces that read
        // the master here, then broadcast. Both repaints are idempotent reads of
        // committed state. The volume-key arm is the exception that costs a second
        // pass — it rides the `.systemVolumeChanged` handled below, which repaints
        // too — and `GroupController` keeps that to the master's change edge.
        groupController.onStateDidChange = { [weak self] in
            guard let self else { return }
            self.updateSpeakerLibrary()
            self.popoverController.refreshMainOutMaster()
            self.updateStatusItem()
            self.repaintStructuralStateIfChanged()
            self.companionCoordinator.scheduleBroadcast()
        }

        // The denylist feeds `addableApps`/`appRoutes` filtering. Fires on the
        // model's change edge, independent of which UI mutated it; the
        // Settings pane's own `onExcludedAppsChanged` (prune + repaint) runs
        // in the same turn, and the 50 ms coalescer folds both into one build.
        excludedApps.onChange = { [weak self] in
            self?.companionCoordinator.scheduleBroadcast()
        }

        // Icon overrides feed `DeviceState.iconSymbolName`. Chain-wrap AFTER
        // the popover's `deviceIconController` didSet installed its wrapper
        // (risk R2) — same previousIconChange idiom as
        // `MixerWindowController`, which wraps whatever is installed when the
        // mixer is first opened, i.e. this closure, keeping all three alive.
        let previousIconChange = deviceIconController.onChange
        deviceIconController.onChange = { [weak self] in
            previousIconChange?()
            self?.companionCoordinator.scheduleBroadcast()
        }

        // The server's Bonjour advertisement raises the Local Network prompt,
        // which first-run Setup explains first: start it here only if the
        // backend already started, otherwise `startBackendIfNeeded` or the
        // Setup iPhone card starts it.
        companionCoordinator.wire(startingServer: backendStarted)

        // A link that LAUNCHED the app was handled before any of this existed.
        if let key = pendingLicenseKeyFromURL {
            pendingLicenseKeyFromURL = nil
            openLicenseSheet(registering: key)
        }
    }

    /// The status item and the store-failure alerts: immediate UI feedback
    /// that the app launched, and the one place a failed store read is shown.
    @MainActor
    private func installStatusItemAndStoreAlerts() {
        // Status item first so there's immediate UI feedback that we launched.
        // The button's action drives the one surface (SPEC §9) through the
        // policy that lives on `AppSurfaceController` — including the case
        // where first-run setup is open, which owns the click outright: setup
        // is the only thing the user should be in until it's done, and this is
        // how they get the window back after clicking away (e.g. to grant a
        // permission in System Settings).
        statusItemController = StatusItemController(settings: settings)
        statusItemController.onButtonClicked = { [weak self] _ in
            guard let self else { return false }
            // The surface is built LATER in this same launch pass. No event
            // normally interleaves, but anything that ever spins the runloop
            // mid-`applicationDidFinishLaunching` (a modal, an SDK) would let
            // a click in — and it must drop, never crash the force-unwrap.
            guard let surface = self.surface else { return false }
            let action = surface.clickAction(
                setupIsOpen: self.onboardingWindowController != nil)
            if action == .refrontSetup {
                self.onboardingWindowController?.present()
                return false
            }
            // T6-rev: a menu-bar click is a "the user is engaging with the app
            // right now" event, so it's one of the five triggers that re-checks
            // the grant out-of-process. Asynchronous by contract, so it can't
            // change the verdict THIS click reads (that one is still the
            // possibly-stale in-process read below) — it's what makes the NEXT
            // click, or any routing action in between, see the truth.
            self.permissionObserver.kick(source: "popover_open")
            // T4 (B2): a cheap, silent read — NEVER the `.permissionLost` alarm
            // banner, which is reserved for an explicit `.denied` (B1, the
            // reactivate/wake audit). `.undetermined` here typically means the
            // user completed Setup without ever actually granting the tap
            // (Done doesn't require a grant — see `OnboardingViewController`'s
            // Done handler), and a menu-bar click is the user's own explicit
            // decision to use the app — the natural moment to offer the
            // friendly first-run nudge rather than silently opening a surface
            // that can do nothing. `presentSetupForUndeterminedIfNeeded()`
            // one-shot/cooldown-gates the presentation (T4/B3) and reports
            // whether it actually took over, so the surface doesn't ALSO open
            // underneath it in the same click.
            if SystemAudioCaptureTCC.effectiveStatus() == .undetermined,
               self.presentSetupForUndeterminedIfNeeded() {
                return false
            }
            // NOTHING asks about usage statistics on this click. That ask is
            // `SetupStep.usageStats`, the Setup window's last card, and a
            // modal alert here would interrupt the user at the exact moment
            // they are reaching for the mixer. The Setup flow spends
            // `settings.telemetryAsked` whichever way it is answered, so
            // nothing re-asks anywhere; Settings › General is the way back.
            // Asked before `perform`: the first open can return before the
            // window is on screen.
            let opensUnpinnedPanel = surface.opensUnpinnedPanel(action)
            surface.perform(action, anchorRect: self.statusAnchorRect())
            return opensUnpinnedPanel
        }
        // macOS 27 ended the menu-bar item's session (for example a second
        // click on the item): close the panel if it is still open and unpinned.
        // A panel holding a sheet refuses to close (and beeps); the click that
        // ended the session fronted it instead, so leave it.
        statusItemController.onPanelSessionEnded = { [weak self] in
            guard let self, let surface = self.surface else { return }
            if surface.visibleScreen != nil && !surface.isPinned && !surface.shell.hasAttachedSheet {
                surface.performClose()
            }
        }

        // Secondary (right/control) click on the menu-bar icon raises a small menu
        // — the discoverable way to reach Settings, Groups, and Quit in a Dock-less
        // app. A minimal main menu supplies ⌘Q / ⌘, while the app is active.
        statusItemController.secondaryClickMenu = { [weak self] in self?.makeStatusMenu() }
        installMainMenu()

        // The persistence layer's two silent failures get their one voice here.
        // `StoreRecovery` deliberately knows no UI, and this target is the only
        // place that has any.
        StoreRecovery.onWriteFailure = { [weak self] error in
            // The same reason the alert below is generic: the Cocoa
            // description can carry a local file path, so only the domain and
            // the code (e.g. NSCocoaErrorDomain 640, "disk full") go out.
            let ns = error as NSError
            Telemetry.fail(.settings, "settings:save_failed",
                           local: ["detail": error.localizedDescription],
                           shared: ["domain": ns.domain, "code": String(ns.code)])
            DispatchQueue.main.async {
                // Never ship a raw Cocoa error description in the visible
                // alert — it can carry a local file path. Log the detail,
                // show only the generic, actionable text.
                self?.log("settings save failed: \(error.localizedDescription)")
                self?.presentStoreDataAlertOnce(
                    message: "Audiout couldn't save a settings change",
                    info: "Recent changes may be lost when Audiout quits. Check that the startup disk isn't full.")
            }
        }
        // The emptiness check runs INSIDE the async block, not before it, so it
        // fires after `applicationDidFinishLaunching` returns — by then
        // `groupController` (below) and `appRouting` (below) have finished
        // loading `groups.json` and `app-routes.json`, so a corrupt one of
        // those IS named here, alongside the stores whose owners are stored
        // properties (the BT trims and EQ via `backend`, the device icons, and
        // the excluded apps). `routing.json` is still a gap: `RoutingStore`
        // loads lazily in `ensureDefaultSelection()`, which only runs from
        // `repaintFromCurrentState()` on the first backend event — structurally
        // after any launch-time check. Async so launch finishes before any modal.
        DispatchQueue.main.async { [weak self] in
            let quarantined = StoreRecovery.quarantinedFileNames
            guard !quarantined.isEmpty else { return }
            // The filenames are this app's own fixed names, not the user's
            // content, so they are safe to send and are the only thing that
            // says WHICH settings corruption is showing up in the field.
            Telemetry.fail(.settings, "settings:file_corrupt",
                           shared: ["files": quarantined.sorted().joined(separator: ",")])
            self?.presentStoreDataAlertOnce(
                message: "Some of Audiout's saved settings couldn't be read",
                info: "The unreadable settings were set aside so nothing is lost: \(Self.describeQuarantinedFiles(quarantined)). They're back to their defaults. Everything else is untouched.")
        }

    }

    // Dev builds only: the Developer "Licence server" choice overrides the
    // baked feed. `nil` keeps the bundle's `SUFeedURL`.
    func feedURLString(for updater: SPUUpdater) -> String? {
        settings.licenseServerChoiceAppcastURL?.absoluteString
    }

    /// Sparkle's handler that installs the downloaded update and relaunches,
    /// held while an update waits; nil when none is waiting.
    private var pendingUpdateInstall: (() -> Void)?
    private var pendingUpdateVersion: String?
    private var updateReminderTimer: Timer?
    /// How long "Later" holds off the next ask while the app stays open.
    private static let updateReminderInterval: TimeInterval = 24 * 60 * 60

    // Sparkle has downloaded an update in the background (`SUAutomaticallyUpdate`)
    // and will install it when the app quits, whatever this returns. Returning
    // true takes over the asking: Sparkle's own prompt, which would otherwise
    // wait a week (`SUScheduledImpatientCheckInterval`), never shows, and no
    // further update check runs until the next launch. The explicit selector
    // keeps Sparkle's optional-method lookup from silently missing it.
    @objc(updater:willInstallUpdateOnQuit:immediateInstallationBlock:)
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        pendingUpdateInstall = immediateInstallHandler
        pendingUpdateVersion = item.displayVersionString
        // Asked on the next turn, never inside Sparkle's own callback.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.presentUpdateReadyPrompt(reminder: false) }
        }
        return true
    }

    /// "Restart Now" installs and relaunches through Sparkle's handler; "Later"
    /// leaves the update to install at quit and asks again after
    /// `updateReminderInterval`. The ask is scheduled after either answer:
    /// a restart whose quit is cancelled still has the update waiting.
    @MainActor
    private func presentUpdateReadyPrompt(reminder: Bool) {
        updateReminderTimer?.invalidate()
        updateReminderTimer = nil
        guard let install = pendingUpdateInstall, !HeadlessRuntime.isActive, !isTerminating else { return }
        let alert = NSAlert()
        alert.messageText = pendingUpdateVersion.map { "Audiout \($0) is ready" } ?? "A new version of Audiout is ready"
        alert.informativeText = "Restart Audiout to start using it. If you choose Later, it installs the next time Audiout quits."
        alert.addButton(withTitle: "Restart Now")
        alert.addButton(withTitle: "Later")
        let wasReminder = reminder ? "true" : "false"
        Analytics.capture("update:ready_prompt_shown", ["reminder": wasReminder])
        NSApp.activate(ignoringOtherApps: true)
        let restart = alert.runModal() == .alertFirstButtonReturn
        Analytics.capture("update:ready_prompt_answered",
                          ["choice": restart ? "restart" : "later", "reminder": wasReminder])
        updateReminderTimer = Timer.scheduledTimer(withTimeInterval: Self.updateReminderInterval,
                                                   repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.presentUpdateReadyPrompt(reminder: true) }
        }
        if restart { install() }
    }

    /// Sparkle, the licence state and the analytics identity — after the
    /// status item, because none of it puts a pixel on screen by itself.
    @MainActor
    private func installUpdatesAndLicence() {
        // Updates and licence, AFTER the status item — none of it puts a pixel
        // on screen, and starting an updater (which touches the network and
        // the disk) ahead of the app's only visible affordance just delays the
        // moment the user can see that Audiout launched. The order INSIDE this
        // block is load-bearing: the updater must exist before
        // `applyLicenseState()` writes its authorization header.
        //
        // In-app updates, paid builds only (roadmap 054). `SUFeedURL` is
        // inserted by `scripts/make-app.sh` when a release is built with a feed
        // URL and a signing key; without it Sparkle has nothing to check, so
        // the updater is never even started.
        if Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil {
            updaterController = SPUStandardUpdaterController(startingUpdater: true,
                                                             updaterDelegate: self,
                                                             userDriverDelegate: nil)
        }

        // A trial can start with no network, so the server may not know about
        // it yet. `TrialReachability` does all of the trial asking: `NWPathMonitor`
        // delivers the current path the moment it starts, so a trial begun on an
        // earlier launch is announced right here, and one that has to wait for a
        // network is announced when a usable path appears. One trial asker is
        // enough: a direct call beside it posts the same registration a second
        // time. Its `onPathSatisfied` also asks `LicenseProofRefresher` to
        // re-check an active licence's proof when a usable path appears,
        // skipping the minute's hold-off a request sent offline left behind.
        // The case the monitor cannot see — a trial started at the gate while
        // the app is already running, which follows no path change — belongs to
        // the gate's own pass handler. The monitor also re-asks about a stored
        // key the server never answered about, and pushes the resulting token
        // to connected phones through `applyLicenseState`.
        //
        // The check-in and validate calls below run on the state as it stands
        // now: nothing waits on an answer here, so a key that arrives later is
        // put to work by `useNewTrialKey` rather than by them.
        licenseProofRefresher = LicenseProofRefresher(settings: settings, onRefreshed: { [weak self] in
            self?.applyLicenseState()
            self?.groupController?.licenseAnswered()
        })
        trialReachability = TrialReachability(settings: settings,
                                              onRegistered: { [weak self] in
            self?.useNewTrialKey()
        }, onValidated: { [weak self] in
            self?.applyLicenseState()
            self?.groupController?.licenseAnswered()
        }, onPathSatisfied: { [weak self] in
            self?.licenseProofRefresher?.refreshIfNeeded(networkReturned: true)
        })
        trialReachability?.start()

        // Licence check-in (roadmap 054): telemetry recording device spread,
        // never a gate — see `LicenseCheckIn`'s doc comment. A build run from
        // source carries no license server, so it never fires.
        LicenseCheckIn(settings: settings).checkInIfNeeded()

        // The SOFT licence check. Ask the server what it thinks of the stored
        // key, and meanwhile show whatever it said last time — an unreachable
        // server must never change what the user sees, and nothing here gates
        // a single feature. Running `applyLicenseState()` now and again on the
        // answer costs nothing: its writes are plain assignments, and its side
        // effects (a coalesced snapshot broadcast, a proof push only for a new
        // token, the refresher's timer re-timed only for a new proof, the
        // one-shot timer at a running trial's end re-armed) do not stack.
        LicenseValidator(settings: settings).validate { [weak self] _ in
            self?.applyLicenseState()
            self?.groupController?.licenseAnswered()
            self?.licenseProofRefresher?.start()
        }
        applyLicenseState()
        localPrice.fetchOnce { [weak self] price in
            self?.popoverController?.setLocalPrice(price)
            self?.licenseGateController?.setLocalPrice(price)
        }
        refreshRemoteConfig { [weak self] in
            guard let self else { return }
            self.launchRemoteConfigFetched = true
            let present = self.setupAwaitsRemoteConfig
            self.setupAwaitsRemoteConfig = nil
            present?()
        }

    }

    /// The mixer model, the popover and every controller they bind to, in the
    /// order their `didSet` wrappers require.
    @MainActor
    private func wireBackendAndPopover() {
        // The mixer model binds to the resolved backend, then the popover binds
        // to the model. From here the popover drives all group/master/mute/
        // routing math.
        groupController = GroupController(backend: backend)
        // The licence step ran before the controller existed.
        groupController.limitsToOneSpeaker = LicenseGate.limitsToOneSpeaker(settings: settings)
        // T-BACKEND: NativeBackend needs to know when the Mac is ALSO part of
        // what Main Out points at (not just which AirPlay devices are) to detect
        // "play everywhere" — neither `GroupController.applyRouting` nor
        // `activateGroup` ever hands the local device to `backend.setOutputSet`,
        // so that call alone can't carry this. `isMainOutMember(_:)` is the read
        // that answers it for BOTH Main Out targets; wire it in once, here, right
        // after both are constructed. Deliberately NOT `isSpeakerSelected(_:)`,
        // which sees only the Selected Devices set: under a group target that
        // both fails to arm the sink for a group containing the Mac and arms it
        // for an AirPlay-only group whose Mac is merely still sitting in the
        // untargeted Selected Devices set. For `.selectedDevices` the two are the
        // same read, so this is a group-path-only change.
        // `backend as? NativeBackend` is nil for `MockBackend`,
        // matching the `MeteringControlling`/`LatencyConfigurable`
        // optional-capability pattern used below.
        (backend as? NativeBackend)?.selectedDevicesQuery = { [weak self] id in
            self?.groupController?.isMainOutMember(id) ?? false
        }
        (backend as? NativeBackend)?.localRowDrivesMainQuery = { [weak self] in
            self?.groupController?.localRowDrivesMain ?? true
        }
        // T6-rev: every user action that routes audio funnels into exactly two
        // backend methods (`setOutputSet` / `updateAppRoutes`), and both fire
        // this. Kicking from there rather than from the four `GroupController`
        // call sites is what catches a group activated through `applyRouting`'s
        // group branch, and keeps the check in one place. `kick` returns
        // immediately (it only enqueues an out-of-process resolution), which is
        // required: both chokepoints run on the main thread.
        (backend as? NativeBackend)?.onRoutingAction = { [weak self] in
            self?.permissionObserver.kick(source: "routing_action")
        }

        // Construct the production AppRoutingController explicitly (T-11), using
        // the default store directory so app routes persist to Application Support.
        appRouting = AppRoutingController(store: AppRouteStore())
        // T7: whenever the routing table changes, push it into the backend's per-app
        // capture path (`AppRouteConfiguring.updateAppRoutes`). This is what actually
        // streams a routed app's audio to its own device — replacing the old
        // whole-system-output-set union, which sent the ENTIRE mix to the target and
        // muted the Mac. `AppRoutingController` fires this on the change edge only, so
        // no-op mutations never reach the backend. Fired synchronously from a UI
        // mutation (no lock held) → no deadlock with the backend's internal queues.
        appRouting.onRoutesDidChange = { [weak self] in
            self?.pushAppRoutesToBackend()
            self?.updateSpeakerLibrary()
            // Companion (T7): a route add/remove/redirect/volume change moves
            // `appRoutes` AND `addableApps` in the snapshot. Extended IN PLACE —
            // this closure is single-assignment, never reassigned elsewhere.
            self?.companionCoordinator.scheduleBroadcast()
            // The popover's own add/remove paths rebuild for themselves, so
            // this is here for the mutations that DON'T come from the popover:
            // the phone's, which reach the model through the companion
            // dispatcher and used to leave the Applications card painting a
            // stale list until the next open re-ingested it. Devices have had
            // the equivalent since `onStateDidChange`; routes hadn't.
            self?.popoverController.refreshAppRoutes()
        }
        // One role per speaker: when Main Out membership changes (a device
        // selected, or a group activated), any per-app redirect still pointed at
        // one of those speakers yields back to "follows main output" — selecting
        // the speaker is the senior action (a receiver holds ONE AirPlay session;
        // the two roles can't share it). `clearRoutes` no-ops when nothing
        // conflicts, so this is cheap on every selection change; its change edge
        // fires `onRoutesDidChange` → `pushAppRoutesToBackend()`, tearing down the
        // now-stale per-app tap. The popover's picker refuses the mirror-image
        // conflict up front (a Main Out member is never offered as a redirect
        // target), and the companion dispatcher refuses the same conflict from
        // remote clients (applySetAppDestination), so no direction can build
        // the overlap.
        groupController.onMainOutMembersChanged = { [weak self] memberIDs in
            self?.appRouting.clearRoutes(toDevices: memberIDs)
        }
        // A `.group` app route is a live reference to the group's membership, so
        // a group edit changes what a routed app plays on without touching the
        // route table — re-push so the backend re-resolves. A deleted group is
        // the one case that DOES edit the table (nothing left to resolve
        // against), and that edit fires `onRoutesDidChange` → the same push.
        groupController.onGroupsDidChange = { [weak self] in
            guard let self else { return }
            let liveGroupIDs = Set(self.groupController.groups.map(\.id))
            for route in self.appRouting.appRoutes {
                if case .group(let id) = route.destination, !liveGroupIDs.contains(id) {
                    self.appRouting.handleGroupDeleted(id: id)
                }
            }
            self.pushAppRoutesToBackend()
            // The surface builds both the Main Out selector and every app row's
            // destination menu from the saved groups, and a group edit happens
            // in the OTHER window — which, pinned, leaves this one on screen
            // with stale menus (the live "my new group isn't in the per-app
            // menu" report). No-ops while the surface is closed.
            self.updateSpeakerLibrary()
            self.popoverController.groupsDidChange()
        }
        popoverController = PopoverController(appRouting: appRouting, speakerLibrary: speakerLibrary)
        popoverController.deviceIconController = deviceIconController
        popoverController.configure(groupController: groupController)
        speakerLibrary.onChange = { [weak self] in
            guard let self, !self.updatingSpeakerSnapshot else { return }
            self.popoverController.refreshSpeakerPresentation()
            self.mixerWindowController?.refreshSpeakerPresentation()
            self.companionCoordinator.scheduleBroadcast()
        }
        speakerSearch.onChange = { [weak self] in self?.mixerWindowController?.refreshSpeakerPresentation() }
        speakerSearch.isBluetoothAccessGranted = { [weak self] in
            self?.permissionProviders.bluetoothReader.currentStatus() == .granted
        }
        speakerSearch.isLocalNetworkDenied = { [weak self] in
            self?.permissionAuditModel?.localNetworkStatus == .denied
        }
        popoverController.onSpeakerRecoveryChanged = { [weak self] in
            self?.updateSpeakerLibrary()
        }
        popoverController.onManageSpeakers = { [weak self] in
            guard let self else { return }
            self.showSurface(.speakers)
            if let c = self.mixerWindowController { c.select(c.firstSpeakerSelection) }
            Analytics.capture("speaker:settings_opened", ["door": "manage_speakers"])
        }
        popoverController.onOpenSpeakerSettings = { [weak self] id in
            self?.showSurface(.speakers, selecting: .device(id: id))
        }
        popoverController.bluetoothPermissionProvider = { [weak self] in
            self?.permissionProviders.bluetoothReader.currentStatus() ?? .unknown
        }
        popoverController.onBluetoothAccess = { [weak self] in
            self?.requestSpeakerBluetoothAccess()
        }
        updateSpeakerLibrary()
        // T6 (takeover status strip, state 1's "Open Login Items…" button): the
        // same `PTPHelperManaging` seam `registerPTPHelperIfNeeded()` already
        // reads, reused rather than standing up a second instance.
        popoverController.onOpenPTPHelperLoginItems = { [weak self] in
            self?.permissionProviders.ptpHelper.openSystemSettingsLoginItems()
        }
        // Wave 3 T5 (routing-blocked warning's "Use Audiout" button, Q6): the
        // user's own click IS their intent, so re-selecting the public aggregate as
        // the Mac's default output here is the ONLY sanctioned re-select — never
        // programmatic (Q2). No-op on backends without the aggregate
        // (`MockBackend`), matching the other `NativeBackend`-only
        // capability hooks above.
        popoverController.onReselectAudiout = { [weak self] in
            (self?.backend as? NativeBackend)?.reselectAggregateAsDefault()
        }
        // T6 (takeover status strip, state 4's "Try again" button): the same
        // sanctioned single-device re-kick `retryUnreachableMembers()` already
        // drives for the "Speakers unreachable" fallback banner (AudioutPopoverUI)
        // — `GroupController.requestReconnect(for:)` per Main Out member that
        // isn't up, never a broad routing re-apply (the 2026-08-06 retry storm).
        // By the time this state shows, the device the strip was explaining is
        // `.failed` (`enterFailure(_:cause:.timingUnavailable)`), so it's caught
        // by the same `!= .connected && != .connecting` filter.
        popoverController.onRetryTakeover = { [weak self] in
            guard let self else { return }
            for device in self.groupController.devices
            where self.groupController.isMainOutMember(device.id)
                && device.connectionState != .connected
                && device.connectionState != .connecting {
                self.groupController.requestReconnect(for: device.id)
            }
            Analytics.capture("takeover:retry_tapped")
        }
        // "Buy Audiout" on the one-speaker note and the trial nudges. Only a
        // build with a license server is ever limited, so a build with no
        // `AudioutBuyURL` never shows the one-speaker note.
        popoverController.onBuyAudiout = { [settings] in
            guard let url = settings.buyURL else { return }
            Analytics.capture("license:buy_link_opened", ["source": "note"])
            NSWorkspace.shared.open(url)
        }
        // "I have a key" on the one-speaker note, the trial pill and the
        // trial nudges: the Enter License sheet on
        // License, once the surface is really on screen to host it.
        popoverController.onEnterLicenseKey = { [weak self] in
            guard let self else { return }
            showSurface(.settings)
            surface.whenRevealed { [weak self] in
                guard let root = self?.settingsRootController,
                      let index = root.sectionTitles.firstIndex(of: "Licence") else { return }
                root.selectSection(at: index)
                self?.licenseSettingsController?.presentLicenseSheetFromNote()
            }
        }
        // The one-time thank-you card, owed to a trial that converted to a
        // paid key and has not seen it yet.
        popoverController.thankYouCardOwedProvider = { [settings] in
            LicenseGate.owesThankYouCard(settings: settings)
        }
        popoverController.onThankYouShown = { [settings] in
            settings.licenseThankYouShown = true
        }
        popoverController.surveyInviteProvider = { [weak self] in self?.trialSurveyFetcher.invite }
        popoverController.onSurveyInviteSpent = { [settings] in
            settings.expiredTrialSurveyDone = true
            RemoteSurvey.recordActivity(key: ExpiredTrialSurvey.surveyID, settings: settings)
        }
        popoverController.onSurveyInviteUnanswered = { [settings] in
            ExpiredTrialSurvey.recordUnansweredLook(settings: settings)
        }
        popoverController.remoteSurveyInviteProvider = { [weak self] in self?.remoteSurveyFetcher.invite }
        popoverController.onRemoteSurveyInviteShown = { [settings] in
            RemoteSurvey.recordActivity(key: $0.key, settings: settings)
        }
        popoverController.onRemoteSurveyInviteSpent = { [settings] in
            RemoteSurvey.markHandled(key: $0.key, settings: settings)
            RemoteSurvey.recordActivity(key: $0.key, settings: settings)
        }
        popoverController.onRemoteSurveyInviteUnanswered = { [settings] in
            RemoteSurvey.recordUnansweredLook(key: $0.key, settings: settings)
        }
        popoverController.onConnectionFailureCounted = { [settings] in
            RemoteSurvey.recordFailure(settings: settings)
        }
        // The trial's own two rungs of the same note slot, above the
        // one-speaker note `applyLicenseState()` drives: a Mac mid-trial is
        // not limited. Both are asked fresh on every rebuild, so the pill
        // follows every open with no clock of its own.
        popoverController.trialStateProvider = { [settings] in
            TrialClock.state(settings: settings)
        }
        popoverController.trialBannerOwedProvider = { [settings] in
            TrialClock.owedBanner(settings: settings)
        }
        popoverController.onTrialBannerShown = { [settings] banner in
            TrialClock.markBannerShown(banner, settings: settings)
        }
        popoverController.setLocalPrice(localPrice.formatted)
        // Metering-active gate (T-GATE): only compute/emit `.level` while the
        // popover is actually open. `backend as? MeteringControlling` is nil for
        // backends without the capability, so this is a no-op
        // there — mirrors the `LatencyConfigurable` optional-capability pattern.
        popoverController.onMeteringActiveChange = { [weak self] active in
            (self?.backend as? MeteringControlling)?.setMeteringActive(active)
        }
        // Bug T2: an Applications-card slider drive must reach the app's own
        // renderer immediately (low latency) — a `.currentDevice` app's LOCAL
        // playback stream, or an un-redirected app's leveled intercept — not only
        // after the persisted route round-trips through `updateAppRoutes`. No-ops
        // on backends without per-app rendering (`MockBackend`).
        popoverController.onSetLocalPlaybackVolume = { [weak self] volume, bundleID in
            (self?.backend as? AppRouteConfiguring)?.setLocalPlaybackVolume(
                volume: volume, bundleID: bundleID)
        }
        // EQ lives on the Speakers screen, never on the Mixer (owner decision
        // 2026-08-22): a row's "Equalizer…" is a DOOR, and this is the hinge —
        // it opens the surface on the speaker's own page (or Main Audio's,
        // which sits in the Speakers sidebar).
        popoverController.onOpenEqualizer = { [weak self] id in
            self?.showSurface(.speakers,
                              selecting: id == PopoverController.mainOutEQID
                                  ? .mainOut : .device(id: id))
        }
        // Pairing opens the macOS Bluetooth pane.
        popoverController.onPairBluetoothSpeaker = Self.openBluetoothPairing
        // BT-UI ghost pairings: recency feed for the Bluetooth subsection's
        // stale-to-the-bottom sort. Capability-gated like the hooks above —
        // nil on MockBackend, which sorts by name alone.
        popoverController.btLastUsedProvider = { [weak self] in
            (self?.backend as? BTOutputControlling)?.lastUsedDatesForBTDevices() ?? [:]
        }
        // BT-OFFSET-UI: the SYNC column's trim round-trip (live-applied to the
        // device's BTSyncedSink delay + persisted per device UID) and the
        // align-by-ear tick gate. Same capability posture as above.
        popoverController.onSetBTTrim = { [weak self] ms, deviceID, persist in
            (self?.backend as? BTOutputControlling)?
                .setBTSyncTrim(ms, forDevice: deviceID, persist: persist)
        }
        popoverController.btTrimProvider = { [weak self] deviceID in
            (self?.backend as? BTOutputControlling)?.btSyncTrim(forDevice: deviceID) ?? 0
        }
        // BT-SYNC-DRAWER T7: D10's real "tuned or never tuned" signal. `false`
        // without the capability, so a mock/dev popover starts every chip at
        // "Not set" and only the user's own edits mark one tuned.
        popoverController.btTrimIsSetProvider = { [weak self] deviceID in
            (self?.backend as? BTOutputControlling)?.btHasSyncTrim(forDevice: deviceID) ?? false
        }
        // BT-SYNC-DRAWER T3: the drawer's hard-stop range. `nil` fallback
        // matches the protocol's own default (full ±range) so a MockBackend
        // popover keeps working with no BT capability at all.
        popoverController.btTrimRangeProvider = { [weak self] deviceID in
            (self?.backend as? BTOutputControlling)?.btUsableTrimRangeMs(forDevice: deviceID)
                ?? (-BTSyncTrim.rangeMs...BTSyncTrim.rangeMs)
        }
        // Roadmap 056: the drawer's "Reset alignment" — delete the stored
        // measurement AND nudge, and re-push the live sink.
        popoverController.onResetBTAlignment = { [weak self] deviceID in
            (self?.backend as? BTOutputControlling)?.resetBTAlignment(forDevice: deviceID)
        }
        popoverController.onAlignTickActiveChange = { [weak self] active in
            (self?.backend as? BTOutputControlling)?.setBTAlignTickActive(active)
        }
        // The row's Equalizer door wears one mark when the curve is not flat.
        // The answer comes off `Device.eq` on the device model — the same
        // field the Speakers screen's detail pane reads, seeded by the backend
        // from `DeviceEQStore` — so the Mixer holds no tone state of its own.
        popoverController.deviceEQIsShaped = { [weak self] deviceID in
            self?.devicesByID[deviceID]?.eq.isFlat == false
        }
        // W4 — the alignment wizard's backend actuators, capability-gated like
        // everything above (a nil cast on MockBackend degrades to a no-op).
        popoverController.onBTWizardTrimPreview = { [weak self] ms, deviceID in
            (self?.backend as? BTOutputControlling)?
                .setBTWizardTrimPreview(ms, forDevice: deviceID)
        }
        popoverController.onBTWizardEndPreview = { [weak self] deviceID, keepMs in
            (self?.backend as? BTOutputControlling)?
                .endBTWizardTrimPreview(forDevice: deviceID, keepMs: keepMs)
        }
        popoverController.onBTWizardTickActive = { [weak self] active, target, reference in
            (self?.backend as? BTOutputControlling)?
                .setBTWizardTickActive(active, btTargetDeviceID: target,
                                       btReferenceDeviceID: reference)
        }
        popoverController.onBTWizardEndRun = { [weak self] in
            (self?.backend as? BTOutputControlling)?.endBTWizardRun()
        }
        popoverController.onBTWizardTempo = { [weak self] bpm in
            (self?.backend as? BTOutputControlling)?.setBTWizardTickTempo(bpm: bpm)
        }
        // Roadmap 064: the mic-probe measurement rides the wizard feed. Wired
        // ONLY when the backend can actually stage it, so a mock/dev run can
        // never reach the mic-permission prompt from the wizard.
        if backend is BTOutputControlling {
            popoverController.onStageBTMicProbe = { [weak self] levelStepDB, started, finished in
                (self?.backend as? BTOutputControlling)?
                    .stageBTMicProbe(levelStepDB: levelStepDB,
                                     onStarted: started, onFinished: finished)
            }
        }
        // Roadmap 056 Part A: a Bluetooth run measures the speaker's own
        // LATENCY (the Mac is the zero), stored beside the trim rather than
        // overwriting it.
        popoverController.remoteInviteStateProvider = { [weak self] in
            self?.remoteInviteState() ?? .notConnected
        }
        popoverController.btLatencyProvider = { [weak self] deviceID in
            (self?.backend as? BTOutputControlling)?.btMeasuredLatencyMs(forDevice: deviceID)
        }
        popoverController.btLatencyRangeProvider = { [weak self] deviceID in
            (self?.backend as? BTOutputControlling)?.btWizardLatencyRangeMs(forDevice: deviceID)
                ?? (-BTSyncTrim.rangeMs...BTSyncTrim.rangeMs)
        }
        popoverController.onBTWizardLatencyPreview = { [weak self] ms, deviceID, halfWidthMs in
            (self?.backend as? BTOutputControlling)?
                .setBTWizardLatencyPreview(ms, forDevice: deviceID, halfWidthMs: halfWidthMs)
        }
        popoverController.onBTWizardEndLatencyPreview = { [weak self] deviceID, keepMs in
            (self?.backend as? BTOutputControlling)?
                .endBTWizardLatencyPreview(forDevice: deviceID, keepMs: keepMs)
        }
        // T16: the drawer caption and the chip tooltip read where the applied
        // offset came from off the same report `btAlignmentReport` already
        // answers for the companion snapshot — no second read of the timing
        // store. `BTSpeakerTiming.Source` and `BTOffsetSource` share their
        // case names by construction (`RemoteInviteViewTests` pins both to
        // `AudioutProtocol.AlignmentSource`), so the rawValue round-trip never
        // fails for a source this Mac actually publishes.
        popoverController.btOffsetSourceProvider = { [weak self] deviceID in
            guard let source = (self?.backend as? BTOutputControlling)?
                .btAlignmentReport(forDevice: deviceID)?.source else { return nil }
            return BTOffsetSource(rawValue: source.rawValue)
        }
        // CAST-SYNC: a Cast row gets the same SYNC chip and drawer, over its
        // own store. Capability-gated like the Bluetooth hooks above, so a
        // mock/dev popover keeps every Cast chip on "Not set" and only the
        // session's own edits move it.
        popoverController.castOffsetProvider = { [weak self] deviceID in
            (self?.backend as? CastSyncOffsetControlling)?.castUserOffsetMs(forDevice: deviceID) ?? 0
        }
        popoverController.castOffsetIsSetProvider = { [weak self] deviceID in
            (self?.backend as? CastSyncOffsetControlling)?
                .castHasUserOffset(forDevice: deviceID) ?? false
        }
        popoverController.onSetCastOffset = { [weak self] ms, deviceID in
            (self?.backend as? CastSyncOffsetControlling)?
                .setCastUserOffsetMs(ms, forDevice: deviceID)
        }
        popoverController.onResetCastOffset = { [weak self] deviceID in
            (self?.backend as? CastSyncOffsetControlling)?.clearCastUserOffset(forDevice: deviceID)
        }
        // Roadmap 056 Part 1: the Mac's own row gets the identical SYNC
        // surface. The value lives in `AppSettings`, so reading and writing it
        // work under ANY backend — only the live apply is native-gated, exactly
        // like the Bluetooth hooks above.
        popoverController.localTrimProvider = { [weak self] in
            Double(self?.settings.syncOffsetMs ?? 0)
        }
        popoverController.localTrimIsSetProvider = { [weak self] in
            self?.settings.isSyncOffsetSet ?? false
        }
        popoverController.onSetLocalTrim = { [weak self] ms in
            guard let self else { return }
            self.settings.syncOffsetMs = Int(ms)
            (self.backend as? LocalSyncOffsetControlling)?.noteLocalSyncOffsetChanged()
        }
        popoverController.onResetLocalTrim = { [weak self] in
            guard let self else { return }
            // Cleared, not zeroed — `isSyncOffsetSet` reads the key's existence.
            self.settings.clearSyncOffset()
            (self.backend as? LocalSyncOffsetControlling)?.noteLocalSyncOffsetChanged()
        }
        popoverController.onLocalTrimPreview = { [weak self] ms in
            (self?.backend as? LocalSyncOffsetControlling)?.setLocalTrimPreview(ms)
        }
        popoverController.onLocalTrimEndPreview = { [weak self] keepMs in
            (self?.backend as? LocalSyncOffsetControlling)?.endLocalTrimPreview(keepMs: keepMs)
        }
        // The Mixer's first-run hint: shown until the user's first membership
        // toggle there, then never again.
        popoverController.membershipHintShownProvider = { [weak self] in
            !(self?.settings.mixerMembershipHintDismissed ?? true)
        }
        popoverController.onMembershipHintDismissed = { [weak self] in
            self?.settings.mixerMembershipHintDismissed = true
        }
        // Excluded apps (Settings › Audio) are un-routable: the popover reads this
        // to drop them from the Applications picker + rows.
        popoverController.isAppExcluded = { [weak self] bundleID in
            self?.excludedApps.isExcluded(bundleID) ?? false
        }
        // The popover can't ask macOS whether local-network access was denied —
        // that answer only exists in `SetupModel`. `permissionAuditModel` is the
        // app's live one (setup window or the automatic audit); no model yet this
        // launch reads as "not known denied", which is the dormant default.
        popoverController.localNetworkDeniedProvider = { [weak self] in
            self?.permissionAuditModel?.localNetworkStatus == .denied
        }

        // The one surface (U4). Every screen provider is lazy — the Scenes,
        // Speakers and Settings trees are only built when their tab is first
        // visited (Scenes and Speakers share one `MixerWindowController`) — and
        // the Mixer panel is claimed from the popover on its first mount.
        surface = AppSurfaceController(
            popoverController: popoverController,
            settings: settings,
            groupsContent: { [unowned self] in self.groupsScreenContent() },
            speakersContent: { [unowned self] in self.speakersScreenContent() },
            settingsContent: { [unowned self] in self.makeSettingsRoot() })
        // `survey sent` with usage statistics off, posted straight to PostHog
        // under the id the SDK sends this install's events with (its stored
        // distinct id, readable while opted out).
        surface.surveyDirectTarget = { [weak self] in
            guard let self, analyticsAvailable, let host = URL(string: postHogHost) else { return nil }
            return RemoteSurvey.DirectTarget(host: host, token: postHogProjectToken,
                                             distinctID: PostHogSDK.shared.getDistinctId(),
                                             appProperties: postHogAppProperties)
        }
        // The Scenes and Speakers content skips its rebuild while hidden (B8) and has no
        // window of its own to ask about visibility any more, so the surface
        // tells it which screen the user is looking at.
        // The screen published before this one; `nil` means the window was closed.
        var previousScreen: SurfaceScreen?
        surface.onPinChange = { [weak self] in
            guard let self else { return }
            self.statusItemController.setPanelOpen(self.surface.visibleScreen != nil && !self.surface.isPinned)
        }
        surface.onVisibleScreenChange = { [weak self] screen in
            let openedOntoMixer = previousScreen == nil && screen == .mixer
            previousScreen = screen
            if let self {
                self.statusItemController.setPanelOpen(self.surface.visibleScreen != nil && !self.surface.isPinned)
            }
            self?.mixerWindowController?.setVisibleTab(
                screen == .groups ? .scenes : screen == .speakers ? .speakers : nil)
            // Settings' panes are built once and cached for the process's
            // life, so a phone-driven connect-volume/buffer change would show
            // the launch-time value forever. Reconciled on appearance rather
            // than on the write: nobody can be dragging a control on a screen
            // that is only now becoming visible.
            if screen == .settings { self?.settingsRootController?.reloadFromSettings() }
            if screen == .mixer, let self {
                self.refreshRemoteConfig(minimumInterval: 3600)
                // A limited install re-asks the server on every open, so a key
                // bought elsewhere lifts the limit without a relaunch.
                if LicenseGate.limitsToOneSpeaker(settings: settings) {
                    LicenseValidator(settings: settings).validate { [weak self] _ in
                        self?.applyLicenseState()
                        self?.groupController?.licenseAnswered()
                    }
                }
                // The consent ask comes on the open after the thank-you card.
                // Only an open from closed counts: a tab switch away from the
                // Mixer retires the card, and switching back must not raise the
                // ask seconds after the thanks.
                if openedOntoMixer { presentConversionConsentAskIfDue() }
            }
        }

    }

    /// Route pruning, the two `NSWorkspace` app-lifecycle observers and the
    /// sleep/wake pair.
    @MainActor
    private func wireSystemObservers() {
        // Enforce the precedence up front: prune any persisted route for an
        // already-excluded app (e.g. excluded in a previous session).
        pruneRoutesForExcludedApps()
        // NO persisted redirect of any kind survives a full Audiout restart —
        // every launch starts with every application on "Follows main output"
        // (product decision, 2026-07-26: live testing showed restored
        // `.currentDevice` routes going live at launch, silently starting
        // captures/exclusions the user never asked for that session). Mirrors
        // the existing "the live routing set is not auto-resumed at launch"
        // discipline (AudioutCore/AGENTS.md) at the per-app level. Called
        // BEFORE the initial `pushAppRoutesToBackend()` below so the backend
        // never sees a stale redirect even transiently at launch.
        appRouting.clearAllRedirectsAtLaunch()
        // Seed the backend with the persisted route table + excluded set (T7). A
        // prune/clear above would already have pushed via `onRoutesDidChange`, but
        // that fires only when something changed — this unconditional push syncs
        // the loaded routes even when nothing was pruned/cleared.
        pushAppRoutesToBackend()

        // A routed app quitting now RESETS its route (product decision 2026-07-22):
        // a per-app redirect to a speaker no longer silently persists across the
        // routed app's own quit/relaunch — which is what let a stale route re-tap
        // (and, before the cold-prompt guard, re-prompt) on a later launch.
        // `resetDeviceRoute` reverts a `.device` redirect back to `.noRedirect` and
        // fires `onRoutesDidChange` → `pushAppRoutesToBackend()`, tearing the
        // per-app tap down through the SAME un-route path a manual change takes —
        // but ONLY for a `.device` route: it deliberately leaves a `.currentDevice`
        // ("play on this Mac") route untouched (see its own doc comment), so on its
        // own it can't tear down THAT tap on quit — it would otherwise leak
        // (registered in coreaudiod against a dead pid) forever. Forwarding to
        // `backend.handleAppTerminated` below covers both cases directly (capture
        // lifecycle, orthogonal to `resetDeviceRoute`'s route persistence) —
        // called FIRST so its routed/local membership check sees the pre-reset
        // state rather than racing `resetDeviceRoute`'s own cascade having already
        // changed it. Core can't observe AppKit notifications itself, so this is
        // the one place that forwards the quit across the boundary. Never
        // explicitly removed: this observer's lifetime is the app's own
        // (AppDelegate is never deallocated before termination).
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard
                let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                    as? NSRunningApplication,
                let bundleID = app.bundleIdentifier
            else { return }
            (self?.backend as? AppRouteConfiguring)?.handleAppTerminated(bundleID: bundleID)
            self?.appRouting.resetDeviceRoute(bundleID: bundleID)
            // Companion (T7): the quit app leaves `addableApps` / flips its
            // route row's `isRunning`. The reset above only fires
            // `onRoutesDidChange` when a `.device` route actually existed, so
            // this explicit schedule covers the routeless/`currentDevice` case.
            // FIX-B2 finding 2b: this edge (with the launch twin below) is
            // what keeps the cached running-app list honest.
            self?.companionCoordinator.invalidateRunningAppsCache()
            self?.companionCoordinator.scheduleBroadcast()
        }

        // T4 (bug fix): a routed app that quit and relaunched got no capture
        // restart — the persisted route stayed but the live tap was never
        // re-established. Forward the launch so the backend can restart capture
        // and clear the offline indicator the terminate observer raised.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard
                let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                    as? NSRunningApplication,
                let bundleID = app.bundleIdentifier
            else { return }
            (self?.backend as? AppRouteConfiguring)?.handleAppLaunched(bundleID: bundleID)
            // An app that just launched may have shipped a new icon; drop the
            // cached copy so the next read re-fetches it.
            AppIconCache.invalidate(bundleID: bundleID)
            // Companion (T7): the launched app joins `addableApps` (or flips
            // its existing route row's `isRunning`). FIX-B2 finding 2b: also
            // invalidate the cached running-app list on this edge.
            self?.companionCoordinator.invalidateRunningAppsCache()
            self?.companionCoordinator.scheduleBroadcast()
        }

        // B6b: the app has ZERO sleep/wake awareness otherwise — sleep silently
        // severs the RTSP/PTP sockets and the intent-keyed capture gate would keep
        // the Mac muted forever if a receiver never returned. Proactively disconnect
        // cleanly on sleep (intent preserved) and re-converge on wake; the backend
        // arms a fallback watchdog (below) that un-mutes the Mac if nothing comes
        // back. Core can't observe `NSWorkspace` notifications (AppKit), so the seam
        // is driven from here. Never explicitly removed — AppDelegate's lifetime is
        // the app's own, like the app-lifecycle observers above.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.backend.handleSystemWillSleep() }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.backend.handleSystemDidWake() }
        // Seed the backend with the persisted wake-restore fallback (B6b) before it
        // can ever wake; the Settings pane re-pushes on change.
        pushWakeRestoreSetting()

    }

    /// The first-run block, the first-open licence gate, the mid-session
    /// grant detector and the revocation watch — whichever of them this
    /// launch needs.
    @MainActor
    private func runGateOrStart() {
        runFirstRunGateAndStartBackend()
        // First-open licence gate: for a purchased build
        // (`AudioutLicenseServerURL` in Info.plist) with no key and no trial,
        // drawn over the live Mixer once Setup (if it opened) is done. An ended
        // trial or a refused key never meets it — it runs limited to one
        // speaker (`LicenseGate.limitsToOneSpeaker`). A build from source
        // carries no server URL and never gates.
        if LicenseGate.shouldPresent(settings: settings) {
            log("Audiout launched — first-open license gate")
            if onboardingWindowController != nil || setupAwaitsRemoteConfig != nil {
                licenseGateAwaitsSetup = true
            } else {
                presentLicenseGate()
            }
        }

        // T6-rev: arm the mid-session grant detector. Both launch branches above
        // reach here, because a first-run user is the MOST likely to grant while
        // this process is already running — and this process's own
        // `TCCAccessPreflight` read is cached for its whole lifetime, so without
        // this the app would keep refusing its own taps until the user quit and
        // relaunched, even though macOS had already authorized it.
        //
        // Armed only when the grant isn't already in place: an already-granted
        // launch has nothing to detect (`kick` would short-circuit on every
        // trigger anyway), and leaving it unarmed also leaves the Darwin
        // registration — and its unretained back-pointer — unmade.
        // NOTE: the observer's ONLY job is to latch the fresh grant
        // (`SystemAudioCaptureTCC.recordFreshGrant`), so `isGranted()` starts
        // answering true in THIS process — a mid-session grant is otherwise
        // invisible to it for the process's whole life (the TCC read is
        // process-lifetime cached). Nothing auto-resumes off the back of it:
        // the app deliberately starts empty, per-app `.device` routes are
        // cleared at launch (`AppRoutingController.clearAllRedirectsAtLaunch()`),
        // and the user re-picks a destination themselves. The latch is what
        // makes that re-pick actually produce audio without a relaunch.
        if SystemAudioCaptureTCC.effectiveStatus() != .granted {
            permissionObserver.start()
        }

        // Revocation watch: if a REQUIRED permission (audio capture, local
        // network, PTP helper — NOT Remote Control, an enhancement) gets turned
        // off after setup already completed, force onboarding back open with a
        // banner rather than silently degrading. Reactivate and wake are the two
        // moments a permission flip made elsewhere (System Settings, or the PTP
        // helper's Login Items toggle) is most likely to have just happened.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            // `queue: .main` guarantees this runs on the main thread; `MainActor
            // .assumeIsolated` tells the compiler what the queue already
            // guarantees (same idiom `OnboardingViewController`'s Timer closures
            // use for the identical shape of problem).
            MainActor.assumeIsolated {
                guard let self else { return }
                self.auditRequiredPermissionsIfNeeded()
                self.refreshSpeakerBluetoothAccess()
                // Re-check the grant out-of-process, exactly as the wake
                // handler below does — and for a sharper reason here. Coming
                // back from System Settings IS the reactivation: it is the one
                // moment the user has just granted System Audio, and this
                // process's own TCC read is cached for its whole life, so the
                // audit that just ran cannot see the grant it is looking for.
                // Only a freshly spawned `tcc-probe` can (see
                // `PermissionStateObserver`), and its verdict sets the latch
                // that makes `isGranted()` — and the Setup screen's own silent
                // read — finally answer honestly. Cheap and self-limiting: the
                // runner single-flights, and the observer goes inert for good
                // once the grant lands.
                self.permissionObserver.kick(source: "reactivate")
                // A fast user switch or a login-window trip can leave the
                // volume-key tap installed but disabled, which reads as the
                // keys silently dying. No-op unless we own the volume.
                self.volumeKeyInterceptor.reassertIfOwned()
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.auditRequiredPermissionsIfNeeded()
                // Re-check the grant on wake so the latch is current. This does
                // NOT resume anything — the app's own sleep/wake reconnect
                // (`NativeBackend.handleSystemDidWake`) is what brings a live
                // stream back; this only keeps `isGranted()` honest.
                self.permissionObserver.kick(source: "wake")
                // Sleep can leave the volume-key tap disabled or gone. No-op
                // unless we own the volume.
                self.volumeKeyInterceptor.reassertIfOwned()
                // A Mac asleep for days wakes with a proof near its end.
                self.licenseProofRefresher?.refreshIfNeeded()
            }
        }

    }

    /// The first-run Setup gate (permission priming defers the backend) or the
    /// immediate backend start with its live TCC re-checks. Extracted verbatim
    /// from `applicationDidFinishLaunching`; every launch runs it exactly once.
    @MainActor
    private func runFirstRunGateAndStartBackend() {
        // First-run priming: on the native path, explain BOTH permissions before
        // either system prompt fires. We hold the backend (its discovery triggers
        // the Local Network prompt) until the user has seen the setup screen —
        // otherwise the OS dialog would be their first exposure to the ask, which
        // is the exact thing this flow exists to prevent. Every other launch (and
        // every non-native backend) starts immediately.
        let presentOnLaunch = SetupModel.shouldPresentOnLaunch(settings: settings, backendKind: backendKind)
        // T5: the onboarding-presentation gate's decision + the inputs behind
        // it. `hasCompletedSetup` is the "setup says done/granted" side of
        // tonight's bug; the live `SystemAudioCaptureTCC.isGranted()` read
        // just below (logged separately) is the "real gate" side — together
        // they let a reader see the exact moment those two disagree.
        Telemetry.log(.permission, "onboarding_gate", [
            "site": "AppDelegate.launch.shouldPresentOnLaunch",
            "decision": presentOnLaunch ? "present" : "skip",
            "hasCompletedSetup": "\(settings.hasCompletedSetup)",
            "backendKind": "\(backendKind)",
        ])
        if presentOnLaunch {
            log("Audiout launched (backend: \(type(of: backend))) — first-run setup")
            // A fresh install has no stored app-config.json yet, so a Setup
            // built now would leave out the iPhone card whatever the website
            // says. Wait for the launch fetch; any stored file, even an old
            // one, answers at once.
            if settings.remoteConfigData == nil, !launchRemoteConfigFetched {
                setupAwaitsRemoteConfig = { [weak self] in self?.presentSetup() }
            } else {
                presentSetup()
            }
        } else {
            startBackendIfNeeded()
            log("Audiout launched (backend: \(type(of: backend)))")
            // Existing users who completed onboarding before the PTP helper
            // daemon existed never got `register()` called — it previously only
            // ran from `OnboardingViewController.viewDidLoad`, which this launch
            // path skips entirely. Give every native-backend launch one silent
            // registration attempt so their Login Items entry appears too.
            registerPTPHelperIfNeeded()
            healPTPHelperZombieIfNeeded()
            // If audio capture is already NOT granted at launch (revoked or reset
            // since setup completed), present setup NOW — synchronously, since the
            // grant is a silent read — so it's the first thing on screen. Without
            // this, setup only reappeared via the async reactivate/wake audit,
            // which lagged the launch: the user saw the popover first (a menu-bar
            // click, `onboardingWindowController` still nil) and setup flashed in
            // after. Local Network / PTP gaps are still caught by that audit.
            //
            // T4 (B1): reads `effectiveStatus()`, NOT `isGranted()` — `isGranted()`
            // collapses `.undetermined` to `false`, which used to fire the
            // alarming `.permissionLost` "your permission was turned off" banner
            // for a user who simply never granted it yet (Done doesn't require a
            // grant — see `OnboardingViewController`'s Done handler), a SECOND
            // false-banner path that never showed up in the probe telemetry at
            // all. Only an explicit `.denied` — something WAS decided and is now
            // off — gets the alarm; `.undetermined` takes the same friendly
            // `.firstRun` path the popover-open check below uses, one-shot-gated
            // by `presentSetupForUndeterminedIfNeeded()` so the two call sites
            // can't double-present.
            let effectiveAudioStatus = SystemAudioCaptureTCC.effectiveStatus()
            // T5: the live-permission-triggered half of the gate. Logged
            // unconditionally (not only when it re-presents) so the common
            // "still granted" case is on record too, not just the exception —
            // and `backendKind` is included because this specific check, unlike
            // `shouldPresentOnLaunch` above, runs regardless of backend kind.
            Telemetry.log(.permission, "onboarding_gate", [
                "site": "AppDelegate.launch.liveAudioCaptureCheck",
                "decision": (onboardingWindowController == nil && effectiveAudioStatus != .granted) ? "present" : "skip",
                "hasCompletedSetup": "\(settings.hasCompletedSetup)",
                "backendKind": "\(backendKind)",
                "effectiveStatus": "\(effectiveAudioStatus)",
            ])
            switch effectiveAudioStatus {
            case .denied:
                if onboardingWindowController == nil {
                    log("Audio capture explicitly denied at launch — presenting setup")
                    presentSetup(reason: .permissionLost([.audioCapture]))
                }
            case .undetermined:
                presentSetupForUndeterminedIfNeeded()
            case .granted:
                break
            }
        }
    }

    /// Draw the first-open licence gate over the surface and open the surface
    /// on the Mixer. There is no way past it but a key, a trial, or, on a Mac
    /// that has held a paid licence, one speaker; the panel's Quit is the way
    /// out. Its pass re-applies licence state and takes it
    /// away.
    @MainActor
    private func presentLicenseGate() {
        if licenseGateController == nil {
            let gate = LicenseGateViewController(
                settings: settings,
                openURL: { NSWorkspace.shared.open($0) },
                onPassed: { [weak self] in
                    guard let self else { return }
                    self.licenseGateController = nil
                    self.surface.dismissLicenseGate(animated: true)
                    self.applyLicenseState()
                    // Same as `license.onLicenseChanged` below: a key entered at
                    // the gate registers the device now, not at the next launch.
                    LicenseCheckIn(settings: self.settings).checkInIfNeeded()
                    // A trial handed out by the gate has no key yet, and the
                    // launch path is long past — the reachability monitor
                    // watches for network CHANGES, and an already-online Mac
                    // gets none. Without this ask, such a trial stays unknown
                    // to the server until the next launch: no key on the Buy
                    // link, no device row, no event.
                    TrialRegistrar.registerIfNeeded(
                        settings: self.settings,
                        completion: { [weak self] registered in
                            guard registered else { return }
                            self?.useNewTrialKey()
                        })
                })
            licenseGateController = gate
            gate.setLocalPrice(localPrice.formatted)
            surface.presentLicenseGate(gate)
            // The gate says what the one-speaker note says, so the note
            // waits; the pass's `applyLicenseState` brings it back if the Mac
            // is still limited.
            popoverController?.setUnregisteredNote(nil)
        }
        // At launch the menu bar icon has no place yet; wait for it so the
        // surface opens under it.
        whenStatusItemPlaced { [weak self] anchor, placed in
            self?.showSurface(.mixer, anchorRect: anchor, pointsAtAnchor: placed)
        }
    }

    /// What a freshly issued trial key changes, the moment it is stored.
    ///
    /// The key is a licence key like any other, so it takes the same three
    /// steps a typed key takes: the device is counted against it, the server is
    /// asked what it thinks of it, and `applyLicenseState` re-reads the app for
    /// it — which is what puts it on the update feed's authorization header.
    /// The Buy link needs no step of its own: `AppSettings.buyURL` composes the
    /// trial's `?t=` when the link is opened, so it carries the key from the
    /// moment one is stored.
    ///
    /// Both registrar callers land here on the server's `previously_paid`
    /// refusal too, which ends the trial and leaves no key. The gate comes back
    /// at once so its "Continue on one speaker" line explains why, rather than
    /// at the next launch. It cannot loop: tapping Continue stores
    /// `hasChosenOneSpeaker`, which `shouldPresent` reads, and the gate's pass
    /// asks the registrar again only for a running trial, which this Mac no
    /// longer has.
    @MainActor
    private func useNewTrialKey() {
        LicenseCheckIn(settings: settings).checkInIfNeeded()
        LicenseValidator(settings: settings).validate { [weak self] _ in
            self?.applyLicenseState()
            self?.groupController?.licenseAnswered()
        }
        applyLicenseState()
        if LicenseGate.shouldPresent(settings: settings) {
            // Setup first, as at launch: the gate waits for it to close.
            if onboardingWindowController != nil || setupAwaitsRemoteConfig != nil {
                licenseGateAwaitsSetup = true
            } else {
                presentLicenseGate()
            }
        }
    }

    /// Offer to fix it when Gatekeeper is running us from its randomized
    /// read-only mount ("app translocation") — what happens when a downloaded
    /// app is opened straight out of Downloads or a mounted disk image.
    ///
    /// It matters because the path changes on every launch and the bundle
    /// cannot be written: "Launch at login" registers a location that will not
    /// exist next time, and the PTP helper's registration is pinned the same
    /// way. The default button copies the running bundle into `/Applications`,
    /// strips quarantine from the copy so it is never translocated again, then
    /// quits this process and reopens the copy. The other button quits, so
    /// the app never runs from the temporary location at all. There is no
    /// "don't show again" flag, because a translocated launch is transient by
    /// nature: moving the app to Applications ends it permanently.
    ///
    /// Runs as the first thing in `applicationDidFinishLaunching`, before the
    /// licence gate and Setup, so a user who takes the move never sees a
    /// permission prompt from the copy that is about to quit. The move path
    /// ends in a hard `exit(0)` rather than the normal quit, because
    /// `applicationShouldTerminate` dereferences objects that are not built yet
    /// at this point in launch (see `moveToApplicationsAndRelaunch()`).
    ///
    /// The check never fires for a dev build (`swift run`, or an app run from
    /// the build directory) — translocation only applies to a quarantined
    /// bundle.
    @MainActor
    private func offerMoveToApplicationsIfTranslocated() {
        guard AppTranslocation.isTranslocated(bundleURL: Bundle.main.bundleURL) else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Audiout is running from a temporary location"
        alert.informativeText = """
            macOS is running Audiout from a temporary read-only location, so \
            \u{201C}Launch at login\u{201D} and speaker sync can\u{2019}t keep \
            working. Move Audiout to your Applications folder now? Audiout \
            will quit and reopen from there.
            """
        alert.addButton(withTitle: "Move to Applications")
        alert.addButton(withTitle: "Quit")
        // Either way this process ends here: the app never runs from the
        // temporary location (owner's call, 2026-09-12), because a launch
        // that continued would register the helper and "Launch at login"
        // against a path that is gone next time. Same hard exit as the move
        // path, for the same reason: nothing has been built yet.
        guard alert.runModal() == .alertFirstButtonReturn else { exit(0) }
        moveToApplicationsAndRelaunch()
    }

    /// Copies the running (translocated) bundle into `/Applications`, strips
    /// quarantine from the copy, then quits this process so the copy can
    /// relaunch in its place. Every failure branch falls back to the plain
    /// "move it yourself" alert and leaves this process running untouched.
    ///
    /// The copy is made under a staging name in `/Applications` first and only
    /// renamed into place once it is complete: a copy that fails (no admin
    /// rights, full disk) must not have already cost the user the working
    /// install that was there. The rename is atomic because staging and
    /// destination sit on the same volume.
    ///
    /// The relaunch waits for this process to fully exit before reopening the
    /// copy. `AppRelaunchCommand.shellInvocation` builds that wait, and its own
    /// doc comment explains why the new copy must not start until this process
    /// has exited.
    @MainActor
    private func moveToApplicationsAndRelaunch() {
        let destination = AppTranslocation.applicationsDestination(for: Bundle.main.bundleURL)

        if let bundleID = Bundle.main.bundleIdentifier {
            let myPID = ProcessInfo.processInfo.processIdentifier
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { $0.processIdentifier != myPID }
            guard others.isEmpty else {
                log("Move to Applications: another copy of \(bundleID) is already running; not replacing it")
                presentMoveFallbackAlert()
            }
        }

        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(destination.lastPathComponent + ".audiout-incoming")
        try? FileManager.default.removeItem(at: staging)

        do {
            try FileManager.default.copyItem(at: Bundle.main.bundleURL, to: staging)
        } catch {
            log("Move to Applications: copy failed: \(error.localizedDescription)")
            try? FileManager.default.removeItem(at: staging)
            presentMoveFallbackAlert()
        }

        let stripQuarantine = Process()
        stripQuarantine.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        stripQuarantine.arguments = ["-d", "-r", "com.apple.quarantine", staging.path]
        do {
            try stripQuarantine.run()
            stripQuarantine.waitUntilExit()
            guard stripQuarantine.terminationStatus == 0 else {
                log("Move to Applications: xattr exited \(stripQuarantine.terminationStatus)")
                try? FileManager.default.removeItem(at: staging)
                presentMoveFallbackAlert()
            }
        } catch {
            log("Move to Applications: xattr failed to launch: \(error.localizedDescription)")
            try? FileManager.default.removeItem(at: staging)
            presentMoveFallbackAlert()
        }

        if FileManager.default.fileExists(atPath: destination.path) {
            do {
                try FileManager.default.trashItem(at: destination, resultingItemURL: nil)
            } catch {
                log("Move to Applications: failed to trash existing \(destination.path): \(error.localizedDescription)")
                try? FileManager.default.removeItem(at: staging)
                presentMoveFallbackAlert()
            }
        }

        do {
            try FileManager.default.moveItem(at: staging, to: destination)
        } catch {
            log("""
                Move to Applications: renaming \(staging.path) to \(destination.path) failed: \
                \(error.localizedDescription). The previous copy is in the Trash and the new \
                one is left at \(staging.path), so it stays the only usable copy.
                """)
            presentMoveFallbackAlert()
        }

        let relaunch = Process()
        let invocation = AppRelaunchCommand.shellInvocation(
            pid: ProcessInfo.processInfo.processIdentifier,
            bundlePath: destination.path
        )
        relaunch.executableURL = URL(fileURLWithPath: invocation[0])
        relaunch.arguments = Array(invocation.dropFirst())
        do {
            try relaunch.run()
        } catch {
            log("Move to Applications: relaunch failed to start: \(error.localizedDescription)")
            presentMoveFallbackAlert()
        }

        log("Moved to Applications; quitting so the copy at \(destination.path) can take over")
        settings.installMoveUnreported = true
        // Nothing has been built yet at this point in launch: no backend
        // started, no group controller, no Touch Bar ownership, no companion
        // server. The normal quit path would tear down objects that don't
        // exist yet. `applicationShouldTerminate` dereferences the
        // not-yet-assigned `groupController`, which crashed a live test on
        // 2026-09-12. The relaunch shell only needs this pid to disappear,
        // which a hard exit satisfies.
        exit(0)
    }

    /// The "move it yourself" wording, shown whenever the automatic move
    /// can't proceed (another copy running, copy or quarantine-strip failure,
    /// relaunch failure). Quits afterwards: the app never runs from the
    /// temporary location, see `offerMoveToApplicationsIfTranslocated()`.
    @MainActor
    private func presentMoveFallbackAlert() -> Never {
        let alert = NSAlert()
        alert.messageText = "Audiout is running from a temporary location"
        alert.informativeText = """
            macOS is running Audiout from a temporary read-only location and \
            couldn\u{2019}t move itself. Move Audiout to your Applications \
            folder and open it from there.
            """
        alert.addButton(withTitle: "Quit")
        alert.runModal()
        exit(0)
    }

    /// Register the PTP helper daemon once at launch, outside onboarding
    /// (T6 follow-up). Registering shows no system prompt of its own (see
    /// `PTPHelperManaging.register()`'s doc comment) — it just adds a disabled
    /// Login Items entry — so it's safe to fire unconditionally. Gated to
    /// `.notRegistered` (skip the no-op call once already registered) and to
    /// the native backend, same posture as `SetupModel.shouldPresentOnLaunch`:
    /// the mock path doesn't use the helper at all.
    @MainActor
    private func registerPTPHelperIfNeeded() {
        guard case .native = backendKind else { return }
        let ptpHelper = permissionProviders.ptpHelper
        guard ptpHelper.status == .notRegistered else { return }
        do {
            try ptpHelper.register()
            log("PTP helper registered at launch (existing-user path)")
        } catch {
            log("PTP helper registration failed at launch: \(error)")
        }
    }

    /// One-shot launch-time auto-heal for the PTP helper "zombie" state
    /// (T-ZOMBIE, T4): `SMAppService` reports `.enabled` (Login Items approved)
    /// yet launchd has no loaded job for the label, so every AirPlay 2 session
    /// silently loses its shared clock. WHY `auditRequiredPermissionsIfNeeded()`
    /// just below can't catch this: that audit is a STATUS-only read
    /// (`SetupModel.auditRequiredPermissions()` calls `PTPHelperManaging
    /// .status`), and a zombie helper reports `.enabled` right through it — a
    /// status-only check PASSES a zombie silently. Only an ACTIVE liveness probe
    /// distinguishes an `.enabled`-but-dead job from a genuinely healthy one,
    /// which is exactly what `PTPHelperReconciler.reconcile()` runs. This method
    /// is both the detection and the auto-repair; a false zombie verdict on a
    /// valid, merely-contended connection is impossible by construction (only
    /// `XPC_ERROR_CONNECTION_INVALID` ever maps to `.zombie` — see
    /// `PTPLivenessProbeResult`), so healing here can never tear down a daemon
    /// that is still mid-takeover for its ports.
    ///
    /// `reconcile()` is async (a bounded XPC probe, ~1.5s worst case), so this
    /// fires it inside its own `Task` rather than awaiting inline — launch must
    /// never block on it. Native-backend-gated, same posture as
    /// `registerPTPHelperIfNeeded()` above: the mock path never registers the
    /// helper, so there is nothing to reconcile. On `.healed`
    /// landing back in `.requiresApproval`, or on `.healFailed` (the auto-heal
    /// itself didn't work and the user needs the manual recovery), presents the
    /// `.permissionLost([.ptpHelper])` approval screen — guarded on
    /// `onboardingWindowController == nil`, the same guard the launch-time
    /// audio-capture `.permissionLost` call site above uses, so this can't
    /// double-present against another site opening onboarding first.
    @MainActor
    private func healPTPHelperZombieIfNeeded() {
        guard case .native = backendKind else { return }
        let reconciler = PTPHelperReconciler(helper: permissionProviders.ptpHelper)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await reconciler.reconcile()
            switch outcome {
            case .healed(let newStatus) where newStatus == .requiresApproval:
                self.log("PTP helper zombie healed at launch — re-registration needs Login Items approval")
                if self.onboardingWindowController == nil {
                    self.presentSetup(reason: .permissionLost([.ptpHelper]))
                }
            case .healFailed:
                self.log("PTP helper zombie heal failed at launch — surfacing manual recovery")
                if self.onboardingWindowController == nil {
                    self.presentSetup(reason: .permissionLost([.ptpHelper]))
                }
            case .notEnabled, .healthy, .indeterminate, .healed:
                break
            }
        }
    }

    /// The automatic post-onboarding revocation check, run from reactivate/wake.
    /// Builds/reuses `permissionAuditModel`, audits the three required
    /// permissions with SILENT/functional reads only (`SetupModel.auditRequiredPermissions()`
    /// — never an audible probe, never an untouched prompt), and force-reopens
    /// onboarding with the `.permissionLost` banner if anything's unmet.
    @MainActor
    private func auditRequiredPermissionsIfNeeded() {
        guard !HeadlessRuntime.isActive else { return }
        guard settings.hasCompletedSetup else { return }
        guard onboardingWindowController == nil else { return }
        guard case .native = backendKind else { return }
        guard !isAuditingRequiredPermissions else { return }
        if let cooldownUntil = permissionAuditCooldownUntil, Date() < cooldownUntil { return }

        let model = permissionAuditModel ?? makeSetupModel()
        permissionAuditModel = model
        // The kept model is reused for its Local Network state, but its
        // iPhone card must follow the website and Allow switches as they are
        // now, for a `.permissionLost` reopen.
        model.refreshRemoteAppAvailability()

        isAuditingRequiredPermissions = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            let unmet = await model.auditRequiredPermissions()
            self.isAuditingRequiredPermissions = false
            // The audit re-read Local Network; the Speakers screens show it.
            self.mixerWindowController?.refreshSpeakerPresentation()
            // Re-check onboarding isn't already open — the audit's awaits give a
            // window for another trigger (or the user) to have opened it since.
            guard !unmet.isEmpty, self.onboardingWindowController == nil else { return }
            self.log("Required permission(s) turned off since setup completed: \(unmet) — reopening setup")
            self.presentSetup(reason: .permissionLost(unmet), model: model)
        }
    }

    /// One construction site for the permission model, so the iPhone card
    /// starts from the live phone count wherever Setup is built. Whether the
    /// card exists at all is the model's own read of the Allow switch.
    @MainActor
    private func makeSetupModel() -> SetupModel {
        let model = SetupModel(
            providers: permissionProviders,
            settings: settings,
            // Only an install that is NOT default-on gets the usage-statistics
            // card — a paid buyer. Trial and first-launch installs collect by
            // default and are asked later, if they convert, so the card would
            // contradict what is already happening.
            localNetworkGated: SetupModel.osGatesLocalNetwork,
            usageStatsAvailable: Analytics.isAvailable && !settings.telemetryDefaultOn)
        model.noteRemoteAppClientCount(companionCoordinator.clientCount)
        return model
    }

    /// Present the friendly `.firstRun` Setup window in response to an
    /// `.undetermined` audio-capture verdict — shared by the launch-time
    /// check (B1) and the popover-open check (B2), the two independent sites
    /// that each discover `.undetermined` on their own. `.undetermined` means
    /// "not yet decided," not "revoked," so this is deliberately the calm
    /// first-run presentation, never the `.permissionLost` alarm banner.
    ///
    /// Four guards, all required (T4/B3):
    /// 1. `onboardingWindowController == nil` — `presentSetup` itself already
    ///    re-fronts rather than double-presenting even without this (see its
    ///    own reentrancy guard), but checking here first avoids flipping
    ///    ``didAutoPresentSetupForUndetermined`` for no reason when a window
    ///    is already up for some unrelated reason.
    /// 2. `!didAutoPresentSetupForUndetermined` — once per app session, not
    ///    on every popover click.
    /// 3. `permissionAuditCooldownUntil` — the SAME cooldown a
    ///    `.permissionLost` dismissal already arms (`presentSetup`'s
    ///    `onFinished`), so this friendly path can't immediately re-pop right
    ///    after the user just dismissed the alarm banner without granting —
    ///    it would otherwise fight the reactivate/wake audit's own cooldown
    ///    wait.
    /// 4. Setting the flag BEFORE calling `presentSetup`, not after — so a
    ///    caller cannot re-enter this method (there is none today, but the
    ///    ordering itself is what makes "once per session" true regardless).
    ///
    /// Returns whether it actually presented, so a caller that would
    /// otherwise ALSO open something else in the same gesture (the popover
    /// click, B2) can skip that when Setup just took over instead.
    @discardableResult
    @MainActor
    private func presentSetupForUndeterminedIfNeeded() -> Bool {
        // First-run Setup is already owed, waiting on app-config.json: let
        // that one open, with the iPhone card the website asks for.
        if setupAwaitsRemoteConfig != nil { return true }
        guard onboardingWindowController == nil else { return false }
        guard !didAutoPresentSetupForUndetermined else { return false }
        if let cooldownUntil = permissionAuditCooldownUntil, Date() < cooldownUntil { return false }
        didAutoPresentSetupForUndetermined = true
        presentSetup(reason: .firstRun)
        return true
    }

    /// Start the backend exactly once. Subscribes to the event stream BEFORE
    /// `start()` so the initial `deviceAdded` burst isn't missed. On first-run
    /// native this runs when onboarding is dismissed; otherwise at launch.
    @MainActor
    private func startBackendIfNeeded() {
        guard !backendStarted else { return }
        backendStarted = true
        subscribeToBackendEvents()
        backend.start()
        companionCoordinator.updateServerState()
    }

    /// Build (or reuse) a ``SetupModel`` (production probes) + onboarding window
    /// and present it. Used for first-run, "Open Setup…", the automatic
    /// permission-revocation reopen (`auditRequiredPermissionsIfNeeded`), and the
    /// undetermined-verdict popover-open path (`onButtonClicked`). `onFinished`
    /// starts the backend if it hasn't already (first run) and is a guarded
    /// no-op on a re-run (backend already streaming).
    ///
    /// **REENTRANCY GUARD (fix for a live-reported bug: "the setup window will
    /// just close even though I haven't finished").** A second call while a
    /// Setup window is ALREADY open used to construct a brand-new controller
    /// and overwrite `onboardingWindowController` with it. That drops the app's
    /// only strong reference to the OLD controller — and releasing a window
    /// controller whose window is still on screen tears the window down as
    /// part of that release, which fires `windowWillClose` → `dismiss()` →
    /// `onFinished` on the OLD controller. So a reentrant call didn't just fail
    /// to show a second window — it silently CLOSED THE FIRST ONE and ran its
    /// finish side effects (`startBackendIfNeeded`, `pushAppRoutesToBackend`,
    /// `showPopoverHome`) before the user had actually finished. Three of five
    /// call sites happened to already guard `onboardingWindowController == nil`
    /// before calling this; "Open Setup…" (`onRunSetupAgain`) did not,
    /// and the popover-open check this task adds would have been a sixth
    /// unguarded site — so the fix belongs HERE, unconditionally, rather than
    /// as yet another guard every caller has to remember to add. When a window
    /// is already open, this simply re-fronts it and returns — no new model,
    /// no new controller, no risk of the drop-and-tear-down above.
    ///
    /// The incoming `reason` is NOT applied to an already-open window: no
    /// existing caller can actually reach the re-front branch with
    /// `.permissionLost` (every `.permissionLost` call site already guards
    /// `onboardingWindowController == nil`), so there is no live case that
    /// needs an "upgrade," and silently reinterpreting an open `.firstRun`
    /// window as `.permissionLost` would risk showing the "permission turned
    /// off" alarm banner without the explicit denial the locked design
    /// requires it to have (see `onButtonClicked`'s doc comment). A future
    /// caller that genuinely needs to upgrade an open window's banner should
    /// do so deliberately, respecting that rule — this method does not
    /// preempt that decision by guessing.
    ///
    /// - Parameters:
    ///   - reason: `.firstRun` (default) for the ordinary flows, unchanged from
    ///     before; `.permissionLost` for the automatic reopen, which also shows
    ///     the "turned off" banner. Ignored when re-fronting an already-open
    ///     window (see above).
    ///   - model: pass the SAME model the triggering audit already refreshed
    ///     (so the rows reflect the just-observed unmet statuses instead of
    ///     resetting to blank); `nil` builds a fresh one, as every pre-existing
    ///     call site did. Either way the result is stashed in
    ///     `permissionAuditModel` so later automatic audits keep reusing it.
    ///     Ignored when re-fronting an already-open window.
    @MainActor
    private func presentSetup(reason: OnboardingReason = .firstRun, model providedModel: SetupModel? = nil) {
        // Re-entry guard (matches the three other call sites' `onboardingWindowController
        // == nil` pattern above). Both this branch and the memory-leak branch hit
        // this independently, which is how confident we are it's real: without the
        // guard, a second call while a first onboarding window is still open
        // (reachable via Settings ▸ General's "Open Setup…" — the setup
        // window floats above Settings but doesn't block it, floating being
        // z-order not modality, so Settings stays clickable) silently overwrites
        // `onboardingWindowController`. Releasing the old controller fires its
        // `windowWillClose` → `onFinished`, which nils the reference to the NEW
        // controller just stored, leaving it unretained so it deallocates and
        // vanishes — and orphaning the first window's two live 1.5 s polling
        // Timers (`OnboardingViewController`), never stopped. Observed live as
        // "the setup window just closes while I'm still granting permissions."
        // Re-front the existing window instead, so a repeat click visibly does
        // something rather than silently no-op'ing.
        if let existing = onboardingWindowController {
            existing.present()
            return
        }

        // Generation stamp: `onFinished` below only clears
        // `onboardingWindowController` when the closing controller is still the
        // CURRENT one, so a late teardown can never clobber a newer window even
        // if a future caller reintroduces re-entrancy past the guard above.
        onboardingPresentationGeneration += 1
        let presentationGeneration = onboardingPresentationGeneration

        // A speaker on screen has already answered the Local Network question.
        // That permission has no silent read — browsing IS the request — so a
        // fresh model would otherwise open at `.unknown` and offer to ask for
        // access this app is visibly already using, which is exactly what it
        // did when the persisted proof had not been written yet (live report,
        // 2026-08-29: "I had to click on the local network one"). Anything
        // found over Bonjour is that proof, gathered by the app's ordinary
        // discovery rather than by a check of its own. First run legitimately
        // has no speakers yet, so it still asks properly.
        if devicesByID.values.contains(where: { $0.kind.isDiscoveredOverLocalNetwork }) {
            settings.localNetworkWasGranted = true
        }

        let model = providedModel ?? makeSetupModel()
        permissionAuditModel = model
        let controller = OnboardingWindowController(model: model, reason: reason) { [weak self] in
            guard let self else { return }
            // Belt-and-suspenders identity check (see
            // `onboardingPresentationGeneration`'s doc comment): only clear the
            // stored reference if THIS finish still belongs to the current
            // controller, so a stale finish can never wipe a newer one.
            if self.onboardingPresentationGeneration == presentationGeneration {
                self.onboardingWindowController = nil
            }
            self.startBackendIfNeeded()
            // Re-apply persisted per-app routes now that Setup has closed. Kept
            // for the case a route was ADDED/CHANGED while Setup was open — but
            // this is NOT what restarts a route that was REFUSED before the grant
            // (the cold-prompt guard in the capture coordinators — see
            // `SystemAudioCaptureTCC`): `updateAppRoutes` starts only the
            // route-table DIFF, so re-pushing the SAME unchanged table yields an
            // EMPTY start set and starts nothing. NOTHING revives a refused route
            // mid-session any more — that auto-resume machinery was deleted
            // (2026-07-25, see `AudioutCore/AGENTS.md`); relaunching after the
            // grant is the supported recovery, and launch clears `.device` routes
            // anyway. Still a no-op push when nothing is routed, and still safe if they
            // finished WITHOUT granting: the guard simply refuses again, never
            // prompting.
            self.pushAppRoutesToBackend()
            if case .permissionLost = reason {
                self.permissionAuditCooldownUntil = Date().addingTimeInterval(self.permissionAuditCooldown)
            }
            // First-run Done (or the ✕/lost-permission reopen) currently left
            // the user with NO window at all — the whole point of finishing
            // setup is to start using the app, so open the surface the moment
            // onboarding dismisses rather than making them go find the
            // menu-bar icon themselves. A licence gate owed at launch waited
            // for Setup and opens over that surface now, unless a key or a
            // trial arrived meanwhile (a phone purchase during Setup).
            if self.licenseGateAwaitsSetup {
                self.licenseGateAwaitsSetup = false
                if LicenseGate.shouldPresent(settings: self.settings) {
                    self.presentLicenseGate()
                    return
                }
            }
            self.showSurface(.mixer)
        }
        // The iPhone card comes after the Local Network step, so the server
        // may start there even while Setup holds the backend back.
        controller.onRemoteInviteShown = { [weak self] in
            self?.companionCoordinator.updateServerState()
        }
        onboardingWindowController = controller
        controller.present()
    }

    // MARK: Menu-bar secondary menu + app main menu (Quit / Settings discoverability)

    /// The menu shown on a right/control-click of the status item — the
    /// discoverable path to Settings, Scenes, Speakers and Quit for a Dock-less app whose
    /// only other quit affordance is the small power glyph in the surface header.
    @MainActor
    private func makeStatusMenu() -> NSMenu {
        let menu = NSMenu()
        // No ellipsis (HIG): these switch tabs on the surface, they don't open a
        // window — the app menu's own "Settings…" below keeps its ellipsis,
        // that one IS the macOS menu-bar convention (⌘,), unrelated to this rule.
        let settings = menu.addItem(withTitle: "Settings", action: #selector(menuOpenSettings), keyEquivalent: ",")
        settings.target = self
        let groups = menu.addItem(withTitle: "Scenes", action: #selector(menuOpenGroups), keyEquivalent: "")
        groups.target = self
        // No key equivalent: the surface's ⌘3 is the Speakers shortcut.
        let speakers = menu.addItem(withTitle: "Speakers", action: #selector(menuOpenSpeakers), keyEquivalent: "")
        speakers.target = self
        menu.addItem(.separator())
        // About carries NO ellipsis — it opens the About window and asks the
        // user nothing, which is the whole rule. "Check for Updates…" does
        // take one (it starts a process that may then ask), and it appears at
        // all only in a build that HAS an updater, so nothing here ever offers
        // an update path that cannot work.
        let about = menu.addItem(withTitle: "About Audiout", action: #selector(menuOpenAbout), keyEquivalent: "")
        about.target = self
        if updaterController != nil {
            let updates = menu.addItem(
                withTitle: "Check for Updates…", action: #selector(menuCheckForUpdates), keyEquivalent: "")
            updates.target = self
        }
        menu.addItem(.separator())
        let quit = menu.addItem(withTitle: "Quit Audiout", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        return menu
    }

    /// The application main menu: Audiout (About, Settings, Hide, Quit), File,
    /// Edit and Window, shown at the top of the screen while the app is active.
    ///
    /// Also installs a File menu with a single Close item (⌘W): AppKit only
    /// synthesizes ⌘W automatically for a `.closable` window when a main menu
    /// with a File ▸ Close item exists at all — with no main menu (the prior
    /// state) or a main menu missing this item, ⌘W does nothing. `target: nil`
    /// sends `performClose:` down the responder chain, so it reaches whichever
    /// window is key (the surface, Setup, or About) rather than being
    /// hardwired to one.
    ///
    /// The Edit menu is there for the same reason: every text field's field
    /// editor already implements Cut/Copy/Paste/Undo, but their key
    /// equivalents only fire when a main-menu Edit menu carries them, so
    /// without this ⌘C/⌘V/⌘X/⌘A/⌘Z are dead in every field in the app.
    @MainActor
    private func installMainMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Audiout", action: #selector(menuOpenAbout), keyEquivalent: "").target = self
        appMenu.addItem(.separator())
        let settings = appMenu.addItem(withTitle: "Settings…", action: #selector(menuOpenSettings), keyEquivalent: ",")
        settings.target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Audiout", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h").target = NSApp
        appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
            .keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        let quit = appMenu.addItem(withTitle: "Quit Audiout", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        appItem.submenu = appMenu

        let fileItem = NSMenuItem()
        mainMenu.addItem(fileItem)
        let fileMenu = NSMenu(title: "File")
        let close = fileMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        close.target = nil
        fileItem.submenu = fileMenu

        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        // `target: nil` throughout, so each verb travels the responder chain to
        // whichever field editor is currently first responder.
        for (title, action, key) in [
            ("Undo", Selector(("undo:")), "z"),
            ("Redo", Selector(("redo:")), "Z"),
        ] as [(String, Selector, String)] {
            editMenu.addItem(withTitle: title, action: action, keyEquivalent: key).target = nil
        }
        editMenu.addItem(.separator())
        for (title, action, key) in [
            ("Cut", #selector(NSText.cut(_:)), "x"),
            ("Copy", #selector(NSText.copy(_:)), "c"),
            ("Paste", #selector(NSText.paste(_:)), "v"),
            ("Delete", #selector(NSText.delete(_:)), ""),
            ("Select All", #selector(NSText.selectAll(_:)), "a"),
        ] as [(String, Selector, String)] {
            editMenu.addItem(withTitle: title, action: action, keyEquivalent: key).target = nil
        }
        editItem.submenu = editMenu

        let windowItem = NSMenuItem()
        mainMenu.addItem(windowItem)
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m").target = nil
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "").target = nil
        windowItem.submenu = windowMenu
        // AppKit appends the open windows to this menu itself.
        NSApp.windowsMenu = windowMenu

        NSApp.mainMenu = mainMenu
    }

    @MainActor @objc private func menuOpenSettings() { showSurface(.settings) }
    @MainActor @objc private func menuOpenGroups() { showSurface(.groups) }
    @MainActor @objc private func menuOpenSpeakers() { showSurface(.speakers) }
    @MainActor @objc private func menuOpenAbout() { aboutWindowController.show() }
    @MainActor @objc private func menuCheckForUpdates() { updaterController?.checkForUpdates(nil) }

    /// Bring the surface up on `screen` — the one destination every "open X"
    /// affordance now shares (right-click menu, ⌘,, the header tabs' pre-claim
    /// fallbacks, and the post-Setup landing).
    ///
    /// `selecting` deep-links INTO the Scenes or Speakers screen (the popover's
    /// "Equalizer…" opens Speakers on a speaker's page), applied after the
    /// screen is up so the pane it names is built and mounted. A device the
    /// `MixerWindowController` has not seen yet pends there rather than being
    /// dropped.
    @MainActor
    private func showSurface(_ screen: SurfaceScreen, selecting: SidebarSelection? = nil,
                             anchorRect: NSRect? = nil, pointsAtAnchor: Bool = true) {
        refreshSpeakerBluetoothAccess()
        surface.select(screen)
        surface.show(anchorRect: anchorRect ?? statusAnchorRect(), pointsAtAnchor: pointsAtAnchor)
        if let selecting { mixerWindowController?.select(selecting) }
    }

    /// The Scenes sidebar beside the scene page or empty page.
    @MainActor
    private func groupsScreenContent() -> NSViewController {
        builtMixerWindowController().scenesContentController
    }

    /// The Speakers screen's content: `MixerWindowController`'s split view
    /// (speaker sidebar beside the speaker pages).
    @MainActor
    private func speakersScreenContent() -> NSViewController {
        builtMixerWindowController().speakersContentController
    }

    /// The one controller behind both the Scenes and Speakers screens. It
    /// owns the sidebar/editor plumbing and nothing else. Built on the first
    /// visit to either tab and reused; seeded with the current device snapshot
    /// so it is correct the instant it appears.
    @MainActor
    private func builtMixerWindowController() -> MixerWindowController {
        if let mixerWindowController { return mixerWindowController }
        let controller = MixerWindowController(
            groupController: groupController,
            deviceIconController: deviceIconController,
            appRouting: appRouting,
            // The SAME instance the backend decides with (BT-HW-VOL): the
            // toggle's write is the backend's re-decide trigger.
            btHardwareVolumeStore: (backend as? NativeBackend)?.btHardwareVolumeStore,
            settings: settings, speakerLibrary: speakerLibrary)
        mixerWindowController = controller
        // A scene created from the Speakers sidebar opens in the Scenes tab.
        controller.onRequestScenesTab = { [weak self] in self?.surface.select(.groups) }
        controller.speakersPage.onBluetoothAccess = { [weak self] in
            self?.requestSpeakerBluetoothAccess()
        }
        controller.speakersPage.onPairBluetooth = Self.openBluetoothPairing
        controller.speakersPage.onLocalNetworkAccess = {
            if NSWorkspace.shared.open(SystemSettingsPane.localNetwork.url) {
                Analytics.capture("speaker:privacy_settings_opened", ["access": "local_network"])
            }
        }
        controller.speakerSearch = speakerSearch
        // A speaker the Mac can't find has no backend entry to ask, so its
        // saved tone is read from the same store the backend writes.
        controller.storedDeviceEQ = { id in (try? DeviceEQStore().load())?.devices[id] }
        updateSpeakerLibrary()
        refreshSpeakerBluetoothAccess()
        // The two Equalizer seams. This screen owns no backend (its own
        // AGENTS.md); the tone it reports is applied here, at the one place
        // that holds one. A live scrub applies without persisting; the
        // gesture that ends it does both — the backends make that split.
        controller.onSetDeviceEQ = { [weak self] eq, deviceID, committed in
            self?.backend.setEQ(eq, for: deviceID, commit: committed)
            // A committed write moves the Mixer row's Equalizer mark; a live
            // scrub does not, because nothing was saved yet.
            if committed {
                self?.devicesByID[deviceID]?.eq = eq
                self?.repaintFromCurrentState()
            }
        }
        controller.onSetMainOutEQ = { [weak self] eq, committed in
            self?.backend.setMainOutEQ(eq, commit: committed)
        }
        controller.onForgetAirPlayPassword = { [weak self] deviceID in
            self?.backend.forgetAirPlayPassword(for: deviceID)
            self?.devicesByID[deviceID]?.hasStoredPassword = false
            self?.repaintFromCurrentState()
        }
        controller.mainOutEQProvider = { [weak self] in self?.backend.mainOutEQ ?? .flat }
        controller.update(devices: Array(devicesByID.values))
        return controller
    }

    /// The one "Pair Bluetooth speaker…" action, shared by the Mixer's footer
    /// and the Speakers page: opens the macOS Bluetooth pane.
    private static let openBluetoothPairing: () -> Void = {
        Analytics.capture("mixer:bt_pairing_settings_opened")
        NSWorkspace.shared.open(SystemSettingsPane.bluetooth.url)
    }

    /// Fetches `app-config.json`, then re-applies the licence state. When the
    /// new file shows or hides the iPhone app, the Settings screen is rebuilt
    /// on its next open; every other surface asks at the moment it is built.
    /// `completion` runs on main after that, whatever the fetch did.
    @MainActor
    private func refreshRemoteConfig(minimumInterval: TimeInterval = 0,
                                     completion: (@MainActor () -> Void)? = nil) {
        let wasVisible = AppSettings.remoteAppIsVisible(settings: settings)
        RemoteAppConfigFetcher(settings: settings).refresh(minimumInterval: minimumInterval) { [weak self] in
            guard let self else { return }
            self.applyLicenseState()
            if AppSettings.remoteAppIsVisible(settings: self.settings) != wasVisible {
                self.surface?.invalidateSettingsScreen()
            }
            completion?()
        }
    }

    /// The Settings screen's content, built on the first visit: a Groups-style
    /// sidebar of sections and one pane.
    @MainActor
    private func makeSettingsRoot() -> SettingsRootViewController {
        let general = GeneralSettingsViewController(loginItem: SMAppServiceLoginItem(),
                                                    settings: settings,
                                                    saveDiagnostics: { [weak self] in self?.saveDiagnostics() })
        // "Run setup again…" (General pane) re-opens the first-run priming
        // window; the backend is already running, so its onFinished is a
        // guarded no-op.
        general.onRunSetupAgain = { [weak self] in self?.presentSetup() }
        // Dev builds only. The verdict was just cleared, so the first apply
        // drops the speaker limit, the Mixer note and the phones' token at
        // once; the validator's answer from the newly chosen server restores
        // whatever it says (`.noKey`/`.noServer` make no request).
        general.onLicenseServerChanged = { [weak self, settings] in
            self?.applyLicenseState()
            LicenseValidator(settings: settings).validate { [weak self] _ in
                self?.applyLicenseState()
            }
            LicenseCheckIn(settings: settings).checkInIfNeeded()
        }
        // Left nil in a build with no updater, which hides the button.
        if let updaterController {
            general.onCheckForUpdates = { updaterController.checkForUpdates(nil) }
        }

        let remote = RemoteSettingsViewController(settings: settings,
                                                  approvals: companionCoordinator.approvals)
        // Companion (T7): the "Allow control from iPhone" switch has already
        // persisted the setting; this starts/stops the server to match.
        remote.onAllowRemoteControlChanged = { [weak self] in
            self?.companionCoordinator.updateServerState()
        }

        let license = LicenseSettingsViewController(settings: settings)
        // The way back in for `audiout://register`.
        licenseSettingsController = license
        // A committed key changes both the note and the update feed's header.
        license.onLicenseChanged = { [weak self, settings] in
            // Settings is the one screen the gate leaves uncovered. A key
            // registered there lifts the gate once the server has accepted it
            // (the sheet stores the key and fires this before the verdict, so
            // a stored key alone is not enough), and not while the gate is
            // checking a key of its own. The gate's pass re-applies state and
            // checks in.
            if let gate = self?.licenseGateController, !gate.isChecking,
               settings.licenseStatus == .active {
                gate.passWithStoredKey()
                return
            }
            self?.applyLicenseState()
            // A key entered mid-session registers the device now rather than at
            // the next launch. This closure fires a few times around one
            // registration, so the POST may repeat — harmless: it is
            // fire-and-forget, /v1/checkin always 204s, and the device-spread
            // metric counts distinct install ids.
            LicenseCheckIn(settings: settings).checkInIfNeeded()
        }

        let appearance = AppearanceSettingsViewController(settings: settings)
        appearance.onThemeChanged = { [weak self] theme in self?.applyAppearance(theme) }
        // Accent dial (W1, spec §1.3): the pane has already persisted and
        // remapped `Tokens.accentStyle`; this nudge repaints whatever is on
        // screen so `draw(_:)`-based instruments re-resolve now. Layer-color
        // instruments re-read the tokens on their next state update/rebuild
        // (the Mixer rebuilds on every open).
        appearance.onAccentChanged = { [weak self] _ in self?.repaintOpenWindowsForAccentChange() }

        let audio = AudioSettingsViewController(excluded: excludedApps,
                                                settings: settings,
                                                latency: makeLatencySettingModel(),
                                                wakeRestore: makeWakeRestoreSettingModel())
        audio.onChange = { [weak self] in self?.handleExcludedAppsChanged() }
        // Companion (T7): a connect-volume/buffer commit changes the settings
        // slice of the snapshot, so re-broadcast it.
        audio.onSettingChanged = { [weak self] in self?.companionCoordinator.scheduleBroadcast() }

        var sections: [SettingsRootViewController.Section] = [
            .init(title: "General", symbolName: "gearshape", viewController: general),
        ]
        // While the iPhone app is hidden there is no Audiout Remote section at
        // all; `refreshRemoteConfig` rebuilds this screen when that changes.
        if remote.isVisible {
            sections.append(.init(title: "Audiout Remote", symbolName: "iphone", viewController: remote))
        }
        sections += [
            .init(title: "Appearance", symbolName: "paintpalette", viewController: appearance),
            .init(title: "Audio", symbolName: "speaker.wave.2", viewController: audio),
        ]
        // A build with no license server has nothing to verify and nothing to sell.
        if license.isAvailable {
            // Spelled "Licence" on screen; analytics keeps the pane's old value.
            sections.append(.init(title: "Licence", symbolName: "key", viewController: license,
                                  analyticsName: "License"))
        }
        let root = SettingsRootViewController(sections: sections)
        settingsRootController = root
        return root
    }

    /// The menu-bar item's frame in screen coordinates, for anchoring the
    /// surface just beneath it. `nil` (item not yet in the bar) → it centers.
    @MainActor
    private func statusAnchorRect() -> NSRect? {
        guard let button = statusItemController.button, let win = button.window else { return nil }
        return win.convertToScreen(button.convert(button.bounds, to: nil))
    }

    /// The menu-bar item's frame once macOS has placed it in a menu bar.
    /// Right after launch the item's window exists but sits at the screen's
    /// bottom-left corner. A place at or above a screen's top edge counts,
    /// so an auto-hidden menu bar still does.
    @MainActor
    private func placedStatusAnchorRect() -> NSRect? {
        guard let rect = statusAnchorRect() else { return nil }
        let placed = NSScreen.screens.contains {
            rect.midX >= $0.frame.minX && rect.midX <= $0.frame.maxX && rect.maxY >= $0.frame.maxY - 2
        }
        return placed ? rect : nil
    }

    /// Runs `body` with the menu-bar item's frame once macOS has placed it
    /// (at once if it already has), so a surface opened during launch lands
    /// under the icon rather than at the screen's corner. After a second it
    /// gives up and passes a point at the main screen's top-right with
    /// `placed` false, so no arrow points at it: an icon hidden by a full
    /// menu bar, the notch or a menu bar manager never gets a place.
    @MainActor
    private func whenStatusItemPlaced(_ body: @escaping @MainActor (NSRect, Bool) -> Void) {
        if let rect = placedStatusAnchorRect() {
            body(rect, true)
            return
        }
        pendingStatusItemPlacement = body
        statusItemMoveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: statusItemController.button?.window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let rect = self.placedStatusAnchorRect() else { return }
                self.finishStatusItemPlacement(rect, placed: true)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let rect = self.placedStatusAnchorRect() {
                    self.finishStatusItemPlacement(rect, placed: true)
                } else {
                    self.finishStatusItemPlacement(Self.topRightAnchor(), placed: false)
                }
            }
        }
    }

    @MainActor
    private func finishStatusItemPlacement(_ rect: NSRect, placed: Bool) {
        guard let body = pendingStatusItemPlacement else { return }
        pendingStatusItemPlacement = nil
        if let observer = statusItemMoveObserver {
            NotificationCenter.default.removeObserver(observer)
            statusItemMoveObserver = nil
        }
        log(placed ? "surface anchored under the menu bar icon at \(rect)"
                   : "menu bar icon has no place after 1 s (it reads \(statusAnchorRect().map { "\($0)" } ?? "no window")) — surface anchored top-right")
        body(rect, placed)
    }

    /// A one-point stand-in for the icon at the main screen's top-right, just
    /// under the menu bar, for `whenStatusItemPlaced`'s fallback.
    @MainActor
    private static func topRightAnchor() -> NSRect {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return .zero }
        let vf = screen.visibleFrame
        return NSRect(x: vf.maxX - 1, y: vf.maxY, width: 1, height: screen.frame.maxY - vf.maxY)
    }

    /// The Advanced › Audio buffer model (PLAN-LATENCY-SETTING.md), or nil when
    /// the resolved backend can't honor the control (the section then never
    /// renders). The apply closure persists FIRST, then reconnects — a partial
    /// reconnect failure must not lose the chosen setting for the next launch.
    @MainActor
    private func makeLatencySettingModel() -> LatencySettingModel? {
        guard let configurable = backend as? LatencyConfigurable else { return nil }
        return LatencySettingModel(
            optionsMs: AppSettings.startBufferOptionsMs,
            initialMs: configurable.startBufferMs,
            envOverrideMs: nativeStartBufferEnvOverrideMs(),
            isStreaming: { [weak self] in
                self?.devicesByID.values.contains { $0.isSelected } ?? false
            },
            apply: { [weak self] ms in
                self?.settings.startBufferMs = ms
                return await configurable.applyStartBuffer(ms: ms)
            }
        )
    }

    /// The Settings › Audio wake-restore model (B6b). Reads the persisted minutes
    /// and, on change, persists + re-pushes to the backend. Built unconditionally —
    /// the setting is a universal preference; on backends without a capture gate the
    /// pushed delay is simply a no-op.
    @MainActor
    private func makeWakeRestoreSettingModel() -> WakeAudioRestoreModel {
        WakeAudioRestoreModel(
            minuteOptions: AppSettings.wakeRestoreMinuteOptions,
            initialMinutes: settings.wakeRestoreMinutes,
            apply: { [weak self] minutes in
                self?.settings.wakeRestoreMinutes = minutes
                self?.pushWakeRestoreSetting()
            })
    }

    /// Push the persisted wake-restore fallback into the backend (B6b). `0` minutes
    /// ("Never") maps to `nil` (watchdog disabled); otherwise minutes → seconds.
    @MainActor
    private func pushWakeRestoreSetting() {
        let minutes = settings.wakeRestoreMinutes
        backend.setWakeAudioRestoreDelay(minutes <= 0 ? nil : TimeInterval(minutes * 60))
    }

    /// The excluded-apps list changed (Settings › Audio). Enforce the "excluded ⇒
    /// un-routable" precedence — prune any per-app route for a now-excluded app —
    /// then repaint the popover so its Applications card reflects the change.
    @MainActor
    private func handleExcludedAppsChanged() {
        pruneRoutesForExcludedApps()
        // The excluded SET feeds the backend's whole-system tap exclusion (T4/T7),
        // so re-push even when no route was pruned: excluding an app that has no
        // route still changes what the tap must exclude.
        pushAppRoutesToBackend()
        popoverController.update(devices: Array(devicesByID.values))
    }

    /// Whether any app is currently routed to a saved GROUP — the only routes
    /// whose resolution depends on the fleet snapshot this class holds.
    @MainActor
    private var hasGroupRoute: Bool {
        appRouting.appRoutes.contains {
            if case .group = $0.destination { return true }
            return false
        }
    }

    /// Push the current app-routing table + excluded set + the saved groups'
    /// resolved memberships into the backend's per-app
    /// capture path (T7). No-ops on backends without per-app routing
    /// (`MockBackend` doesn't conform to `AppRouteConfiguring`).
    /// Called from `onRoutesDidChange`, the excluded-apps handler, a group edit,
    /// a device arriving or leaving while an app is group-routed, and once at
    /// launch. Never invoked from inside a backend lock/queue (T6's deadlock
    /// warning) — every caller is a plain MainActor path.
    @MainActor
    private func pushAppRoutesToBackend() {
        (backend as? AppRouteConfiguring)?.updateAppRoutes(
            appRouting.appRoutes,
            excludedBundleIDs: excludedApps.excludedBundleIDs,
            groupTargets: AppRoutingController.resolveGroupTargets(
                groupController.groups, devices: Array(devicesByID.values)))
    }

    /// Remove any per-app route whose app is currently excluded (an excluded app
    /// always plays locally, so a redirect for it is contradictory). No-op when
    /// nothing is excluded / routed.
    @MainActor
    private func pruneRoutesForExcludedApps() {
        for bundleID in excludedApps.excludedBundleIDs {
            appRouting.removeRoute(bundleID: bundleID)
        }
    }

    /// Accent-dial change nudge (W1, spec §1.3): mark every open window's view
    /// tree display-dirty so `draw(_:)`-based instruments (bus, icon wells,
    /// tiles) re-resolve the freshly remapped gold/ember/glow tokens on the
    /// next display pass. Deliberately NOT a rebuild: layer-color instruments
    /// pick the remap up on their own next state update, and the popover
    /// rebuilds on every open anyway.
    @MainActor
    private func repaintOpenWindowsForAccentChange() {
        func markDirty(_ view: NSView) {
            view.needsDisplay = true
            for subview in view.subviews { markDirty(subview) }
        }
        for window in NSApp.windows {
            if let contentView = window.contentView { markDirty(contentView) }
        }
    }

    /// Apply the appearance override app-wide (Settings › Appearance). `.system`
    /// clears the override so the app follows the system again (SPEC §9 — the
    /// historical default). The adaptive UI reads `effectiveAppearance`, which
    /// reflects this immediately.
    @MainActor
    private func applyAppearance(_ theme: AppearanceTheme) {
        switch theme {
        case .system: NSApp.appearance = nil
        case .light:  NSApp.appearance = NSAppearance(named: .aqua)
        case .dark:   NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }

    /// Push the stored licence state at the things that read it: the
    /// one-speaker limit on `GroupController`, the Mixer's standing note that
    /// explains it, and the update feed's authorization header (the server
    /// serves the appcast and the download only to a key). Called at launch,
    /// on every validator answer, on a popover open while limited, and whenever
    /// the Licence pane commits a key. Its writes are plain assignments of
    /// computed values. Beyond them it has side effects: once phones can be
    /// connected it pushes a new proof to them (only a token not pushed
    /// before) and hands the companion coordinator the snapshot's licence
    /// state, which schedules a broadcast; it re-arms `trialEndTimer` at a
    /// running trial's end; and it has `LicenseProofRefresher` re-time its
    /// timer when the stored proof changed.
    ///
    /// A build with no licence server is the free build: no limit and no note,
    /// no matter what is stored. `groupController` and `popoverController` are
    /// still nil at the launch call; the controller takes the limit when it is
    /// built, and the validator's answer always lands after the popover exists,
    /// so the note is never missed.
    private func applyLicenseState() {
        let key = settings.licenseKey ?? ""
        let status = settings.licenseStatus
        let limited = LicenseGate.limitsToOneSpeaker(settings: settings)
        groupController?.limitsToOneSpeaker = limited
        popoverController?.setUnregisteredNote(
            .resolve(settings: settings, licenseGateShown: licenseGateController != nil))
        updaterController?.updater.httpHeaders = key.isEmpty ? nil : ["Authorization": "Bearer \(key)"]

        // A licence that lands while phones are connected: push the token
        // their welcome would have carried, once per distinct token. The first
        // pass runs from `installUpdatesAndLicence()` before `groupController`
        // exists, and building the lazy coordinator then traps on its
        // force-unwrap — a launch crash on any Mac holding a stored token
        // (2026-09-26). No phone is connected that early, so there is nobody
        // to push to; the passes after wiring cover every later licence change.
        // The snapshot's licence state is re-read here too, so a refund
        // reaches connected phones. Read once: it touches the keychain.
        let macLicense = CompanionSnapshotBuilder.macLicense(settings: settings)
        if groupController != nil {
            if let token = settings.companionToken {
                companionCoordinator.pushCompanionToken(token)
            }
            companionCoordinator.licenseStateDidChange(macLicense)
        }
        armTrialEndTimer(at: CompanionSnapshotBuilder.macLicenseRecomputeAt(macLicense))

        // A new proof can last a different time (a staging proof lasts
        // minutes), so the refresher re-times its check.
        licenseProofRefresher?.licenseDidChange()

        // License identity for analytics (PRODUCT.md Data Collection stream 1,
        // owner-approved): the installID stays the identity even when the
        // license is removed — only the super properties change. Never
        // `reset()`, and never touch `settings.licenseKey` here.
        if analyticsAvailable {
            if status == .active {
                PostHogSDK.shared.identify(settings.installID)
                PostHogSDK.shared.register(["license_status": "active"])
                if let maxMajor = settings.licenseMaxMajor {
                    PostHogSDK.shared.register(["license_max_major": String(maxMajor)])
                } else {
                    PostHogSDK.shared.unregister("license_max_major")
                }
            } else {
                PostHogSDK.shared.register(["license_status": status?.rawValue ?? "none"])
                PostHogSDK.shared.unregister("license_max_major")
            }
            // The licence answer is what moves consent: a paid key landing on an
            // install that has never been asked turns collection off here, and a
            // trial keeps its default-on across every answer. Safe to call every
            // time — `setConsent` ignores an unchanged value.
            Analytics.setConsent(settings.telemetryEnabled)
        }
        trialSurveyFetcher.refresh(analyticsAvailable: analyticsAvailable)
        remoteSurveyFetcher.refresh(analyticsAvailable: analyticsAvailable)
    }

    /// A trial running out by the clock changes nothing stored, so a one-shot
    /// timer at its end re-asks the server, as a limited install's Mixer open
    /// does, and applies the answer: a trial converted on the website arrives
    /// as paid before phones are told anything, and the one-speaker limit,
    /// the Mixer note and the phones move together. With no answer,
    /// `applyLicenseState()` still runs and the local clock decides.
    private func armTrialEndTimer(at end: Date?) {
        trialEndTimer?.invalidate()
        trialEndTimer = nil
        guard !HeadlessRuntime.isActive, let end else { return }
        let timer = Timer(fire: end, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                LicenseValidator(settings: self.settings).validate { [weak self] _ in
                    self?.applyLicenseState()
                    self?.groupController?.licenseAnswered()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        trialEndTimer = timer
    }

    /// The one-time ask a trial user gets right after their paid key is
    /// accepted: collection was on by default through the trial, and a paid
    /// install only keeps it with an explicit yes.
    ///
    /// Spent at presentation, not at answer, so a dismissed alert is never
    /// raised twice.
    @MainActor
    private func presentConversionConsentAskIfDue() {
        guard !HeadlessRuntime.isActive,
              LicenseGate.owesConversionConsentAsk(settings: settings)
        else { return }
        settings.telemetryConversionAskShown = true

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        // Same words as the Setup window's usage-counts card, which is the same
        // ask a direct buyer sees.
        alert.messageText = "Share anonymous usage counts"
        alert.informativeText = "Audiout counts which features get used. "
            + "No audio, speaker names or your licence key are ever part of it."
        alert.addButton(withTitle: "Share Usage Counts")
        alert.addButton(withTitle: "No Thanks")
        let granted = alert.runModal() == .alertFirstButtonReturn

        settings.telemetryAsked = true
        settings.telemetryOptIn = granted
        Analytics.setConsent(granted)
        if granted { Analytics.capture("license:conversion_consent_opted_in") }
    }

    /// Quitting with the thank-you card up counts as seen, the same as hiding
    /// the popover with it up.
    func applicationWillTerminate(_ notification: Notification) {
        popoverController?.retireThankYouCardOnHide()
    }

    /// Gives graceful AirPlay teardown a bounded window before the process exits
    /// (C1). A plain `applicationWillTerminate` fires `backend.stop()` and then the
    /// process dies immediately — `stop()`'s engine teardown is deliberately
    /// fire-and-forget (see its doc comment), so process exit routinely outran the
    /// RTSP/RTP goodbye, leaving receivers with stale sessions that make the next
    /// reconnect flaky. `.terminateLater` holds the process open just long enough to
    /// await `stopAndWait(timeout:)` (bounded at 2s so a wedged engine can never hang
    /// the quit), then replies to let AppKit finish terminating.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateLater }
        isTerminating = true
        if analyticsAvailable { PostHogSDK.shared.flush() }

        eventTask?.cancel()
        eventTask = nil
        // A selection made in the last moment before quitting is still sitting
        // on the coalescing writer's queue. Draining it is one small JSON write
        // at most, so it costs nothing measurable and the setting survives.
        groupController.flushPendingRoutingSave()
        // Companion (T7): stop the server alongside the backend so connected
        // phones see a clean close instead of a dead socket. `stop()` is a
        // cheap synchronous cancel (see its doc comment) — safe inline here.
        companionCoordinator.shutDown()
        backend.stop()
        // Hand the user's Touch Bar back BEFORE anything that can block. While we
        // own the volume the Mac is in "App Controls only" mode, so a quit that
        // skipped this leaves no Control Strip and no app to draw controls — the
        // Touch Bar goes blank but for the emoji key, with nothing on screen
        // explaining it and no way for the user to know which setting to undo
        // (hit live 2026-08-08). Restoring at the next launch is not enough: the
        // next launch may never come precisely because the app looks broken.
        releaseTouchBar()
        log("Audiout terminating")

        // Only show the indicator if the wait is actually slow (~300ms) — an instant
        // quit must never flash UI.
        let indicatorDelay = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self, self.isTerminating else { return }
            self.quittingIndicator = QuittingIndicatorPanel.showCentered()
        }

        Task { @MainActor [weak self] in
            await self?.backend.stopAndWait(timeout: .seconds(2))
            indicatorDelay.cancel()
            self?.quittingIndicator?.close()
            self?.quittingIndicator = nil
            NSApp.reply(toApplicationShouldTerminate: true)
        }

        return .terminateLater
    }

    // MARK: Companion server (iPhone remote — PLAN-COMPANION-APP T7)

    /// What the alignment wizard's iPhone panel says, per
    /// `shape-mac-invites.md` §2.2. The phone's name is the approval's own —
    /// the only phone identity this Mac ever shows — and the coordinator gives
    /// it only when there is exactly one phone connected and exactly one on
    /// file, so the Mac never guesses which one is in the room.
    @MainActor
    private func remoteInviteState() -> BTAlignmentWizardView.RemoteInviteState {
        // While the iPhone app is hidden the panel goes; a Mac that merely
        // refuses phones keeps it and says how to allow them.
        guard AppSettings.remoteAppIsVisible(settings: settings) else { return .unavailable }
        guard AppSettings.resolvedAllowRemoteControl(settings: settings) else { return .allowOff }
        guard companionCoordinator.clientCount > 0 else { return .notConnected }
        return .connected(phoneName: companionCoordinator.invitePhoneName)
    }

    /// Mirrors `CompanionCommandDispatcher`'s private `bundleIDAllowed`
    /// (CompanionCommandDispatcher.swift:96-97) — ASCII letters/digits plus
    /// `.`/`-` (Apple's documented bundle-ID alphabet) and `_` (nonconforming
    /// but seen in real apps). Copied only because that property is private to
    /// that type; the two must stay identical.
    private static let bundleIDAllowed = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.-_")

    /// razor: ONE page (8 icons) per main-queue turn, recursing between pages.
    /// A cold cache live-fetches, draws and PNG-encodes each icon at roughly
    /// 5-15 ms, so answering 128 in a single turn would freeze the UI for
    /// seconds; a page bounds any hitch to ~120 ms, once. Every icon read is
    /// AppKit work and stays on main. Upgrade path if a cold first connect
    /// ever visibly hitches: move the fetch + encode to a serial background
    /// queue. Gated on `isTerminating` like every other deferred main-queue
    /// hop in this file. `completion` runs once the last page is handed to
    /// the server, and also when quitting cuts the pages short.
    @MainActor
    private func sendAppIconPage(_ pages: [[String]], index: Int, to clientID: UUID,
                                 completion: @escaping @MainActor () -> Void) {
        guard !isTerminating, index < pages.count else {
            completion()
            return
        }
        let payloads = pages[index].map {
            AppIconPayload(bundleID: $0, png: AppIconCache.pngData(forBundleID: $0))
        }
        companionCoordinator.server.sendAppIcons(payloads, page: index,
                                                 pageCount: pages.count, to: clientID)
        guard index + 1 < pages.count else {
            completion()
            return
        }
        DispatchQueue.main.async { [weak self] in
            self?.sendAppIconPage(pages, index: index + 1, to: clientID, completion: completion)
        }
    }
    // MARK: Backend event plumbing

    /// Drive the app's device model from the backend's event stream (the ONLY
    /// state channel — OutputBackend.swift). For T-U1 we fold events into
    /// `devicesByID`, refresh the menu bar icon through `updateStatusItem()`,
    /// and log to stderr. T-U2 will additionally rebuild the menu here.
    private func subscribeToBackendEvents() {
        let stream = backend.makeEventStream()
        eventTask = Task { [weak self] in
            for await event in stream {
                if Task.isCancelled { break }
                await MainActor.run { [weak self] in self?.apply(event) }
            }
        }
    }

    @MainActor
    private func apply(_ event: BackendEvent) {
        switch event {
        case .deviceAdded(let device), .deviceUpdated(let device):
            let isNew = devicesByID[device.id] == nil
            devicesByID[device.id] = device
            // Companion (FIX-B2 finding 7b): remember the name past a later
            // `deviceRemoved`, so a saved group can still label an offline
            // member in `GroupState.memberNames`.
            companionCoordinator.noteDeviceName(id: device.id, name: device.name)
            // A group route resolves against the fleet snapshot, so a member
            // that only just turned up has to be re-resolved for the app to
            // start playing on it. Reachability of an ALREADY-known member is
            // the backend's own business (it re-drives itself), hence new
            // arrivals only — and only while some app is group-routed.
            if isNew, hasGroupRoute { pushAppRoutesToBackend() }
            logEvent(event)
        case .deviceRemoved(let id):
            devicesByID.removeValue(forKey: id)
            if hasGroupRoute { pushAppRoutesToBackend() }
            logEvent(event)
        case .level(let id, let rms):
            // Meters are SKIPPED in Phase 1 (RESOLVED Q8) — ignore for now.
            // AIRPLAY_DEBUG_LEVELS=1: log capture RMS ~1/sec. The one observable
            // that splits "tap delivers audio" from "tap delivers TCC-denied
            // zeros" (a denied tap returns noErr + all-zero buffers — it cannot
            // self-report, so this is the only place the silence is visible).
            if debugLevels, Date().timeIntervalSince(lastLevelLog) >= 1 {
                lastLevelLog = Date()
                log("level: \(id) rms \(rms)")
            }
            popoverController.updateLevel(rms, for: id)
            // The Touch Bar play/pause glyph's fallback, used only while
            // macOS's own playing state is unavailable (see NowPlayingMonitor).
            if hasTouchBar { touchBarFullBar.noteAudioLevel(rms) }
            return
        case .appLevel(let bundleID, let rms):
            popoverController.updateAppLevel(rms, for: bundleID)
            return
        case .systemVolumeChanged(let volume):
            // The volume keys moved the system output, which IS Main Out's own value.
            // Nothing is redistributed: Main is a stored master gain, and every device
            // picks the change up because `Main × Group × Device` is formed at the
            // write boundary. So the keys drive whatever is actually playing without
            // any device's own level being touched.
            //
            // The system hardware is ALREADY at `volume` — this only brings Main into
            // agreement and re-pushes the dependent gains. It deliberately writes no
            // hardware, which is what keeps the keys from feeding back on themselves.
            //
            // This delegate is the whole reason the backend can stay below the routing
            // brain: `NativeBackend` owns the system-volume listener but must not know
            // `GroupController` exists, so it publishes the fact and this — already the
            // place backend events meet app-level controllers — does the wiring.
            groupController.applyExternalSystemVolume(volume)
            logEvent(event)
            // Falls through to the repaint below, to keep the master readout honest.
        case .routedApps(let deviceID, let appNames):
            // The live "which app streams here now" map (T6). T9: store it on the
            // popover so the device row's routing sublabel can prefer this
            // CONFIRMED signal over the intent-based one (see
            // `PopoverController.applyRoutedApps` / `DeviceRowView.apply`'s
            // `liveAppNames` doc). Falls through to the shared repaint below like
            // every other event — this call only updates state, it doesn't repaint
            // itself.
            popoverController.applyRoutedApps(deviceID: deviceID, appNames: appNames)
            // The menu-bar glyph's streaming decision reads this same live-route
            // signal (empty list = the live set for this device went back to empty).
            if appNames.isEmpty {
                routedAppNamesByDeviceID.removeValue(forKey: deviceID)
            } else {
                routedAppNamesByDeviceID[deviceID] = appNames
            }
            logEvent(event)
        case .routedAppRunning(let bundleID, let isRunning):
            // T4 (bug fix): a routed app quit or relaunched — update the popover's
            // offline indicator for its row. Falls through to the shared repaint
            // so the row paint reflects the new state on the next cycle.
            popoverController.applyRoutedAppRunning(bundleID: bundleID, isRunning: isRunning)
            logEvent(event)
        case .remoteTransport(let command):
            // A transport key pressed on the speaker itself. Drive the Mac's media
            // playback so the actual song responds. No device model to repaint — this
            // targets whatever app is playing — so handle it and return.
            mediaKeyController.handle(command)
            logEvent(event)
            return
        case .localFallbackActive(let active):
            // The generalized silence watchdog (R11) un-gated (or re-gated) whole-system
            // capture: nothing the user selected stayed connected, so the Mac fell back
            // to local playback (or a device reconnected and audio moved back). Show or
            // clear the popover banner; the selection intent is untouched, so no device
            // model changed — handle it and return.
            popoverController.setLocalFallbackActive(active)
            // Companion (T7): in the snapshot, and this case returns early
            // (no device model changed), so it schedules its own broadcast.
            companionCoordinator.noteLocalFallbackActive(active)
            companionCoordinator.scheduleBroadcast()
            logEvent(event)
            return
        case .systemDefaultIsAirPlayActive(let active):
            // W3-T3: the macOS system default output is (or stopped being)
            // AirPlay-class while we're actively streaming — double-path/echo
            // risk. Purely informational: show or clear the popover note; no
            // device model changed, no audio path is altered — handle it and
            // return.
            popoverController.setSystemAirPlayNoteActive(active)
            // Companion (FIX-B2 finding 7a): in the snapshot, and this case
            // returns early (no device model changed), so it caches + schedules
            // its own broadcast — same shape as `.localFallbackActive`.
            companionCoordinator.noteSystemDefaultIsAirPlayActive(active)
            companionCoordinator.scheduleBroadcast()
            logEvent(event)
            return
        case .streamHealth:
            // Signal-only (T8): a re-capture/rebind was detected on some device
            // and is in flight (`recovering == true`) or resolved
            // (`recovering == false`). No UI surfaces this yet — designing that
            // is an explicit follow-up. Log and return; no device model to repaint.
            logEvent(event)
            return
        case .takeoverStatus(let status):
            // T6: a progressive explanation of the T5+T4 handover, alongside the
            // connecting row it explains. Purely informational: show or clear the
            // popover's takeover strip; no device model changed, no audio path is
            // altered — handle it and return.
            popoverController.setTakeoverStatus(status)
            // Companion (T7): in the snapshot, and this case returns early
            // (no device model changed), so it schedules its own broadcast.
            companionCoordinator.noteTakeoverStatus(status)
            companionCoordinator.scheduleBroadcast()
            logEvent(event)
            return
        case .captureFailed(let message, _):
            // The whole-system tap died, so every selected speaker is silent
            // while its row still reads "Connected". Show or clear the popover's
            // note; no device model changed — handle it and return.
            popoverController.setCaptureFailureMessage(message)
            companionCoordinator.noteCaptureFailure(message)
            companionCoordinator.scheduleBroadcast()
            log("event: \(describe(event))")
            return
        case .routingBlockedNeedsDefault(let active):
            // Wave 3 T5: the app is actively routing but the Mac's default output
            // isn't our public aggregate, so audio is dead until the user switches
            // back. Show or clear the popover's routing-blocked warning; a whole-app
            // condition with no home on a `Device` — handle it and return.
            popoverController.setRoutingBlockedNeedsDefault(active)
            companionCoordinator.noteRoutingBlocked(active)
            companionCoordinator.scheduleBroadcast()
            logEvent(event)
            return
        case .systemVolumeOwnershipChanged(let weOwnIt):
            // The Mac's default output can no longer take a volume write (our
            // aggregate, or plain HDMI), so macOS's own key handling is dead and
            // the app has to catch the keys itself. Install or tear down the tap
            // and our Touch Bar to match; no device model changed — handle it
            // and return.
            volumeKeyInterceptor.setOwnsVolume(weOwnIt)
            volumeKeyInterceptor.setCurrentMainVolume(groupController.mainOutMasterVolume)
            if hasTouchBar { touchBarFullBar.setOwnsVolume(weOwnIt) }
            logEvent(event)
            return
        case .btFirstMixAlignmentPrompt(let deviceID):
            // W3: a never-aligned BT speaker just joined its first mix and is
            // playing as-is — offer alignment in a note under its row. No
            // device model changed here.
            popoverController.offerBTAlignment(deviceID: deviceID)
            logEvent(event)
            return
        }
        repaintFromCurrentState()
    }

    /// Push the current model out to every surface that shows it. The tail of
    /// `apply(_:)` for most events, and also what the volume-key interceptor calls
    /// after moving Main — that path never enters the event stream, so without
    /// this the readouts would sit stale until the next unrelated backend event.
    /// Gates the two repaints below on the state they actually draw — see
    /// ``StructuralStateGate`` for why they must not ride every announcement.
    private var structuralStateGate = StructuralStateGate()

    /// Repaint the surfaces that render membership — the popover's device rows
    /// and the Scenes and Speakers screens — for the changes that reach the model with no
    /// `BackendEvent` behind them, so nothing else would ever repaint them: a
    /// phone toggling a speaker while a GROUP carries Main Out (see
    /// `PopoverController.refreshDeviceMembership`), and phone-driven group
    /// create/rename/membership/delete, which the Scenes screen otherwise
    /// showed stale until the user navigated away and back.
    @MainActor
    private func repaintStructuralStateIfChanged() {
        guard structuralStateGate.shouldRepaint(selection: groupController.selectedDeviceIDs,
                                                groups: groupController.groups,
                                                target: groupController.mainOut) else { return }
        popoverController.refreshDeviceMembership()
        mixerWindowController?.update(devices: Array(devicesByID.values))
    }

    @MainActor
    private func updateSpeakerLibrary() {
        speakerLibrary.update(liveDevices: Array(devicesByID.values), groups: groupController.groups,
            mainOut: groupController.mainOut, selectedDeviceIDs: groupController.selectedDeviceIDs,
            appRouteDestinations: appRouting.appRoutes.map(\.destination),
            routedAppNamesByDeviceID: routedAppNamesByDeviceID,
            recoveryIDs: popoverController?.speakerRecoveryIDs ?? [])
        speakerSearch.libraryDidChange()
    }

    @MainActor
    private func refreshSpeakerBluetoothAccess() {
        let access = SpeakerBluetoothAccessPresentation(status: permissionProviders.bluetoothReader.currentStatus(),
                                                        priming: primingSpeakerBluetooth)
        mixerWindowController?.setSpeakerBluetoothAccess(access)
        popoverController?.refreshSpeakerPresentation()
    }

    @MainActor
    private func requestSpeakerBluetoothAccess() {
        let access = SpeakerBluetoothAccessPresentation(status: permissionProviders.bluetoothReader.currentStatus(),
                                                        priming: primingSpeakerBluetooth)
        switch access.action {
        case .openSettings(let pane):
            NSWorkspace.shared.open(pane.url)
        case .none:
            return
        case .prime:
            guard !primingSpeakerBluetooth else { return }
            primingSpeakerBluetooth = true
            surface.shell.setPermissionPromptInFlight(true)
            refreshSpeakerBluetoothAccess()
            permissionProviders.bluetoothPrimer.prime { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.surface.shell.setPermissionPromptInFlight(false)
                    self.primingSpeakerBluetooth = false
                    self.refreshSpeakerBluetoothAccess()
                    if self.surface.isShown {
                        self.surface.shell.returnToFront()
                    }
                }
            }
        }
    }

    /// Feeds the status icon the current fleet, routes, Main Out membership,
    /// master and mute.
    private func updateStatusItem() {
        statusItemController.update(devices: Array(devicesByID.values),
                                    liveRoutedAppNames: routedAppNamesByDeviceID,
                                    isMainOutMember: groupController.isMainOutMember,
                                    masterVolumePercent: groupController.mainOutMasterVolume,
                                    isMainOutMuted: groupController.isMainOutMuted)
    }

    private func repaintFromCurrentState() {
        // One snapshot, taken first and handed to everyone — the controller
        // included, so its device reads stop hopping onto the backend's state
        // queue. `devicesByID` is folded from the backend's own events, so it is
        // already current here.
        updatingSpeakerSnapshot = true
        defer { updatingSpeakerSnapshot = false }
        let devices = Array(devicesByID.values)
        groupController.updateDevices(devices)
        // Establish the out-of-the-box default (current device selected ⇒
        // passthrough) once the fleet is known (SPEC §9b). No-op after the first
        // time / if a persisted selection was loaded. Seeded from the snapshot
        // above, so it sees this event's fleet rather than the previous one's.
        groupController.ensureDefaultSelection()
        updateSpeakerLibrary()
        // Feed the popover (repaints open rows in place, or caches for next
        // open), then drive the status icon.
        popoverController.update(devices: devices)
        // Keep the interceptor's step-from value current. It can't read Main
        // synchronously from a tap callback, so the value has to be pushed, and
        // this repaint already runs on every event that could have moved it.
        volumeKeyInterceptor.setCurrentMainVolume(groupController.mainOutMasterVolume)
        // The status icon is a truthful glance: its rings show the Main Out
        // master, its speaker is solid while anything is leaving the Mac (Main
        // Out or a live per-app route) and an outline otherwise, and a mark shows
        // when a Main Out member has failed or needs a password.
        updateStatusItem()
        // One "audio reached a speaker today" event per local day. Spent even
        // when consent is off — `capture` buffers or no-ops on its own rules,
        // and a latch that waited for consent would fire a stale day later.
        if let due = DailyActiveLatch.due(devices: devices,
                                          lastDay: settings.telemetryDailyActiveDay) {
            settings.telemetryDailyActiveDay = due.day
            Analytics.capture("streaming:daily_active", ["speaker_count": String(due.speakerCount)])
            if ExpiredTrialSurvey.countStreamingDay(settings: settings) {
                trialSurveyFetcher.refresh(analyticsAvailable: analyticsAvailable)
            }
            RemoteSurvey.recordStreamingDay(settings: settings)
        }
        remoteSurveyFetcher.refresh(analyticsAvailable: analyticsAvailable)
        // Keep the Scenes and Speakers screens in lockstep with the same
        // snapshot. Nil until either tab has been visited, and its own hidden-means-idle gate drops
        // the rebuild whenever the user is looking at another screen — so a
        // backend event never builds or repaints a screen nobody can see.
        mixerWindowController?.update(devices: devices)
        // Companion (T7): every event that reaches this shared tail changed
        // the device model (or the live-route map) — coalesce a broadcast.
        // Early-return cases above schedule their own where snapshot-relevant.
        companionCoordinator.scheduleBroadcast()
    }

    // MARK: stderr logging (T-U1 — real UI in T-U2)

    private func describe(_ event: BackendEvent) -> String {
        switch event {
        case .deviceAdded(let d):
            return "deviceAdded(\(d.name), vol \(d.volume), selected \(d.isSelected))"
        case .deviceUpdated(let d):
            return "deviceUpdated(\(d.name), vol \(d.volume), muted \(d.isMuted), selected \(d.isSelected))"
        case .deviceRemoved(let id):
            return "deviceRemoved(\(id))"
        case .level(let id, let rms):
            return "level(\(id), \(rms))"
        case .appLevel(let bundleID, let rms):
            return "appLevel(\(bundleID), \(rms))"
        case .systemVolumeChanged(let volume):
            return "systemVolumeChanged(\(volume)) — syncing Main Out"
        case .systemVolumeOwnershipChanged(let weOwnIt):
            return weOwnIt
                ? "systemVolumeOwnershipChanged(true) — output takes no volume write, intercepting the keys"
                : "systemVolumeOwnershipChanged(false) — macOS owns the keys again, tap removed"
        case .routedApps(let deviceID, let appNames):
            return "routedApps(\(deviceID), [\(appNames.joined(separator: ", "))])"
        case .routedAppRunning(let bundleID, let isRunning):
            return "routedAppRunning(\(bundleID), isRunning: \(isRunning))"
        case .remoteTransport(let command):
            return "remoteTransport(\(command)) — driving Mac media playback"
        case .localFallbackActive(let active):
            return "localFallbackActive(\(active)) — \(active ? "speakers unreachable, playing on this Mac" : "device reconnected, resuming")"
        case .systemDefaultIsAirPlayActive(let active):
            return "systemDefaultIsAirPlayActive(\(active)) — \(active ? "system default output is also AirPlay, echo risk" : "no longer double-pathed")"
        case .streamHealth(let id, let recovering):
            return "streamHealth(\(id), recovering: \(recovering))"
        case .takeoverStatus(let status):
            return "takeoverStatus(\(status.map { "\($0)" } ?? "nil"))"
        case .captureFailed(let message, let retrying):
            return "captureFailed(\(message ?? "cleared"), retrying: \(retrying))"
        case .routingBlockedNeedsDefault(let active):
            return "routingBlockedNeedsDefault(\(active)) — \(active ? "actively routing but the aggregate isn't the Mac's default output" : "aggregate is default again / routing stopped")"
        case .btFirstMixAlignmentPrompt(let deviceID):
            return "btFirstMixAlignmentPrompt(\(deviceID)) — never-aligned BT speaker joined its first mix, playing as-is"
        }
    }

    /// The per-event trace, silent unless `AUDIOUT_DEBUG_EVENTS=1`. The guard
    /// comes FIRST so `describe(event)` never even builds a string nobody is
    /// going to read — that interpolation ran on every event in every shipping
    /// build, ahead of a blocking stderr write.
    private func logEvent(_ event: BackendEvent) {
        guard debugEvents else { return }
        log("event: \(describe(event))")
    }

    func log(_ message: String) {
        audioutEmergencyWriteStderr("[Audiout] \(message)\n")
    }

    // MARK: - Diagnostics bundle (Settings › About › Save diagnostics…)

    /// Asks where to save, writes the bundle there, reveals it, and offers a
    /// mail draft. A mail link cannot attach a file, so the draft's body says
    /// to attach the one just saved. Nothing leaves the Mac from here.
    @MainActor
    private func saveDiagnostics() {
        let info = AboutInfo.current()
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyyMMdd-HHmm"
        stamp.locale = Locale(identifier: "en_US_POSIX")
        let fileName = "Audiout-diagnostics-\(stamp.string(from: Date())).zip"

        let panel = NSSavePanel()
        panel.nameFieldStringValue = fileName
        panel.directoryURL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        let snapshot = DiagnosticsBundle.StateSnapshot(
            settings: settings,
            app: info.appName, version: info.version, build: info.build,
            backend: String(describing: type(of: backend)),
            ptpHelper: "\(permissionProviders.ptpHelper.status)",
            devices: backend.devices)
        do {
            try DiagnosticsBundle.write(to: destination, snapshot: snapshot)
        } catch {
            log("diagnostics bundle failed: \(error)")
            let alert = NSAlert()
            alert.messageText = "Audiout couldn’t save the diagnostics file"
            alert.informativeText = "Try a different folder, or check that the disk isn’t full."
            alert.runModal()
            return
        }
        Analytics.capture("support:diagnostics_saved")
        NSWorkspace.shared.activateFileViewerSelecting([destination])

        let alert = NSAlert()
        alert.messageText = "Diagnostics saved"
        alert.informativeText = "Attach \(destination.lastPathComponent) to your email and describe what happened."
        alert.addButton(withTitle: "Email support")
        alert.addButton(withTitle: "Done")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        var components = URLComponents()
        components.scheme = "mailto"
        components.path = "support@audiout.app"
        components.queryItems = [
            URLQueryItem(name: "subject", value: "Audiout \(info.version) (\(info.build)) on macOS \(ProcessInfo.processInfo.operatingSystemVersionString)"),
            URLQueryItem(name: "body", value: "Please attach \(destination.lastPathComponent) (saved to \(destination.deletingLastPathComponent().lastPathComponent)) and describe what happened.\n\n"),
        ]
        if let url = components.url { NSWorkspace.shared.open(url) }
    }
}

// MARK: - CompanionCoordinatorHost

/// The AppKit half of the companion wiring. Everything else moved to
/// `CompanionCoordinator` (AudioutCore) in the 2026-09-17 review; what is left
/// here is what only this target can do — an `NSAlert`, an `NSWorkspace`
/// enumeration, app icons, popover repaints, and the app's own lifecycle flag.
extension AppDelegate: CompanionCoordinatorHost {

    /// The T24 approval alert: the question, why it matters, the pairing
    /// code the phone is showing in six boxes, and Allow / Don't Allow.
    /// Reports the answer back to `CompanionApprovalController` (which
    /// settles every connection waiting on it). Main-actor and modal — the
    /// SERVER never blocks (its queue keeps running; only this app's own UI
    /// waits), and the controller shows one prompt at a time. Nobody clicked
    /// anything to cause it, so it brings the app forward and beeps. Allow is
    /// drawn as the primary button but has no key equivalent: Return does
    /// nothing and Escape is Don't Allow, so a key press aimed at something
    /// else never approves a
    /// phone. An abort from `withdrawApprovalPrompt` is not the user's answer
    /// and records nothing.
    @MainActor
    func presentApprovalPrompt(clientID: String, clientName: String, pairingCode: String,
                               respond: @escaping (Bool) -> Void) {
        // Headless harnesses must never flash real UI; not answering leaves
        // the decision unmade and the server's own approval deadline closes
        // the connection.
        guard !HeadlessRuntime.isActive, !isTerminating else { return }
        let alert = NSAlert()
        alert.messageText = CompanionApprovalPrompt.messageText
        alert.informativeText = CompanionApprovalPrompt.informativeText(
            clientName: clientName, settingsPaneVisible: AppSettings.remoteAppIsVisible(settings: settings))
        alert.icon = Self.lockBadgedAppIcon()
        alert.accessoryView = Self.pairingCodeBoxes(pairingCode)
        let allow = alert.addButton(withTitle: "Allow")
        allow.keyEquivalent = ""
        allow.bezelColor = .controlAccentColor
        if #available(macOS 26.0, *) { allow.tintProminence = .primary }
        alert.addButton(withTitle: "Don't Allow").keyEquivalent = "\u{1b}"
        alert.window.level = .floating
        NSApp.activate(ignoringOtherApps: true)
        NSSound.beep()
        companionApprovalAlerts[clientID] = alert
        let outcome = alert.runModal()
        companionApprovalAlerts.removeValue(forKey: clientID)
        guard outcome != .abort else { return }
        respond(outcome == .alertFirstButtonReturn)
    }

    /// The app icon with a `lock.fill` symbol in a white circle at its
    /// bottom-right corner, for the approval alert.
    private static func lockBadgedAppIcon() -> NSImage {
        let icon = NSApp.applicationIconImage ?? NSImage()
        return NSImage(size: NSSize(width: 64, height: 64), flipped: false) { rect in
            icon.draw(in: rect)
            let badge = NSRect(x: rect.maxX - 28, y: 0, width: 28, height: 28)
            // A faint shadow keeps the white circle visible against the
            // icon's pale background.
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowBlurRadius = 2
            shadow.shadowOffset = NSSize(width: 0, height: -1)
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.3)
            shadow.set()
            NSColor.white.setFill()
            NSBezierPath(ovalIn: badge.insetBy(dx: 1, dy: 1)).fill()
            NSGraphicsContext.restoreGraphicsState()
            let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
                .applying(.init(paletteColors: [.black]))
            if let lock = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(config) {
                let size = lock.size
                lock.draw(in: NSRect(x: badge.midX - size.width / 2, y: badge.midY - size.height / 2,
                                     width: size.width, height: size.height))
            }
            return true
        }
    }

    /// The approval alert's code: one large digit per rounded box, read
    /// aloud by VoiceOver as a single "Pairing code 0 9 2 2 1 9".
    private static func pairingCodeBoxes(_ pairingCode: String) -> NSView {
        let boxes = pairingCode.map { digit -> NSView in
            let label = NSTextField(labelWithString: String(digit))
            label.font = Tokens.Font.pairingCode
            label.alignment = .center
            label.translatesAutoresizingMaskIntoConstraints = false
            let box = NSBox()
            box.boxType = .custom
            box.cornerRadius = 8
            box.borderWidth = 1
            box.borderColor = .separatorColor
            box.fillColor = .quaternaryLabelColor.withAlphaComponent(0.06)
            box.contentViewMargins = .zero
            box.translatesAutoresizingMaskIntoConstraints = false
            box.contentView?.addSubview(label)
            NSLayoutConstraint.activate([
                box.widthAnchor.constraint(equalToConstant: 36),
                box.heightAnchor.constraint(equalToConstant: 46),
                label.centerXAnchor.constraint(equalTo: box.centerXAnchor),
                label.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            ])
            return box
        }
        let row = NSStackView(views: boxes)
        row.spacing = 6
        row.setAccessibilityElement(true)
        row.setAccessibilityRole(.staticText)
        row.setAccessibilityLabel(CompanionApprovalPrompt.accessibilityLabel(code: pairingCode))
        row.frame.size = row.fittingSize
        return row
    }

    /// Close the prompt shown for `clientID`, if it's still the one on
    /// screen. Only the alert AT THE TOP of the modal stack can be aborted;
    /// a withdrawn alert buried under a newer nested modal is left for the
    /// user to answer, whose answer just records today's ordinary decision
    /// for that phone.
    /// razor: no queueing to withdraw a covered alert — T24 opens at most
    /// one prompt per unresolved phone, so nesting is rare and harmless.
    @MainActor
    func withdrawApprovalPrompt(clientID: String) {
        guard let alert = companionApprovalAlerts[clientID], NSApp.modalWindow === alert.window else { return }
        NSApp.abortModal()
    }

    /// The `.regular` running apps. Mirrors
    /// `PopoverController.defaultRunningAppsProvider`'s recipe MINUS the
    /// per-app `.icon` fetch the snapshot never needs — the enumeration + icon
    /// reads were the dominant per-broadcast cost. `NSWorkspace` remains the
    /// ground truth the backend's own `routedAppRunning` events are derived
    /// from; the coordinator caches this, and the launch/terminate observers
    /// invalidate that cache on exactly the edges that change it.
    @MainActor
    func runningApplications() -> [(bundleID: String, displayName: String)] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap { app -> (bundleID: String, displayName: String)? in
                guard let bundleID = app.bundleIdentifier else { return nil }
                return (bundleID, app.localizedName ?? bundleID)
            }
    }

    /// Answer one phone's `requestAppIcons` with paged icon frames, then
    /// call `completion` — at once when nothing is left to send.
    ///
    /// TRUST BOUNDARY: the only bundle IDs answered are ones this phone can
    /// already see in the snapshot — its routed apps plus the coordinator's
    /// `addableApps()`. So an approved phone learns nothing new from an
    /// answer, and this must never become an "is app X installed?" oracle for
    /// the rest of the Mac. Shape is checked as well (non-empty, ≤128 chars,
    /// bundle-ID alphabet): the id becomes a cache filename downstream, so a
    /// malformed one is refused here rather than relied on being caught later.
    @MainActor
    func serveAppIconPages(_ requested: [String], to clientID: UUID,
                           completion: @escaping @MainActor () -> Void) {
        var allowed = Set(appRouting.appRoutes.map(\.bundleID))
        allowed.formUnion(companionCoordinator.addableApps().map(\.bundleID))
        let wanted = requested.filter { bundleID in
            allowed.contains(bundleID)
                && !bundleID.isEmpty && bundleID.count <= 128
                && bundleID.unicodeScalars.allSatisfy { Self.bundleIDAllowed.contains($0) }
        }.prefix(CompanionAppIcons.maxRequestedBundleIDs)
        guard !wanted.isEmpty else {
            completion()
            return
        }
        sendAppIconPage(AppIconCache.chunk(Array(wanted)), index: 0, to: clientID,
                        completion: completion)
    }

    /// A licence key bought on the phone. Kept in this target
    /// because it needs `LicenseValidator`, the gate and
    /// `applyLicenseState`, none of which an AppKit-free type owns. The phone
    /// is answered only after the licence server's verdict; with the gate up,
    /// an accepted key then opens it, and the gate's own pass runs
    /// `applyLicenseState` and the check-in.
    @MainActor
    func activateLicenseKey(_ key: String,
                            reply: @escaping (CompanionServer.CommandResult) -> Void) {
        // The gate's check and the phone's must not race on the same stored
        // key, so the phone is told to retry rather than silently dropped or
        // falsely accepted.
        if licenseGateController?.isChecking == true {
            reply(CompanionServer.CommandResult(applied: false, refusalReason: "Your Mac is checking another licence key. Try again in a moment.",
                                                refusalCode: CompanionRefusalCode.busy))
            return
        }
        CompanionLicenseActivation(settings: settings).activate(key: key) { [weak self] result in
            reply(result)
            guard let self, !self.isTerminating else { return }
            if result.applied, let gate = self.licenseGateController {
                gate.passWithStoredKey()
                return
            }
            // `applyLicenseState` is what pushes the companion token that
            // unlocks the phone. A refusal re-reads state too, because the
            // activation may have restored the previous key.
            self.applyLicenseState()
            if result.applied { LicenseCheckIn(settings: self.settings).checkInIfNeeded() }
        }
    }

    @MainActor
    func devices() -> [Device] { Array(devicesByID.values) }

    @MainActor
    func symbolName(for device: Device) -> String {
        deviceIconController.symbolName(for: device)
    }

    @MainActor
    func routedAppNames() -> [String: [String]] { routedAppNamesByDeviceID }

    /// A phone arrived or left: the Setup card's completion and the alignment
    /// wizard's iPhone panel both turn on it.
    @MainActor
    func clientCountDidChange(_ count: Int) {
        permissionAuditModel?.noteRemoteAppClientCount(count)
        popoverController?.refreshRemoteInviteState()
        // A phone arriving is when a stale proof matters; a refreshed one
        // reaches it through `applyLicenseState`'s push.
        if count > 0 {
            licenseProofRefresher?.refreshIfNeeded()
        }
    }

    @MainActor
    func alignmentRunStarted(deviceID: String) {
        popoverController?.noteCompanionAlignmentRunStarted(deviceID: deviceID)
    }

    @MainActor
    func alignmentMoved(deviceID: String, byMs: Double) {
        popoverController?.noteAlignmentMovedSinceLastTime(deviceID: deviceID, byMs: byMs)
    }
}


/// Small floating "Disconnecting…" indicator shown while `applicationShouldTerminate`
/// waits on `stopAndWait(timeout:)` (C1, user-requested) — so a multi-hundred-ms quit
/// reads as deliberate rather than a hang. Nonactivating so it never steals focus, and
/// dies with the process regardless, but `AppDelegate` closes it explicitly before
/// replying so the exit looks clean rather than an indicator vanishing mid-frame.
@MainActor
final class QuittingIndicatorPanel: NSPanel {

    static func showCentered() -> QuittingIndicatorPanel {
        let panel = QuittingIndicatorPanel()
        panel.center()
        panel.orderFrontRegardless()
        return panel
    }

    private init() {
        let size = NSSize(width: 220, height: 64)
        super.init(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false)
        // A programmatic NSPanel defaults `isReleasedWhenClosed` to true (AppKit
        // releases it on close) — combined with the strong `quittingIndicator`
        // property that ALSO releases it (cleared to nil after close), that's a
        // double-release. This class has no window controller to own that
        // instead, so ARC via the property is the one owner.
        isReleasedWhenClosed = false
        isFloatingPanel = true
        level = .floating
        isOpaque = false
        backgroundColor = Tokens.Color.clear
        hasShadow = true
        hidesOnDeactivate = false
        // Same space manners as the app's other windows (onboarding, the
        // surface shell): follow the user to the active Space, and stay
        // visible over a full-screen app — a quit started there should still
        // show its indicator.
        collectionBehavior.formUnion([.moveToActiveSpace, .fullScreenAuxiliary])

        let effectView = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        // The token alias resolves `.menu` — the menu-surface material the
        // app's floating HUD chrome standardizes on (PLAN-ONE-SURFACE-032 P1
        // sanctions the look).
        effectView.material = Tokens.Material.popover
        effectView.state = .active
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = Tokens.Layout.panelCornerRadius
        effectView.layer?.masksToBounds = true
        // A1: opaque stand-in while Reduce Transparency is on, live-updating.
        ReduceTransparencyFallbackView.install(in: effectView)

        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        spinner.translatesAutoresizingMaskIntoConstraints = false

        let label = NSTextField(labelWithString: "Disconnecting…")
        label.font = Tokens.Font.body
        label.textColor = .labelColor
        label.translatesAutoresizingMaskIntoConstraints = false

        effectView.addSubview(spinner)
        effectView.addSubview(label)
        NSLayoutConstraint.activate([
            spinner.leadingAnchor.constraint(equalTo: effectView.leadingAnchor, constant: 24),
            spinner.centerYAnchor.constraint(equalTo: effectView.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: spinner.trailingAnchor, constant: 12),
            label.trailingAnchor.constraint(lessThanOrEqualTo: effectView.trailingAnchor, constant: -16),
            label.centerYAnchor.constraint(equalTo: effectView.centerYAnchor),
        ])

        contentView = effectView
    }
}
