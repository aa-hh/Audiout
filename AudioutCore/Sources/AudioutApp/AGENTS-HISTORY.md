# AGENTS.md history: AudioutCore/Sources/AudioutApp

Archived verbatim from AGENTS.md on 2026-09-02 when that file was trimmed to the root rule (three sections, at most 300 words). Not maintained: symbols named below may no longer exist. Orientation lives in AGENTS.md; grep this file for the long form of a trap, the dated decisions, and the changelog.

---

# AudioutApp

## Purpose

The shipping executable target — a thin AppKit shell that boots the app and
wires the pieces together. It owns no model and no AirPlay logic of its own;
`AppDelegate` resolves a backend, builds the shared `GroupController`, and
hands it to the one surface's screens so they never diverge. For the
package layout, backends, and core types, see
[../../AGENTS.md](../../AGENTS.md).

## Rules

- **One surface, and this target only COMPOSES it.** `AppSurfaceController`
  (AudioutPopoverUI) owns the window, the three screens and the menu-bar
  click policy; `AppDelegate` supplies the two lazy content providers
  (`MixerWindowController`'s content for Groups, a `SettingsRootViewController`
  for Settings) and forwards clicks. **Behavior goes THERE, not here** — this
  target is invisible to the test suite, so anything decided here is untestable
  by construction. That is why `clickAction(setupIsOpen:)` returns a decision
  the delegate merely performs: the four cases are asserted in a library test.
- **Every "open X" affordance leads to a screen, never a window.** The
  right-click menu, ⌘,, the Mixer header's tabs and the post-Setup landing all
  go through the surface. Setup and About are the two windows that survive; if
  you find yourself calling `showWindow()` on anything else, the cutover has
  been undone.
- **A screen the user isn't looking at does no work.** Backend events fan out
  to the Groups content unconditionally, and its own hidden-means-idle gate
  drops the rebuild — driven by `setHostVisible(_:)` off the surface's
  `onVisibleScreenChange`, because that controller no longer has a window whose
  visibility it could read. Never force-build a screen to deliver an event: an
  unbuilt screen is a screen nobody has opened yet.
- **No main menu.** The app is `.accessory` with no `NSMenu` ever assigned —
  no Edit/Window menu to host standard keyboard commands. Any shortcut this
  app needs must be wired explicitly; any action with no keyboard path needs
  a visible on-screen affordance.
- **Backend is chosen once, from the environment.** `makeBackend()` reads
  `AIRPLAY_BACKEND` (default `.native`; the mock is opt-in only, via
  `AIRPLAY_BACKEND=mock`, which also reads `AIRPLAY_MOCK_SCENARIO`).
  Everything downstream holds `OutputBackend`, never a concrete type — run
  offline with `AIRPLAY_BACKEND=mock`.
- **Subscribe before `start()`, and start exactly once.** All backend startup
  goes through `startBackendIfNeeded()`, which attaches
  `subscribeToBackendEvents()` before `backend.start()` (or the initial
  `deviceAdded` burst is silently missed) and guards a `backendStarted` flag so
  it can't double-start.
- **The licence gate precedes EVERYTHING on a purchased build.**
  `LicenseGate.shouldPresent` (Core — the decision is testable, this target is
  not) gates `applicationDidFinishLaunching`'s first-run/backend block behind
  `presentLicenseGate()`; the pass runs `runFirstRunGateAndStartBackend()`
  exactly once, the abort terminates. While the gate is open it owns the
  status-item click, the reopen, and the `audiout://register` deep link.
  `AUDIOUT_LICENSE_GATE` (`force`/`skip`) is the dev knob — dev builds carry no
  licence server, so `force` is the only way to see the window in the dev loop.
- **First-run setup DEFERS the backend (native only).** When
  `SetupModel.shouldPresentOnLaunch(settings:backendKind:)` is true (native
  backend + setup not yet completed), `applicationDidFinishLaunching` presents
  the onboarding window via `presentSetup()` and does NOT start the backend —
  the backend's Bonjour discovery triggers the Local Network prompt, and priming
  means the setup screen explains it first. `startBackendIfNeeded()` runs from
  the window's `onFinished` (Done or ✕). Every non-native backend and every
  later launch starts immediately. "Open Setup…" (Settings ▸ General) calls
  `presentSetup()` again; its `onFinished` is then a guarded no-op.
