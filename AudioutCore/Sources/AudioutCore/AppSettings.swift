// SPDX-License-Identifier: GPL-2.0-or-later

import AirPlayEngine
import Foundation

/// How the app resolves its light/dark appearance (Settings › Appearance).
///
/// `.system` is the default and the historical behaviour — the app forces no
/// `NSAppearance` and everything resolves from `effectiveAppearance` (SPEC §9:
/// "dark/light just work"). `.light`/`.dark` are the user override, applied
/// app-wide by the app layer via `NSApp.appearance` (Core stays AppKit-free).
public enum AppearanceTheme: String, CaseIterable, Sendable {
    case system
    case light
    case dark
}

/// The accent dial (Settings › Appearance › Accent — Warm Signal spec §1.3,
/// decision i): how strongly the gold instrument tokens render. TWO positions
/// — `.fullGold` is the flagship default; `.subtle` desaturates the gold
/// channel and removes the glow. The dial remaps ONLY the gold channel;
/// `failure`, the edge tokens and every text token are never remapped. A value
/// persisted by a build that had a third position no longer decodes, and the
/// getter's existing `?? .fullGold` fallback catches it. Core owns only the
/// persisted choice; the token remap itself lives with the token module
/// (`AudioutSharedUI.Tokens`), since Core imports no AppKit.
public enum AccentStyle: String, CaseIterable, Sendable {
    case fullGold
    case subtle
}

/// Settings › General, "Menu bar icon": `.audiout` is the icon drawn in code
/// (a hi-fi speaker with three rings beside it), `.speaker` the stock SF Symbol.
public enum MenuBarIconStyle: String, CaseIterable, Sendable {
    case audiout
    case speaker
}

/// What the license server last said about the stored key (`POST /v1/validate`).
/// The raw values are the server's own strings, so a response maps straight
/// across. `active`/`revoked` are answers about a real key; `unknown` means the
/// server has no such key; `invalid` means the text isn't key-shaped at all.
public enum LicenseStatus: String {
    case active
    case revoked
    case unknown
    case invalid
}

/// Dev builds only: which licence server the Settings › General › Developer
/// "Licence server" popup points the app at. `url` is `nil` for
/// ``buildDefault``, which keeps the bundle's own `AudioutLicenseServerURL`.
public enum LicenseServerChoice: String, CaseIterable {
    case buildDefault
    case staging
    case production

    public var url: URL? {
        switch self {
        case .buildDefault: return nil
        case .staging: return URL(string: "https://license-staging.audiout.app")
        case .production: return URL(string: "https://license.audiout.app")
        }
    }
}

/// The app's **scalar** user preferences, backed by `UserDefaults`.
///
/// This is the deliberate other half of the persistence split (decided with the
/// popover-routing work): *scalars* (theme, small booleans) live in
/// `UserDefaults` — the platform norm, trivial, and what a Settings window
/// expects — while *list* data keeps the Codable-store idiom (`AppRouteStore`,
/// `GroupStore`, `RoutingStore`, and the future `ExcludedAppsStore`). Don't grow
/// a JSON store for three booleans, and don't push a device/app list in here.
///
/// A value type over a reference (`UserDefaults`): setters are `nonmutating`
/// because they write through to the store, so `let settings = AppSettings()`
/// still mutates persisted state. The store is injectable so tests use a
/// throwaway suite and never touch `.standard`.
///
/// Not `Sendable` (it wraps `UserDefaults`, which isn't) — it's used only on the
/// main actor (app delegate + settings panes), so it never crosses actors.
public struct AppSettings {

    private let defaults: UserDefaults
    private let licenseServerURLOverride: URL?
    private let devBuild: Bool
    private let buyURLOverride: URL?
    private let secrets: SecretStoring

    /// - Parameters:
    ///   - licenseServerURL: overrides the bundle-supplied license server (see
    ///     ``licenseServerURL``).
    ///   - buyURL: overrides the bundle-supplied purchase page (see ``buyURL``).
    ///
    ///   Both exist because the values normally come from the app bundle's
    ///   Info.plist, and under `swift test` `Bundle.main` is the test
    ///   runner — there is no other way to exercise a build that HAS a license
    ///   server. The app always passes neither.
    ///   - secrets: where ``licenseKey`` and ``companionToken`` live. `nil`
    ///     picks the login keychain in a real app run and `defaults` under
    ///     `swift test` / headless tools (``HeadlessRuntime``), so the suites
    ///     that set a key through a throwaway suite keep working unchanged.
    ///   - isDevBuild: whether ``licenseServerChoice`` is honoured; a test seam
    ///     like `licenseServerURL`, since the test runner is never a dev build.
    public init(defaults: UserDefaults = .standard,
                licenseServerURL: URL? = nil,
                buyURL: URL? = nil,
                secrets: SecretStoring? = nil,
                isDevBuild: Bool = Self.isDevBuild) {
        self.defaults = defaults
        self.licenseServerURLOverride = licenseServerURL
        self.devBuild = isDevBuild
        self.buyURLOverride = buyURL
        self.secrets = secrets ?? (HeadlessRuntime.isActive ? DefaultsSecretStore(defaults) : KeychainSecretStore())
    }

    /// Reads a secret. A value an older build left in `defaults` moves to
    /// `secrets` on the first read that finds the store empty, and leaves
    /// `defaults` only once the store has taken it; a refused move keeps the
    /// value in `defaults` and is tried again on the next read. A `defaults`
    /// copy beside a stored value was left by a refused write, so it is the
    /// newer one: it wins, and moves into the store the same way. A read the
    /// store refused moves and deletes nothing: it answers with the `defaults`
    /// copy, if any, and says it was refused.
    private func readSecretNotingRefusal(_ key: String) -> (value: String?, refused: Bool) {
        switch secrets.read(key) {
        case .value(let value):
            guard !(secrets is DefaultsSecretStore), let newer = defaults.string(forKey: key) else {
                return (value, false)
            }
            if secrets.write(newer, for: key) { defaults.removeObject(forKey: key) }
            return (newer, false)
        case .refused:
            return (defaults.string(forKey: key), true)
        case .missing:
            guard let legacy = defaults.string(forKey: key) else { return (nil, false) }
            if secrets.write(legacy, for: key) { defaults.removeObject(forKey: key) }
            return (legacy, false)
        }
    }

    private func readSecret(_ key: String) -> String? {
        readSecretNotingRefusal(key).value
    }

    /// Writes a secret. Once the store has it, any copy still in `defaults`
    /// goes too (unless `defaults` IS the store), or the next read would migrate
    /// a cleared value back. A value the store refuses lands in `defaults`
    /// instead, so a locked keychain never loses the licence key.
    private func writeSecret(_ value: String?, for key: String) {
        let stored = secrets.write(value, for: key)
        guard !(secrets is DefaultsSecretStore) else { return }
        if stored {
            defaults.removeObject(forKey: key)
        } else {
            defaults.set(value, forKey: key)
        }
    }