- **`AIRPLAY_SETUP` overrides the first-run gate (testing knob).**
  `SetupPresentation.resolved` reads it: `skip` never presents (so repeated dev
  launches don't nag — this is the one to set during testing), `force` always
  presents (ignores backend + the completed flag, to iterate on the flow itself),
  unset = the default gate. Sibling of `AIRPLAY_BACKEND`; forward it the same way
  (`launchctl setenv`, or run the bundle binary directly with the var set).
- **`AIRPLAY_PERMISSIONS` simulates the OS permission seams (testing knob).**
  `PermissionMode.resolved` reads it: `granted` / `denied` inject *simulated*
  audio/Local-Network/Accessibility/PTP seams so the whole permission flow runs
  without touching real macOS TCC; unset (or `system`) uses the real production
  probes. `AppDelegate` resolves it ONCE into `permissionProviders` and threads
  the same bundle into both `SetupModel` sites, `registerPTPHelperIfNeeded()`,
  and `MediaKeyController` — so nothing reads a real grant behind the
  simulation's back. WHY: macOS keys every TCC grant to the binary's code
  signature, so an ad-hoc rebuild orphans yesterday's grant and re-onboarding
  churns every build; this knob makes permission LOGIC iterable regardless.
  LIMIT: `granted` makes the flow *believe* capture is on — it does NOT make the
  Core Audio tap deliver real samples; end-to-end audio still needs a genuine
  grant on a stably-signed (Developer ID) build. Sibling of `AIRPLAY_BACKEND`;
  forward it the same way.
- **Permission-dependent live builds need a stable signature.**
  `scripts/make-app.sh` signs with Developer ID when the keychain has one, else
  ad-hoc. Ad-hoc grants re-pin to the binary and are lost on the next rebuild,
  so for repeatable on-device permission testing sign with Developer ID; set
  `CODESIGN_REQUIRE_IDENTITY=1` to turn a missing cert into a hard error instead
  of a silent throwaway ad-hoc build.
- **`AppDelegate` alone enforces "excluded ⇒ un-routable."** Neither
  `ExcludedAppsController` nor `AppRoutingController` prunes the other —
  `pruneRoutesForExcludedApps()` must run on launch and on every
  excluded-apps change, or a route can outlive its app's exclusion.
- **All permission strings must be set with `plutil`, not `PlistBuddy`**, in
  `scripts/make-app.sh`. `PlistBuddy` chokes on the apostrophe in the prose and
  exits 0 anyway, silently shipping a bundle with no rationale. Three keys the
  app needs (each plutil-inserted AND asserted): `NSAudioCaptureUsageDescription`
  (system-audio tap), `NSLocalNetworkUsageDescription` + `NSBonjourServices`
  (`_airplay._tcp`/`_raop._tcp` — must match `NativeDiscovery`, or discovery is
  silently blocked even with the usage string).
- **File ▸ Close (⌘W)**, wired in `installMainMenu`. AppKit does not
  synthesize ⌘W for a `.closable` window unless a main menu carries a File ▸
  Close item, so this is explicit: action `performClose:`, target `nil`, so it
  dispatches down the responder chain to whichever window is key (the surface,
  Setup or About) rather than being hardwired to one.
- **The mid-session permission grant is detected by EVENTS, never a timer.**
  `AppDelegate` owns the one `PermissionStateObserver` (retained for the app's
  lifetime — its `CFNotificationCenter` registration holds an unretained
  back-pointer) and arms it at launch ONLY when the grant isn't already in
  place. It is kicked from five places and polled from none: the Darwin
  notification (inside the observer), launch, `NSWorkspace.didWakeNotification`,
  every routing action, and a menu-bar click. Routing actions must reach
  it through `NativeBackend.onRoutingAction` — the two backend chokepoints — not
  the four `GroupController` call sites, which miss a group activated via
  `activateGroup(id:)` inside `applyRouting()`. Any hook added here MUST be
  non-blocking: both chokepoints run on the main thread, so a synchronous helper
  spawn would put process-spawn latency on every device toggle.
- **Resume scope on a grant is asymmetric, and deliberately so.** At LAUNCH only
  per-app routes resume (`resumeRefusedAppCaptures()`); whole-system
  (`forceCaptureGateReevaluation()`) resumes only once a wake has happened
  (`permissionResumeIncludesWholeSystem`). Auto-streaming a previously-selected
  device at launch would contradict the product decision recorded in
  [../../AGENTS.md](../../AGENTS.md); sleep, by contrast, is a transient dropout
  that keeps the selection intent.
- **No window restoration, secure state opt-in (P3/W7).** A menu-bar app has
  nothing to restore: every window sets `isRestorable = false` (the surface
  panel in `ControlPanelWindowController.makePanel`, Setup in
  `OnboardingWindowController`), and `AppDelegate` implements
  `applicationSupportsSecureRestorableState → true` — the opt-in is free with
  no restorable windows, and it silences the macOS secure-coding warning. Any
  new window must also set `isRestorable = false`.

## Map

| Type | Role |
|---|---|
| `AppDelegate` | Lifecycle owner: activation policy, backend, `GroupController`, the surface + its two screen providers, excluded-apps/routing precedence, and the first-run setup gate (`presentSetup()` / `startBackendIfNeeded()`). |
| `StatusItemController` | The `NSStatusItem`; renders the volume-tracking symbol, forwards clicks. |
| (bootstrap) | `main.swift` — builds and retains `AppDelegate`, calls `NSApplicationMain`. |
| `scripts/make-app.sh` | Wraps the built binary into a signed `.app` with the three TCC/Bonjour Info.plist keys. |

## First-run onboarding (permission priming)

Public-release readiness: before the OS's "record"-framed prompts fire, a
first-run window (`AudioutOnboardingUI`, a standalone movable
`OnboardingWindowController`) explains what the app does and why it needs
**System Audio** (the Core Audio tap), **Local Network** (Bonjour), and
**Remote Control** (Accessibility). The brain is Core's `SetupModel` (AppKit-free,
unit-tested). Each permission reflects its REAL current status, re-checked on
every window focus (`refreshStatuses`), to the degree macOS allows — the three
differ, on purpose:
- **System Audio** is verified for real by `CoreAudioTonePermissionProbe`: it plays
  a brief tone, taps its OWN process, and reads the level (non-zero ⇒ granted,
  zeros ⇒ denied). The tone IS audible (the tap's mute doesn't cover the playback
  path), so the System Audio row's copy WARNS the user a brief tone will play when
  they Allow — a known beep, not a mystery one. Keep the probe + row copy in sync.
  Gated on live TCC verify.
- **Local Network** has no status API (TN3179), so it's inferred FUNCTIONALLY: a
  brief `NWBrowser` that reaches the network ⇒ real `.granted`, else `.requested`.
- **Remote Control** DOES have a real, silent status API (`AXIsProcessTrusted()`),
  so it reports a genuine `.granted`, updated the moment the user toggles it in
  System Settings and returns. Primed AHEAD of the feature that consumes it —
  speaker-side transport controls simulating Mac media keys, not yet merged (the
  branch name once cited here, `claude/speaker-input-responsiveness-b8123f`, does
  NOT hold this work — see `docs/plans/phase-3-findings/branch-inventory.md`).

The window is a NORMAL (not floating, no Dock icon) window — an earlier version
made it `.floating` for recoverability, but that pins it above every other app,
which read as "the setup keeps popping up." Recoverability instead comes from two
places: `OnboardingWindowController` re-fronts itself on
`NSApplication.didBecomeActiveNotification` (e.g. returning from a System Settings
permission change), and `AppDelegate`'s menu-bar click re-fronts it (rather than
opening the surface) whenever `onboardingWindowController` is non-nil. First-run
completion persists in `AppSettings.hasCompletedSetup`.

2026-10-19: the app became a regular app (`.regular`, no `LSUIElement`), so it
has a Dock icon and a menu bar and shows in ⌘-Tab and Force Quit (owner's
call). The "No main menu" rule above is stale: `installMainMenu()` builds the
Audiout, File, Edit and Window menus.

2026-12-14: updates check daily and download in the background
(`SUEnableAutomaticChecks`, `SUAutomaticallyUpdate`, set by `make-app.sh`), so
nobody stays on an old version by never answering Sparkle's permission question
(owner's call). Once a download is ready, `updater(_:willInstallUpdateOnQuit:
immediateInstallationBlock:)` returns true and the app asks "Restart Now /
Later"; Later leaves Sparkle to install at quit and asks again every 24 hours
while the app stays open. Returning true also stops further checks until the
next launch. A copy run from a disk image still cannot update.

2026-12-13: on macOS 27 the darkened menu bar cell comes from the status
item's expanded-interface session (`NSStatusItem.expandedInterfaceDelegate`),
because `button.highlight(_:)` cleared right after the click there. Primary
clicks arrive through the delegate's `statusItem(_:didBegin:)`, not the button
action; on macOS 27 `StatusItemController.buttonClicked` handles secondary
clicks and presses with no mouse behind them (VoiceOver, keyboard navigation). The code sits inside `#if compiler(>=6.4)`, compiled only by Swift
6.4 or later, because Xcode 26's SDK lacks the type.

2026-12-14: macOS 27 drops a session begin while one is already active (probed
by calling the private `_beginExpandedInterfaceSession:` twice: the second
brought no `didBegin`), so a click on the item with the panel open began
nothing and the panel stayed open, and a session left behind a closed panel
swallowed every click. `StatusItemController.primaryMouseClick` now toggles
for any primary click no session callback handled, and `syncSession` is the
one place the session is cancelled, never inside `didBegin`. A `didEnd` from
the app's own cancel no longer closes the panel. Decision-log lines
`status_click`, `status_session_began` and `status_session_ended` (category
`surface`) record each step; which of the session and the button action
arrives first for one click is still unmeasured.