    private enum Keys {
        static let theme = "appearance.theme"
        static let accentStyle = "appearance.accentStyle"
        static let startBufferMs = "audio.startBufferMs"
        static let hasCompletedSetup = "setup.hasCompleted"
        static let speakerSyncWasEnabled = "speakerSync.wasEnabled"
        static let localNetworkWasGranted = "localNetwork.wasGranted"
        static let reconnectAtLaunch = "general.reconnectAtLaunch"
        static let wakeRestoreMinutes = "audio.wakeRestoreMinutes"
        static let connectVolume = "audio.connectVolume"
        static let mainOutVolume = "audio.mainOutVolume"
        static let syncOffsetMs = "audio.syncOffsetMs"
        static let btKeepAliveMinutes = "audio.btKeepAliveMinutes"
        static let allowRemoteControl = "companion.allowRemoteControl"
        static let licenseGatePresentation = "dev.licenseGatePresentation"
        static let licenseServerChoice = "dev.licenseServerChoice"
        static let surfacePinned = "surface.pinned"
        static let eqAdvancedExpanded = "eq.advancedExpanded"
        static let licenseKey = "license.key"
        static let licenseInstallID = "license.installID"
        static let licenseCheckInURL = "license.checkInURL"
        static let licenseStatus = "license.status"
        static let licenseMaxMajor = "license.maxMajor"
        static let licenseReason = "license.reason"
        static let licenseHasHeldPaid = "license.hasHeldPaid"
        static let licenseHasChosenOneSpeaker = "license.hasChosenOneSpeaker"
        static let companionToken = "license.companionToken"
        static let remoteConfigData = "remoteConfig.data"
        static let remoteConfigFetchedAt = "remoteConfig.fetchedAt"
        static let companionServerID = "companion.serverID"
        static let trialStartedAt = "trial.startedAt"
        static let trialExpiresAt = "trial.expiresAt"
        static let trialRegistered = "trial.registered"
        static let trialKey = "trial.key"
        static let trialBannerThreeDaysShown = "trial.bannerThreeDaysShown"
        static let trialBannerLastDayShown = "trial.bannerLastDayShown"
        static let telemetryOptIn = "telemetry.optIn"
        static let telemetryAsked = "telemetry.asked"
        static let telemetryConversionAskShown = "telemetry.conversionAskShown"
        static let licenseThankYouShown = "license.thankYouShown"
        static let trialEndedStreamingDays = "survey.trialEndedStreamingDays"
        static let expiredTrialSurveyDone = "survey.expiredTrialDone"
        static let expiredTrialUnansweredLooks = "survey.expiredTrialUnansweredLooks"
        static let surveyStreamingDays = "survey.streamingDays"
        static let surveyInstallSeenAt = "survey.installSeenAt"
        static let surveyFailureDays = "survey.failureDays"
        static let surveyHandledKeys = "survey.handled"
        static let surveyUnansweredLooks = "survey.unansweredLooks"
        static let surveyLastActivityAt = "survey.lastActivityAt"
        static let surveyLastActivityKey = "survey.lastActivityKey"
        static let telemetryDailyActiveDay = "telemetry.dailyActiveDay"
        static let touchBarControls = "general.touchBarControls"
        static let menuBarIconStyle = "general.menuBarIconStyle"
        static let mixerMembershipHintDismissed = "mixer.membershipHintDismissed"
        static let scenesSuggestionsHidden = "scenes.suggestionsHidden"
        static let installMoveUnreported = "install.moveUnreported"
        static let engineInstallSeed = "engine.installSeed"
    }

    /// The AirPlay engine's per-install seed, stable across launches so a
    /// receiver that remembers this sender keeps recognising it. Stored as 16
    /// hex digits; generated and stored on first read.
    public var engineInstallSeed: UInt64 {
        if let stored = defaults.string(forKey: Keys.engineInstallSeed),
           stored.count == 16, let seed = UInt64(stored, radix: 16) {
            return seed
        }
        let seed = SystemRandomNumberGenerator.freshInstallSeed()
        defaults.set(String(format: "%016llx", seed), forKey: Keys.engineInstallSeed)
        return seed
    }

    /// The user-selectable sender start-buffer options in ms (Settings › Audio
    /// › Advanced "Audio buffer", PLAN-LATENCY-SETTING.md). Bare numeric values
    /// by design (ahh, 2026-07-17): named presets with embedded delay text
    /// don't survive localization. 1000 is both the default and the floor —
    /// it leaves receivers a 750 ms jitter buffer, comfortably safe on
    /// ordinary Wi-Fi; 2250 is OwnTone-parity (the old behavior). The engine
    /// shim independently hard-clamps to 300...5000, so no stored value can
    /// produce a non-working session.
    public static let startBufferOptionsMs: [Int] = [1000, 1500, 2250]

    /// The default (and lowest offered) start buffer in ms.
    public static let defaultStartBufferMs = 1000

    /// The appearance override. Defaults to `.system` when unset or unrecognised
    /// (a value written by a newer build).
    public var theme: AppearanceTheme {
        get { defaults.string(forKey: Keys.theme).flatMap(AppearanceTheme.init(rawValue:)) ?? .system }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Keys.theme) }
    }

    /// The accent dial (Settings › Appearance › Accent, spec §1.3). Defaults to
    /// `.fullGold` when unset or unrecognised (a value written by a newer build).
    public var accentStyle: AccentStyle {
        get { defaults.string(forKey: Keys.accentStyle).flatMap(AccentStyle.init(rawValue:)) ?? .fullGold }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Keys.accentStyle) }
    }

    /// The persisted sender start buffer (ms). Values outside
    /// ``startBufferOptionsMs`` — including unset (0) and anything written by a
    /// newer/older build — resolve to ``defaultStartBufferMs``, so the getter
    /// can never return a value the UI doesn't offer.
    public var startBufferMs: Int {
        get {
            let stored = defaults.integer(forKey: Keys.startBufferMs)
            return Self.startBufferOptionsMs.contains(stored) ? stored : Self.defaultStartBufferMs
        }
        nonmutating set { defaults.set(newValue, forKey: Keys.startBufferMs) }
    }

    /// Whether the first-run setup/onboarding flow has been completed (the
    /// permission-priming window — ``SetupModel``). Defaults to `false` (unset),
    /// so a fresh install shows setup once; ``SetupModel/complete()`` flips it,
    /// and "Open Setup…" (Settings › General) never clears it — re-running
    /// setup is a manual re-open, not a reset of this flag. A plain scalar bool,
    /// exactly what this store is for (see the type comment). The launch gate
    /// that reads this is ``SetupModel/shouldPresentOnLaunch(settings:backendKind:)``.
    public var hasCompletedSetup: Bool {
        get { defaults.bool(forKey: Keys.hasCompletedSetup) }
        nonmutating set { defaults.set(newValue, forKey: Keys.hasCompletedSetup) }
    }

    /// Whether the Speaker Sync helper has EVER been seen `.enabled` — set the
    /// first time ``SetupModel`` reads that status, and cleared by an explicit
    /// skip of the Speaker Sync step. It gates the wake audit's "this was
    /// turned off in Login Items" nag (``SetupModel/unmetRequiredPermissions()``),
    /// so only a real REGRESSION re-opens the Setup window: a user who never
    /// approved the helper, or who passed on it, is never nagged about it.
    public var speakerSyncWasEnabled: Bool {
        get { defaults.bool(forKey: Keys.speakerSyncWasEnabled) }
        nonmutating set { defaults.set(newValue, forKey: Keys.speakerSyncWasEnabled) }
    }

    /// Whether a Local Network browse has EVER reached the network — written by
    /// ``SetupModel``'s one prime funnel the first time it proves the grant, and
    /// cleared only by a real refusal (the mDNS policy error).
    ///
    /// It exists because Local Network is the one permission with no silent
    /// read: browsing is what raises the system prompt, so a status of
    /// `.unknown` — which every freshly built ``SetupModel`` starts at — cannot
    /// be resolved by just looking. Without this bit, re-opening Setup showed a
    /// long-granted permission as un-asked and invited the user to grant it
    /// again (live report, 2026-08-29). With it, a fresh model starts from the
    /// proven grant and re-verifies by browsing, which raises no prompt on a
    /// permission already held.
    public var localNetworkWasGranted: Bool {
        get { defaults.bool(forKey: Keys.localNetworkWasGranted) }
        nonmutating set { defaults.set(newValue, forKey: Keys.localNetworkWasGranted) }
    }

    /// Settings › General "Reconnect last speakers when Audiout starts"
    /// (roadmap 050). Defaults to **off**: the locked launch behavior (ahh,
    /// 2026-07-17 — see `GroupController.init`) is that a previously-selected
    /// AirPlay device never auto-streams when the app opens; this bool is the
    /// sanctioned opt-in that lets `GroupController.ensureDefaultSelection()`
    /// resume the persisted routing set instead of seeding {local}.
    public var reconnectAtLaunch: Bool {
        get { defaults.bool(forKey: Keys.reconnectAtLaunch) }
        nonmutating set { defaults.set(newValue, forKey: Keys.reconnectAtLaunch) }
    }

    /// Options (in MINUTES) for the post-wake "restore Mac audio if speakers don't
    /// return" fallback (Settings › Audio, B6b). `0` means "Never". Bare numeric
    /// values by design (ahh, 2026-07-17: named presets with embedded text don't
    /// survive localization; the pane's popup formats these as "N minute(s)").
    public static let wakeRestoreMinuteOptions: [Int] = [0, 1, 2, 5, 10]

    /// The default wake-restore fallback (minutes). `2` — a short sleep reconnects
    /// in ~1–2 s, so 2 minutes only ever trips on a genuine "speaker isn't coming
    /// back" wake, at which point silent-everywhere is worse than un-muting the Mac.
    public static let defaultWakeRestoreMinutes = 2

    /// The persisted post-wake fallback in minutes (`0` = Never). Unset resolves to
    /// ``defaultWakeRestoreMinutes`` (NOT 0 — `UserDefaults.integer` returns 0 for a
    /// missing key, which is a valid "Never", so unset is distinguished via
    /// `object(forKey:)`). Any stored value outside ``wakeRestoreMinuteOptions``
    /// (a newer/older build) also resolves to the default.
    public var wakeRestoreMinutes: Int {
        get {
            guard defaults.object(forKey: Keys.wakeRestoreMinutes) != nil else {
                return Self.defaultWakeRestoreMinutes
            }
            let stored = defaults.integer(forKey: Keys.wakeRestoreMinutes)
            return Self.wakeRestoreMinuteOptions.contains(stored) ? stored : Self.defaultWakeRestoreMinutes
        }
        nonmutating set { defaults.set(newValue, forKey: Keys.wakeRestoreMinutes) }
    }

    /// Bluetooth silence keep-alive window in MINUTES (roadmap 085 decision 4):
    /// after the program goes quiet, BT sinks keep flagging their zeroed
    /// cycles as audio for this long so the A2DP transport never restarts —
    /// a restart rolls a fresh 20–90 ms latency and voids the alignment.
    /// `0` means "off". Same bare-number option style as
    /// ``wakeRestoreMinuteOptions``.
    public static let btKeepAliveMinuteOptions: [Int] = [0, 5, 10, 30]

    /// On by default: 10 minutes covers between-album gaps without keeping a
    /// battery speaker awake all night.
    public static let defaultBTKeepAliveMinutes = 10

    public var btKeepAliveMinutes: Int {
        get {
            guard defaults.object(forKey: Keys.btKeepAliveMinutes) != nil else {
                return Self.defaultBTKeepAliveMinutes
            }
            let stored = defaults.integer(forKey: Keys.btKeepAliveMinutes)
            return Self.btKeepAliveMinuteOptions.contains(stored) ? stored : Self.defaultBTKeepAliveMinutes
        }
        nonmutating set { defaults.set(newValue, forKey: Keys.btKeepAliveMinutes) }
    }

    /// The default starting volume (percent) a speaker gets the moment it joins
    /// the output set (Settings › Audio "Volume when connecting a speaker"). A
    /// MODERATE 35% by deliberate product decision (G1-N1): the seed used to be
    /// inherited from the Mac's current system level, but Mac speakers often run
    /// loud, so a real AirPlay speaker could BLAST the user on first connect — a
    /// jarring, arguably unsafe first impression. A fixed moderate default is
    /// predictable and safe; the per-device slider still takes over immediately
    /// afterward.
    public static let defaultConnectVolume = 35

    /// The lowest connect volume the setting can hold. NOT 0 on purpose: the
    /// AirPlay volume model maps 0% to ≈ −30 dB, the quietest non-muted level —
    /// effectively silent on the receiver. Seeding a connect at 0 is the −30 dB
    /// "silent connect" trap (see `NativeBackend.connectVolumeSeed`); clamping the
    /// floor above 0 here makes that unreachable through this setting. A low but
    /// audible floor so a user who wants a quiet connect still gets one.
    public static let minConnectVolume = 5

    /// The highest connect volume the setting can hold.
    public static let maxConnectVolume = 100

    /// The default main-out volume (percent). Used when the setting is unset or
    /// during initialization of a new routing session.
    public static let defaultMainOutVolume = 100

    /// The lowest main-out volume the setting can hold.
    public static let minMainOutVolume = 0

    /// The highest main-out volume the setting can hold.
    public static let maxMainOutVolume = 100

    /// The persisted connect-time seed volume (percent), clamped to
    /// ``minConnectVolume``…``maxConnectVolume`` on both read and write so no
    /// stored value — unset (0), a newer build's out-of-range value, or a hand-
    /// edited default — can ever reintroduce the silent-connect floor. Unset
    /// resolves to ``defaultConnectVolume`` (distinguished from a stored 0 via
    /// `object(forKey:)`, then clamped regardless).
    public var connectVolume: Int {
        get {
            guard defaults.object(forKey: Keys.connectVolume) != nil else {
                return Self.defaultConnectVolume
            }
            let stored = defaults.integer(forKey: Keys.connectVolume)
            return min(max(stored, Self.minConnectVolume), Self.maxConnectVolume)
        }
        nonmutating set {
            defaults.set(min(max(newValue, Self.minConnectVolume), Self.maxConnectVolume), forKey: Keys.connectVolume)
        }
    }

    /// The persisted main-out volume (percent), clamped to
    /// ``minMainOutVolume``…``maxMainOutVolume`` on both read and write so no
    /// stored value — unset (0), a newer build's out-of-range value, or a hand-
    /// edited default — can ever escape the valid range. Unset resolves to
    /// ``defaultMainOutVolume`` (distinguished from a stored 0 via `object(forKey:)`,
    /// then clamped regardless).
    public var mainOutVolume: Int {
        get {
            guard defaults.object(forKey: Keys.mainOutVolume) != nil else {
                return Self.defaultMainOutVolume
            }
            let stored = defaults.integer(forKey: Keys.mainOutVolume)
            return min(max(stored, Self.minMainOutVolume), Self.maxMainOutVolume)
        }
        nonmutating set {
            defaults.set(min(max(newValue, Self.minMainOutVolume), Self.maxMainOutVolume), forKey: Keys.mainOutVolume)
        }
    }

    /// The lowest/highest manual sync-offset the setting can hold, and the
    /// unset/reset default (T-OFFSET-UI, Settings › Audio › Advanced). Bare
    /// milliseconds by design — same house rule as ``startBufferOptionsMs``/
    /// ``wakeRestoreMinuteOptions``: no named preset survives localization. Signed
    /// — a device that reports its own latency wrong needs to be nudged either
    /// direction (R1), so unlike the connect-volume floor this range straddles
    /// zero. ±500 ms comfortably covers any plausible misreport while keeping the
    /// slider usable (a wider range buys nothing but a mis-clickable control).
    public static let minSyncOffsetMs = -500
    public static let maxSyncOffsetMs = 500
    public static let defaultSyncOffsetMs = 0

    /// The persisted manual sync-offset bias (ms), clamped to
    /// ``minSyncOffsetMs``…``maxSyncOffsetMs`` on both read and write. Added, as a
    /// static user bias, on top of the computed+corrected delay target inside
    /// ``SyncTiming/totalDelayNanos(presentationDelayMs:localOutputLatencySeconds:safetyMarginMs:userOffsetMs:)``.
    /// Unset resolves to ``defaultSyncOffsetMs`` (0) — distinguished from an
    /// explicitly-stored 0 via `object(forKey:)`, though both resolve to the same
    /// value, exactly like ``wakeRestoreMinutes``'s unset-vs-zero handling.
    public var syncOffsetMs: Int {
        get {
            guard defaults.object(forKey: Keys.syncOffsetMs) != nil else {
                return Self.defaultSyncOffsetMs
            }
            let stored = defaults.integer(forKey: Keys.syncOffsetMs)
            return min(max(stored, Self.minSyncOffsetMs), Self.maxSyncOffsetMs)
        }
        nonmutating set {
            defaults.set(min(max(newValue, Self.minSyncOffsetMs), Self.maxSyncOffsetMs), forKey: Keys.syncOffsetMs)
        }
    }

    /// Whether the iPhone companion app may connect to and control this Mac
    /// (Settings › Audiout Remote "Allow control from iPhone on this network").
    /// On a shipping build it defaults to **`true`** when unset (T22 flip, the owner's call
    /// 2026-08-06): the phone app ships alongside the Mac app now, and the
    /// per-phone approval gate (T24) means an enabled listener still admits
    /// nobody the user hasn't explicitly approved. A dev build
    /// (``isDevBuild``) defaults to `false`, so it listens only once its
    /// owner turns the switch on. Unchecking the switch stores `false` and wins. See
    /// ``resolvedAllowRemoteControl(explicit:environment:offered:settings:)``
    /// for the env-var override and the ``remoteAppIsOffered`` build switch
    /// that sit above it, which is what AppDelegate actually reads at launch.
    public var allowRemoteControl: Bool {
        get {
            guard defaults.object(forKey: Keys.allowRemoteControl) != nil else {
                return Self.defaultAllowRemoteControl(isDevBuild: Self.isDevBuild)
            }
            return defaults.bool(forKey: Keys.allowRemoteControl)
        }
        nonmutating set { defaults.set(newValue, forKey: Keys.allowRemoteControl) }
    }

    /// ``allowRemoteControl`` when nothing is stored: on for the shipping app,
    /// off for a dev build until its owner turns the switch on.
    static func defaultAllowRemoteControl(isDevBuild: Bool) -> Bool { !isDevBuild }

    /// The env var that force-overrides ``allowRemoteControl`` for one launch,
    /// mirroring `BackendKind.environmentVariableName`'s dev-convenience idiom.
    public static let allowRemoteControlEnvironmentVariableName = "AUDIOUT_COMPANION"

    /// Whether this build offers the iPhone companion at all: `true` for every
    /// build, shipping and dev alike. `AUDIOUT_COMPANION` still wins over it.
    public static var remoteAppIsOffered: Bool { true }

    /// Whether the Mac shows anything that names the iPhone app: the Settings
    /// pane, the Setup card, the alignment wizard's iPhone link, the licence
    /// gate's phone line. Every such surface asks this and nothing else. The
    /// companion server does not: it follows
    /// ``resolvedAllowRemoteControlWithSource(explicit:environment:offered:settings:)``,
    /// so a phone can still connect while every mention is hidden.
    ///
    /// In order: `AUDIOUT_COMPANION` `1`/`on` shows and `0`/`off` hides; a build
    /// that does not offer the companion hides; a dev build shows; otherwise
    /// the stored `app-config.json` decides, and only a JSON `true` at
    /// `mac.remote.visible` shows. Unlike the licence switch, the file's age is
    /// not checked: the last file that parsed stays in force until a newer one
    /// replaces it.
    public static func remoteAppIsVisible(
        settings: AppSettings,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isDevBuild: Bool = Self.isDevBuild,
        offered: Bool = remoteAppIsOffered
    ) -> Bool {
        switch environment[allowRemoteControlEnvironmentVariableName]?.lowercased() {
        case "1", "on": return true
        case "0", "off": return false
        default: break
        }
        guard offered else { return false }
        if isDevBuild { return true }
        return settings.remoteConfigData.flatMap(RemoteAppConfig.parse)?.remoteIsVisible ?? false
    }

    /// Dev builds only: the Settings › General › Developer "Licence gate"
    /// popup. ``LicenseGatePresentation/resolved(environment:settings:isDevBuild:)``
    /// reads it only when ``isDevBuild``; a shipping build never does.
    public var licenseGatePresentation: LicenseGatePresentation {
        get {
            defaults.string(forKey: Keys.licenseGatePresentation)
                .flatMap(LicenseGatePresentation.init(rawValue:)) ?? .auto
        }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Keys.licenseGatePresentation) }
    }

    /// Dev builds only: the Settings › General › Developer "Licence server"
    /// popup, read by ``licenseServerURL`` only when this is a dev build.
    /// Changing it clears the stored verdict (``licenseStatus``,
    /// ``licenseReason``, ``licenseMaxMajor``, ``companionToken``,
    /// ``trialExpiresAt``), ``hasHeldPaidLicense`` and ``hasChosenOneSpeaker``, because a verdict from
    /// one server says nothing about another; the key and the trial start are kept, so the next check
    /// asks the new server about the same key.
    public var licenseServerChoice: LicenseServerChoice {
        get {
            defaults.string(forKey: Keys.licenseServerChoice)
                .flatMap(LicenseServerChoice.init(rawValue:)) ?? .buildDefault
        }
        nonmutating set {
            let changed = newValue != licenseServerChoice
            defaults.set(newValue.rawValue, forKey: Keys.licenseServerChoice)
            guard changed else { return }
            licenseStatus = nil
            licenseReason = nil
            licenseMaxMajor = nil
            companionToken = nil
            trialExpiresAt = nil
            hasHeldPaidLicense = false
            hasChosenOneSpeaker = false
        }
    }

    /// The feed Sparkle's delegate returns on a dev build pointed at a chosen
    /// server: that server's `appcast.xml`. `nil` keeps the baked `SUFeedURL`.
    public var licenseServerChoiceAppcastURL: URL? {
        guard devBuild, licenseServerChoice != .buildDefault else { return nil }
        return licenseServerChoice.url?.appending(path: "appcast.xml")
    }

    /// Whether this process is a dev build: the shipping id plus a suffix
    /// (`.dev`, `.staging`, a fresh handover id). The shipping app and the
    /// test runner never match.
    public static var isDevBuild: Bool { isDevBundleID(Bundle.main.bundleIdentifier) }

    static func isDevBundleID(_ id: String?) -> Bool {
        id?.hasPrefix("com.audiout.Audiout.") ?? false
    }

    /// What decided a ``resolvedAllowRemoteControlWithSource(explicit:environment:settings:)``
    /// call — carried alongside the resolved value so a caller that needs to
    /// EXPLAIN itself (the Settings › General checkbox, FIX-C) can tell "this is
    /// the user's own setting" apart from "an override forced this value for the
    /// launch, the setting can't take effect until it's gone." Without this, the
    /// General pane rendered the raw persisted bool while the server actually
    /// ran on the resolved one — a checkbox that could show OFF while a LAN
    /// server was running, and silently do nothing when unchecked.
    public enum RemoteControlResolution: Equatable, Sendable {
        /// The persisted ``allowRemoteControl`` setting decided — nothing
        /// overrode it, so writing the setting takes effect immediately.
        case setting(Bool)
        /// An explicit argument or the `AUDIOUT_COMPANION` env var forced
        /// this value for the current process launch. The persisted setting
        /// still exists underneath but cannot change what's running.
        case forced(Bool)
        /// This build does not carry the companion at all
        /// (``remoteAppIsOffered`` is `false`). Distinct from `.setting(false)`
        /// and `.forced(false)` because those two are a feature turned off,
        /// which a UI shows as a switch the user may turn back on, and this
        /// one is a feature that is not here: no server runs, and
        /// ``remoteAppIsVisible(settings:environment:isDevBuild:offered:)``
        /// hides every surface naming the phone app.
        case unoffered

        /// The resolved value, regardless of what decided it.
        public var value: Bool {
            switch self {
            case .setting(let value), .forced(let value): return value
            case .unoffered: return false
            }
        }

        /// Whether an override is in force — the setting can't be changed
        /// through the normal write path while this is `true`.
        public var isForced: Bool {
            if case .forced = self { return true }
            return false
        }

        /// Whether the companion is missing from this build entirely. A caller
        /// deciding whether to MOUNT a companion surface asks
        /// ``remoteAppIsVisible(settings:environment:isDevBuild:offered:)``
        /// instead, which is false here too.
        public var isUnoffered: Bool { self == .unoffered }
    }

    /// Resolve whether the companion server should run, in priority order: an
    /// explicit argument → the `AUDIOUT_COMPANION` env var (`1`/`0` or
    /// `on`/`off`, case-insensitive) → ``remoteAppIsOffered`` → the persisted
    /// ``allowRemoteControl`` setting — same priority
    /// ``resolvedAllowRemoteControl(explicit:environment:offered:settings:)``
    /// uses, but returned alongside ``RemoteControlResolution`` so a UI can
    /// render the override honestly instead of just reading the raw setting.
    ///
    /// The two overrides sit ABOVE `offered` on purpose: `AUDIOUT_COMPANION`
    /// forces the companion on or off for one launch whatever the build
    /// offers.
    ///
    /// This is an explicit knob, never a silent fallback (mirrors
    /// `BackendKind.resolved`'s policy, OutputBackend.swift): an unrecognized
    /// env value is treated as absent — it falls back to the setting and
    /// prints one warning to stderr rather than silently guessing which way
    /// to go.
    ///
    /// - Parameter offered: whether this build carries the companion at all.
    ///   Injectable so a test pins it instead of inheriting the value worked
    ///   out from this process's bundle id, the way `SetupModel` takes
    ///   `remoteAppAvailable`.
    public static func resolvedAllowRemoteControlWithSource(
        explicit: Bool? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        offered: Bool = remoteAppIsOffered,
        settings: AppSettings
    ) -> RemoteControlResolution {
        if let explicit { return .forced(explicit) }

        guard let raw = environment[allowRemoteControlEnvironmentVariableName] else {
            return offered ? .setting(settings.allowRemoteControl) : .unoffered
        }
        switch raw.lowercased() {
        case "1", "on":  return .forced(true)
        case "0", "off": return .forced(false)
        default:
            FileHandle.standardError.write(
                Data("warning: unrecognized \(allowRemoteControlEnvironmentVariableName) value \"\(raw)\" — falling back to the setting\n".utf8)
            )
            return offered ? .setting(settings.allowRemoteControl) : .unoffered
        }
    }

    /// Convenience over ``resolvedAllowRemoteControlWithSource(explicit:environment:offered:settings:)``
    /// for callers that only need the resolved value (`AppDelegate`, which
    /// only starts/stops the server and never has to explain the source).
    public static func resolvedAllowRemoteControl(
        explicit: Bool? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        offered: Bool = remoteAppIsOffered,
        settings: AppSettings
    ) -> Bool {
        resolvedAllowRemoteControlWithSource(explicit: explicit, environment: environment,
                                             offered: offered, settings: settings).value
    }

    /// Whether this Mac's sync trim has an ENTRY at all — the honest answer to
    /// "tuned or never tuned?", which the value alone cannot give: a Mac
    /// deliberately trimmed to exactly 0 ms IS tuned and must not read "Not
    /// set". The local twin of ``BTOutputControlling/btHasSyncTrim(forDevice:)``.
    public var isSyncOffsetSet: Bool {
        defaults.object(forKey: Keys.syncOffsetMs) != nil
    }

    /// Delete the stored sync offset, returning this Mac to never-tuned
    /// (roadmap 056: the drawer's "Reset alignment"). Removing the key rather
    /// than writing 0 is what ``isSyncOffsetSet`` reads, so a stored 0 would
    /// leave the row reading "0 ms" instead of "Not set".
    public func clearSyncOffset() {
        defaults.removeObject(forKey: Keys.syncOffsetMs)
    }

    /// Whether the one-surface panel is PINNED (an ordinary movable window)
    /// rather than the transient menu-bar bubble. Written by the surface's Pin
    /// button, restored when the surface is constructed — the manner survives
    /// relaunch, matching the pinned window's own frame autosave. Defaults to
    /// `false` (unset): a fresh install gets the transient bubble.
    public var surfacePinned: Bool {
        get { defaults.bool(forKey: Keys.surfacePinned) }
        nonmutating set { defaults.set(newValue, forKey: Keys.surfacePinned) }
    }

    /// Whether the Equalizer card's "Advanced" ten-band fold is expanded. One
    /// global switch — every host's editor shares it, so opening it in one
    /// place opens it everywhere — remembered across launches. Read by
    /// ``EQEditorView`` at init and written on every toggle. Defaults to
    /// `false` (unset): a fresh install shows the fold collapsed.
    public var eqAdvancedExpanded: Bool {
        get { defaults.bool(forKey: Keys.eqAdvancedExpanded) }
        nonmutating set { defaults.set(newValue, forKey: Keys.eqAdvancedExpanded) }
    }

    /// Whether the Mixer's first-run membership hint has been dismissed. Set
    /// the first time the user toggles a speaker's membership in the Mixer;
    /// the hint shows on every Mixer open while this is `false`.
    public var mixerMembershipHintDismissed: Bool {
        get { defaults.bool(forKey: Keys.mixerMembershipHintDismissed) }
        nonmutating set { defaults.set(newValue, forKey: Keys.mixerMembershipHintDismissed) }
    }

    /// Whether the Scenes sidebar's suggested scenes are hidden. Set by the
    /// "Hide" button on the sidebar's "Suggested scenes" header; the block
    /// shows while this is `false` and there are fewer than 2 scenes.
    public var scenesSuggestionsHidden: Bool {
        get { defaults.bool(forKey: Keys.scenesSuggestionsHidden) }
        nonmutating set { defaults.set(newValue, forKey: Keys.scenesSuggestionsHidden) }
    }

    /// The purchase licence key, entered once from the receipt (Settings ›
    /// General, roadmap 054). `nil` when unset — Audiout is fully functional
    /// without one (the Ardour model: the binary is what's sold, never a
    /// software lock — GPL forbids one). Setting `nil` removes the stored value
    /// (unless the secret store refuses the delete, which leaves its copy for
    /// a later read) AND clears ``licenseStatus``: a verdict about a key the
    /// user has deleted is not a verdict about anything. It clears the trial
    /// fields for the same reason — a trial IS a licence key, so a deleted key
    /// leaves no trial behind to be on day 9 of.
    public var licenseKey: String? {
        get { readSecret(Keys.licenseKey) }
        nonmutating set {
            writeSecret(newValue, for: Keys.licenseKey)
            if newValue == nil {
                licenseStatus = nil
                licenseReason = nil
                companionToken = nil
                clearTrial()
            }
        }
    }

    /// Whether a licence key is stored, counting one the secret store would
    /// not hand over (a locked login keychain) when a verdict is on record,
    /// since only a stored key ever gets one: that Mac keeps its verdict
    /// instead of reading as unregistered. A refused read with no verdict and
    /// no `defaults` copy counts as no key.
    public var hasLicenseKey: Bool {
        let read = readSecretNotingRefusal(Keys.licenseKey)
        return (read.refused && licenseStatus != nil) || !(read.value ?? "").isEmpty
    }

    /// What the server last said about ``licenseKey`` (``LicenseValidator``).
    /// `nil` means never verified — no key, or no answer has ever arrived. The
    /// check is SOFT, so a value here only ever chooses what the UI says; it
    /// gates nothing.
    public var licenseStatus: LicenseStatus? {
        get { defaults.string(forKey: Keys.licenseStatus).flatMap(LicenseStatus.init(rawValue:)) }
        nonmutating set { defaults.set(newValue?.rawValue, forKey: Keys.licenseStatus) }
    }

    /// Whether this install should be treated as unregistered: no key at all,
    /// or a key the server declined (`unknown`/`invalid`/`revoked`). A stored
    /// key with NO verdict yet is **not** unregistered — the check is soft, so
    /// an unanswered question gets the benefit of the doubt.
    ///
    /// Deliberately says nothing about whether this build even has a license
    /// server: callers compose it with `licenseServerURL != nil` themselves,
    /// because a build run from source hides the whole surface rather than
    /// calling anyone unregistered.
    public var licenseUnregistered: Bool {
        if !hasLicenseKey { return true }
        switch licenseStatus {
        case .unknown, .invalid, .revoked: return true
        case .active, nil: return false
        }
    }

    /// The highest major version the stored key covers, as the server reported
    /// it. `nil` when absent (and for a stored 0, which no real answer uses).
    public var licenseMaxMajor: Int? {
        get {
            let stored = defaults.integer(forKey: Keys.licenseMaxMajor)
            return stored == 0 ? nil : stored
        }
        nonmutating set { defaults.set(newValue, forKey: Keys.licenseMaxMajor) }
    }

    /// Why the server gave the verdict it gave, in the server's own words —
    /// `nil` unless the answer carried one. `trial_expired` is the only value
    /// the server sends today, and it is what separates a trial that ran out
    /// from a key that was refunded: both come back `revoked`, and the
    /// popover's standing note (`PopoverController.unregisteredNote`) and
    /// `LicenseCopy.statusLine` have different words for them. Read through
    /// ``TrialClock/hasEnded(settings:now:)``: this is the server's half of
    /// that question, ``trialExpiresAt`` the local half, and a Mac whose
    /// stored dates are gone has only this one. Written on every verified
    /// answer, so an answer with no reason clears the one before it.
    public var licenseReason: String? {
        get { defaults.string(forKey: Keys.licenseReason) }
        nonmutating set { defaults.set(newValue, forKey: Keys.licenseReason) }
    }

    /// Whether this Mac has ever held a paid licence. Set by
    /// ``LicenseValidator`` on an active answer that is not a trial, and by
    /// ``TrialRegistrar`` on the server's paid refusal. Never cleared by
    /// removing the key or the trial; cleared only by a dev build's
    /// ``licenseServerChoice`` switch. Read by ``TrialClock/start(settings:now:)``
    /// and the licence gate, so such a Mac never starts a free trial.
    public var hasHeldPaidLicense: Bool {
        get { defaults.bool(forKey: Keys.licenseHasHeldPaid) }
        nonmutating set { defaults.set(newValue, forKey: Keys.licenseHasHeldPaid) }
    }

    /// Whether the user tapped "Continue on one speaker" on the licence gate,
    /// the choice a Mac that has held a paid licence gets instead of a trial.
    /// Once set, ``LicenseGate/shouldPresent(settings:presentation:)`` stops
    /// showing the gate at launch and the Mac runs limited to one speaker.
    /// Cleared, like ``hasHeldPaidLicense``, only by a dev build's
    /// ``licenseServerChoice`` switch.
    public var hasChosenOneSpeaker: Bool {
        get { defaults.bool(forKey: Keys.licenseHasChosenOneSpeaker) }
        nonmutating set { defaults.set(newValue, forKey: Keys.licenseHasChosenOneSpeaker) }
    }

    /// The licence server's signed proof for the companion server to hand
    /// approved iPhones, in their `welcome` and pushed live when it changes,
    /// so the iOS app can unlock offline. Written by ``LicenseValidator``, put
    /// back by ``CompanionLicenseActivation`` when a phone's key is refused,
    /// and cleared alongside ``licenseKey``/``licenseStatus`` and on a
    /// licence-server switch. ``LicenseProofRefresher`` reads its expiry,
    /// unsigned. `nil` when never issued.
    public var companionToken: String? {
        get { readSecret(Keys.companionToken) }
        nonmutating set { writeSecret(newValue, for: Keys.companionToken) }
    }

    /// The last valid `app-config.json` body from the website, byte for byte.
    /// Written only by ``RemoteAppConfigFetcher``.
    public var remoteConfigData: Data? {
        get { defaults.data(forKey: Keys.remoteConfigData) }
        nonmutating set { defaults.set(newValue, forKey: Keys.remoteConfigData) }
    }

    /// When ``remoteConfigData`` was fetched. `nil` when never fetched.
    public var remoteConfigFetchedAt: Date? {
        get { defaults.object(forKey: Keys.remoteConfigFetchedAt) as? Date }
        nonmutating set { defaults.set(newValue, forKey: Keys.remoteConfigFetchedAt) }
    }

    /// The two trial dates are stored as ISO 8601 text. No other setting here
    /// keeps a date, so this sets the convention rather than following one:
    /// the licence server sends these same two values as ISO 8601 strings, and
    /// text stays readable under `defaults read` where a stored `Date` is an
    /// opaque blob. Fractional seconds are on so a `Date` round-trips exactly.
    private static let trialDateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    /// A whole-second twin of ``trialDateFormatter``. `ISO8601DateFormatter`
    /// matches its options exactly, so one formatter reads one spelling.
    private static let wholeSecondDateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    /// Reads a timestamp the licence server sent, with or without the
    /// fractional seconds. Both spellings are ordinary ISO 8601 and the server
    /// is free to send either; a date this refused would read to the caller as
    /// "this key has no expiry", which is a wrong answer rather than a missing
    /// one. Only the server's text goes through here — this type's own storage
    /// is always written by ``trialDateFormatter`` and reads back with it.
    static func date(fromServerText text: String) -> Date? {
        trialDateFormatter.date(from: text) ?? wholeSecondDateFormatter.date(from: text)
    }

    /// The other direction, for the one request that sends a date to the
    /// licence server (``TrialRegistrar``). Same formatter the trial dates are
    /// stored with, so the text the server reads is the text on disk — a second
    /// spelling of a timestamp here is how the two ends start disagreeing.
    static func serverText(from date: Date) -> String {
        trialDateFormatter.string(from: date)
    }

    /// When this Mac's 14-day trial began, or `nil` if it never started one.
    /// Written by ``TrialClock`` — locally at the start, then replaced by the
    /// licence server's own record once the trial registers.
    public var trialStartedAt: Date? {
        get { defaults.string(forKey: Keys.trialStartedAt).flatMap(Self.trialDateFormatter.date(from:)) }
        nonmutating set {
            defaults.set(newValue.map(Self.trialDateFormatter.string(from:)), forKey: Keys.trialStartedAt)
        }
    }

    /// When the trial ends. Set once when the trial starts and moved only by
    /// the licence server's own record; nothing else may extend it. A verified
    /// answer that carries no expiry clears it, which is how a trial that has
    /// been bought stops reading as one.
    public var trialExpiresAt: Date? {
        get { defaults.string(forKey: Keys.trialExpiresAt).flatMap(Self.trialDateFormatter.date(from:)) }
        nonmutating set {
            defaults.set(newValue.map(Self.trialDateFormatter.string(from:)), forKey: Keys.trialExpiresAt)
        }
    }

    /// The key the licence server issued for this Mac's trial, recorded by
    /// ``TrialClock/apply(settings:startedAt:expiresAt:key:)`` beside the
    /// copy it stores as ``licenseKey``. ``TrialClock/holdsKey(settings:now:)``
    /// compares the two, so a key typed over the trial's is never mistaken
    /// for it. `nil` for a trial that never registered, one started on a
    /// build that did not record it, and a Mac with no trial.
    public var trialKey: String? {
        get { defaults.string(forKey: Keys.trialKey) }
        nonmutating set { defaults.set(newValue, forKey: Keys.trialKey) }
    }

    /// Stores ``trialKey`` back as ``licenseKey``, or removes the stored key
    /// when the trial was never given one, and touches nothing else. Setting
    /// ``licenseKey`` to `nil` would clear the trial with it; this is for
    /// taking a key the server says does not exist back off a trial
    /// (``LicenseValidator``), where the trial must stay exactly as it was.
    func restoreTrialKey() {
        writeSecret(trialKey, for: Keys.licenseKey)
    }

    /// Whether the licence server has answered about this trial. `false` is
    /// ordinary, not a failure: a trial may start with no network at all and
    /// registers on the first connection.
    public var trialRegistered: Bool {
        get { defaults.bool(forKey: Keys.trialRegistered) }
        nonmutating set { defaults.set(newValue, forKey: Keys.trialRegistered) }
    }

    /// Set once the "three days left" trial banner has been shown, so it is
    /// shown once and never again.
    public var trialBannerThreeDaysShown: Bool {
        get { defaults.bool(forKey: Keys.trialBannerThreeDaysShown) }
        nonmutating set { defaults.set(newValue, forKey: Keys.trialBannerThreeDaysShown) }
    }

    /// Set once the last-day trial banner has been shown. Same one-shot rule as
    /// ``trialBannerThreeDaysShown``.
    public var trialBannerLastDayShown: Bool {
        get { defaults.bool(forKey: Keys.trialBannerLastDayShown) }
        nonmutating set { defaults.set(newValue, forKey: Keys.trialBannerLastDayShown) }
    }

    /// Forgets every trial field. Called only from ``licenseKey``'s setter, so
    /// the trial and the key it issued are removed together.
    private func clearTrial() {
        defaults.removeObject(forKey: Keys.trialStartedAt)
        defaults.removeObject(forKey: Keys.trialExpiresAt)
        defaults.removeObject(forKey: Keys.trialRegistered)
        defaults.removeObject(forKey: Keys.trialBannerThreeDaysShown)
        defaults.removeObject(forKey: Keys.trialBannerLastDayShown)
        defaults.removeObject(forKey: Keys.trialKey)
    }

    /// The license server this build talks to, from the bundle's
    /// `AudioutLicenseServerURL` (written by `scripts/make-app.sh` from
    /// `AUDIOUT_LICENSE_URL`). **A build run from source has none** — so it
    /// does no validation, no check-in and shows no buy prompt. That is the
    /// free build, and the absence is the whole switch. The initializer's
    /// override wins when non-nil, for tests. A dev build's
    /// ``licenseServerChoice`` wins over both when it names a server.
    public var licenseServerURL: URL? {
        if devBuild, let chosen = licenseServerChoice.url { return chosen }
        return licenseServerURLOverride ?? Self.bundleURL(forInfoDictionaryKey: "AudioutLicenseServerURL")
    }

    /// Where "Buy Audiout" sends the user, from the bundle's
    /// `AudioutBuyURL` (written by `scripts/make-app.sh` from
    /// `AUDIOUT_BUY_URL`). `nil` in a build that carries no such key, which
    /// is what hides every buy affordance — the Settings button and the
    /// Mixer note's action alike read this one value.
    ///
    /// While a trial is running, and after it has ended, it carries
    /// `?t=<trial key>`, which is what lets the checkout mark that trial
    /// converted and activate this Mac without anyone pasting a key. It is added
    /// HERE, not at the places that open the page, so no call site can forget
    /// it. Two cases deliberately get the plain page: a trial that has not
    /// registered yet holds no key, and an invented `t` would name nothing; and
    /// a converted trial (state `.none`) holds a paid key, not a trial id.
    ///
    /// Every Buy link also carries `?s=mac-app`, the website's source tag
    /// (`src/AGENTS.md` "Attribution rides the URL" in the site repo), so the
    /// site's analytics and the Paddle sale itself say the buyer came from
    /// the app rather than from a page on the site.
    public var buyURL: URL? {
        guard let page = buyPageURL,
              var components = URLComponents(url: page, resolvingAgainstBaseURL: false)
        else { return buyPageURL }
        var items = (components.queryItems ?? []) + [URLQueryItem(name: "s", value: Self.buySourceTag)]
        if TrialClock.holdsKey(settings: self), let key = licenseKey, !key.isEmpty {
            items.append(URLQueryItem(name: "t", value: key))
        }
        components.queryItems = items
        return components.url ?? page
    }

    /// The website's "Resend my key" page: the Buy page's site with the path
    /// `/resend`, tagged `?s=mac-app` like the Buy link. Nil when there is no
    /// Buy page (a build from source).
    public var resendURL: URL? {
        guard let page = buyPageURL,
              var components = URLComponents(url: page, resolvingAgainstBaseURL: false)
        else { return nil }
        components.path = "/resend"
        components.queryItems = [URLQueryItem(name: "s", value: Self.buySourceTag)]
        components.fragment = nil
        return components.url
    }

    /// The `s` value on every Buy link. Must match the site's tag shape,
    /// `^[a-z0-9-]{1,32}$`, or the site ignores it.
    public static let buySourceTag = "mac-app"

    /// The purchase page as configured, before the trial id is added.
    private var buyPageURL: URL? {
        buyURLOverride ?? Self.bundleURL(forInfoDictionaryKey: "AudioutBuyURL")
    }

    /// **https only.** Requests to the license server carry the license key, so
    /// a plain-http endpoint would put it on the wire in the clear; a non-https
    /// value is treated as absent, which degrades to the free build's behavior
    /// rather than to an insecure one. The initializer's
    /// `licenseServerURL`/`buyURL` overrides deliberately bypass this — they
    /// are a test seam, not a shipped input.
    private static func bundleURL(forInfoDictionaryKey key: String) -> URL? {
        (Bundle.main.object(forInfoDictionaryKey: key) as? String)
            .flatMap(URL.init(string:))
            .flatMap { $0.scheme == "https" ? $0 : nil }
    }

    /// A stable per-install identifier for licence check-ins — lazily created
    /// on first read and persisted immediately, so every later read (including
    /// from a fresh `AppSettings` instance over the same store) returns the
    /// same value for the life of this install.
    public var installID: String {
        if let existing = defaults.string(forKey: Keys.licenseInstallID) {
            return existing
        }
        let generated = UUID().uuidString
        defaults.set(generated, forKey: Keys.licenseInstallID)
        return generated
    }

    /// The join id the Mac sends each phone in its `welcome`, generated once
    /// and kept for the life of the install.
    ///
    /// Deliberately its OWN random value rather than ``installID``. That one
    /// is the analytics identity — PostHog's distinct id — and reusing it here
    /// would put the Mac's analytics identity on the wire to every phone that
    /// connects, where a phone could attach it to events of its own. This is a
    /// join key and nothing more: no Apple ID, no name, no hardware serial.
    public var companionServerID: String {
        if let existing = defaults.string(forKey: Keys.companionServerID) {
            return existing
        }
        let generated = UUID().uuidString
        defaults.set(generated, forKey: Keys.companionServerID)
        return generated
    }

    /// The user's stored ANSWER to the usage-analytics ask (PRODUCT.md Data
    /// Collection stream 1). Only meaningful once ``telemetryAsked`` is true —
    /// before that it is an unset `false`, not a decline. Never read this to
    /// decide whether to send: ``telemetryEnabled`` is what gates sending.
    public var telemetryOptIn: Bool {
        get { defaults.bool(forKey: Keys.telemetryOptIn) }
        nonmutating set { defaults.set(newValue, forKey: Keys.telemetryOptIn) }
    }

    /// Whether the one-time ask has been answered — never re-prompt.
    /// Defaults to `false` (unset): a fresh install hasn't been asked yet.
    public var telemetryAsked: Bool {
        get { defaults.bool(forKey: Keys.telemetryAsked) }
        nonmutating set { defaults.set(newValue, forKey: Keys.telemetryAsked) }
    }

    /// What consent defaults to while the ask is still unanswered: ON for an
    /// install with no key yet (first launch, licence gate showing,
    /// unregistered trial) and for any install carrying a trial expiry (an
    /// active trial, or one that expired without converting); OFF for a stored
    /// key with no trial expiry, which is a paid install — those are asked
    /// before anything is collected.
    public var telemetryDefaultOn: Bool {
        !hasLicenseKey || trialExpiresAt != nil
    }

    /// Whether usage analytics may be sent right now. The user's own answer
    /// always wins once they have given one; before that, ``telemetryDefaultOn``
    /// decides.
    public var telemetryEnabled: Bool {
        telemetryAsked ? telemetryOptIn : telemetryDefaultOn
    }

    /// Whether the one-time ask shown to a trial user who has just converted to
    /// a paid key has already been presented. Set at presentation, not at
    /// answer, so a dismissed alert is never re-raised. Defaults to `false`.
    public var telemetryConversionAskShown: Bool {
        get { defaults.bool(forKey: Keys.telemetryConversionAskShown) }
        nonmutating set { defaults.set(newValue, forKey: Keys.telemetryConversionAskShown) }
    }

    /// Whether the one-time thank-you card after a trial converts has been
    /// seen. Written when the card is closed or the popover closes with it
    /// showing. Defaults to `false`.
    public var licenseThankYouShown: Bool {
        get { defaults.bool(forKey: Keys.licenseThankYouShown) }
        nonmutating set { defaults.set(newValue, forKey: Keys.licenseThankYouShown) }
    }

    /// The distinct local days audio reached a speaker after the trial ended.
    /// Defaults to 0.
    public var trialEndedStreamingDays: Int {
        get { defaults.integer(forKey: Keys.trialEndedStreamingDays) }
        nonmutating set { defaults.set(newValue, forKey: Keys.trialEndedStreamingDays) }
    }

    /// How many times the popover closed with the expired-trial survey invite
    /// up and neither button clicked. Defaults to 0.
    public var expiredTrialUnansweredLooks: Int {
        get { defaults.integer(forKey: Keys.expiredTrialUnansweredLooks) }
        nonmutating set { defaults.set(newValue, forKey: Keys.expiredTrialUnansweredLooks) }
    }

    /// Whether the expired-trial survey invite was answered, declined, or
    /// closed unanswered on its last allowed open; never shown again.
    /// Defaults to `false`.
    public var expiredTrialSurveyDone: Bool {
        get { defaults.bool(forKey: Keys.expiredTrialSurveyDone) }
        nonmutating set { defaults.set(newValue, forKey: Keys.expiredTrialSurveyDone) }
    }

    /// The distinct local days audio reached a speaker, counted for the
    /// remote surveys (``RemoteSurvey``). Defaults to 0.
    public var surveyStreamingDays: Int {
        get { defaults.integer(forKey: Keys.surveyStreamingDays) }
        nonmutating set { defaults.set(newValue, forKey: Keys.surveyStreamingDays) }
    }

    /// When a remote-survey check first ran on this install, for installs
    /// with no trial start on record. `nil` until then.
    public var surveyInstallSeenAt: Date? {
        get { defaults.object(forKey: Keys.surveyInstallSeenAt) as? Date }
        nonmutating set { defaults.set(newValue, forKey: Keys.surveyInstallSeenAt) }
    }

    /// Speaker connection failures by local day (`yyyy-MM-dd`), the last 90
    /// days only. Defaults to empty.
    public var surveyFailureDays: [String: Int] {
        get { defaults.object(forKey: Keys.surveyFailureDays) as? [String: Int] ?? [:] }
        nonmutating set { defaults.set(newValue, forKey: Keys.surveyFailureDays) }
    }

    /// The remote surveys (``RemoteSurvey/key``) answered, declined, or closed
    /// unanswered on their last allowed open; never offered again. Defaults
    /// to empty.
    public var surveyHandledKeys: [String] {
        get { defaults.stringArray(forKey: Keys.surveyHandledKeys) ?? [] }
        nonmutating set { defaults.set(newValue, forKey: Keys.surveyHandledKeys) }
    }

    /// How many times the popover closed with a remote survey's invite up and
    /// neither button clicked, by ``RemoteSurvey/key``. Defaults to empty.
    public var surveyUnansweredLooks: [String: Int] {
        get { defaults.object(forKey: Keys.surveyUnansweredLooks) as? [String: Int] ?? [:] }
        nonmutating set { defaults.set(newValue, forKey: Keys.surveyUnansweredLooks) }
    }

    /// When any survey invite was last shown or spent. `nil` until then.
    public var surveyLastActivityAt: Date? {
        get { defaults.object(forKey: Keys.surveyLastActivityAt) as? Date }
        nonmutating set { defaults.set(newValue, forKey: Keys.surveyLastActivityAt) }
    }

    /// Which survey that last activity belonged to, as ``RemoteSurvey/key``
    /// or the expired-trial survey's id. `nil` until then.
    public var surveyLastActivityKey: String? {
        get { defaults.string(forKey: Keys.surveyLastActivityKey) }
        nonmutating set { defaults.set(newValue, forKey: Keys.surveyLastActivityKey) }
    }

    /// The local-calendar day (`yyyy-MM-dd`) the `streaming:daily_active` event
    /// was last spent on. `nil` until the first one fires.
    public var telemetryDailyActiveDay: String? {
        get { defaults.string(forKey: Keys.telemetryDailyActiveDay) }
        nonmutating set { defaults.set(newValue, forKey: Keys.telemetryDailyActiveDay) }
    }

    /// Set by the copy that just moved itself into `/Applications`, read and
    /// cleared by the copy that launches there, so the "moved to Applications"
    /// analytics event is sent from a process where consent can exist.
    /// Defaults to `false`.
    public var installMoveUnreported: Bool {
        get { defaults.bool(forKey: Keys.installMoveUnreported) }
        nonmutating set { defaults.set(newValue, forKey: Keys.installMoveUnreported) }
    }

    /// The licence check-in endpoint (``LicenseCheckIn``). Normally DERIVED —
    /// `v1/checkin` under ``licenseServerURL`` — so a build that carries a
    /// license server checks in and a build run from source, which carries
    /// none, has no endpoint and stays silent. A stored value overrides the
    /// derived one, which is how tests point it somewhere harmless. `nil` when
    /// there is neither.
    ///
    /// The stored value must be **https** for the same reason
    /// ``bundleURL(forInfoDictionaryKey:)`` insists on it — the check-in POSTs
    /// the license key — so a preference-planted `http://` endpoint is ignored
    /// and the derived https URL answers instead.
    public var checkInURL: URL? {
        get {
            defaults.string(forKey: Keys.licenseCheckInURL)
                .flatMap(URL.init(string:))
                .flatMap { $0.scheme == "https" ? $0 : nil }
                ?? licenseServerURL?.appending(path: "v1/checkin")
        }
        nonmutating set { defaults.set(newValue?.absoluteString, forKey: Keys.licenseCheckInURL) }
    }

    /// Whether Audiout may replace the Touch Bar with its own controls while
    /// it is playing to speakers (Settings › General, "Use Audiout's Touch Bar
    /// controls"). ON unless the user turned it off — taking the whole bar is
    /// a big enough intrusion that it needs a visible way out. Only meaningful
    /// on Touch Bar hardware; the Settings row hides itself everywhere else.
    /// Unset resolves to `true` (distinguished from a stored `false` via
    /// `object(forKey:)`, the same discipline the other default-true settings
    /// use).
    public var touchBarControlsEnabled: Bool {
        get {
            guard defaults.object(forKey: Keys.touchBarControls) != nil else { return true }
            return defaults.bool(forKey: Keys.touchBarControls)
        }
        nonmutating set { defaults.set(newValue, forKey: Keys.touchBarControls) }
    }

    /// Which menu bar icon to show (Settings › General, "Menu bar icon").
    /// Defaults to `.audiout` when unset or unrecognised (a value written by a
    /// newer build).
    public var menuBarIconStyle: MenuBarIconStyle {
        get { defaults.string(forKey: Keys.menuBarIconStyle).flatMap(MenuBarIconStyle.init(rawValue:)) ?? .audiout }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Keys.menuBarIconStyle) }
    }
}
