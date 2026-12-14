// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
import AppKit
@testable import AudioutCore
@testable import AudioutOnboardingUI
@testable import AudioutPopoverUI
@testable import AudioutSettingsUI
@testable import AudioutSharedUI
@testable import AudioutWindowUI

/// Structural + lifecycle coverage for the one-surface host (U3,
/// PLAN-ONE-SURFACE-032; header reworked to a native window toolbar by the
/// live-review D1): screen switching (lazy build, `setContent` routing,
/// per-screen sizes), the Mixer's `surfaceDidShow`/`surfaceDidHide` lifecycle,
/// pin persistence, toolbar state sync, ⌘1–⌘4, and the toolbar chrome
/// inset. Headless: nothing here ever orders a window on screen
/// (`HeadlessRuntime` gates the shell's presentation calls), so every
/// assertion reads window/controller STATE, never visibility.
@MainActor
@Suite final class AppSurfaceControllerTests: IsolatedSuite {

    /// A stub content pane with a known published size, for the Settings
    /// root's per-tab sizing (mirrors how the real panes publish
    /// `preferredContentSize` at the fixed form width).
    private func makePane(height: CGFloat) -> NSViewController {
        let vc = NSViewController()
        let view = NSView()
        view.translatesAutoresizingMaskIntoConstraints = false
        let body = NSView()
        body.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(body)
        NSLayoutConstraint.activate([
            body.topAnchor.constraint(equalTo: view.topAnchor),
            body.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            body.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            body.heightAnchor.constraint(equalToConstant: height),
            body.widthAnchor.constraint(equalToConstant: SettingsForm.contentWidth),
        ])
        vc.view = view
        vc.preferredContentSize = NSSize(width: SettingsForm.contentWidth, height: height)
        return vc
    }

    private func makeSettingsRoot() -> SettingsRootViewController {
        SettingsRootViewController(sections: [
            .init(title: "General", symbolName: "gearshape", viewController: makePane(height: 200)),
            .init(title: "Appearance", symbolName: "paintpalette", viewController: makePane(height: 300)),
            .init(title: "Audio", symbolName: "speaker.wave.2", viewController: makePane(height: 420)),
        ])
    }

    /// The surface under test plus spy state. The popover controller is real
    /// (its panel IS the Mixer screen); Scenes content is a plain stub — the
    /// provider seam is exactly what the app fills with
    /// `MixerWindowController.scenesContentController`.
    private func makeSurface(
        settings: AppSettings? = nil
    ) -> (surface: AppSurfaceController, popover: PopoverController,
          groupsBuilds: () -> Int, settingsBuilds: () -> Int) {
        let popover = PopoverController(
            appRouting: AppRoutingController(store: AppRouteStore(directory: scratchDir),
                                             loadPersisted: false),
            runningAppsProvider: { [] })
        var groupsBuilds = 0
        var settingsBuilds = 0
        let surface = AppSurfaceController(
            popoverController: popover,
            settings: settings ?? AppSettings(defaults: isolatedDefaults),
            groupsContent: {
                groupsBuilds += 1
                let vc = NSViewController()
                vc.view = NSView(frame: NSRect(x: 0, y: 0, width: SurfaceLayout.width, height: 464))
                return vc
            },
            speakersContent: { NSViewController() },
            settingsContent: { [self] in
                settingsBuilds += 1
                return makeSettingsRoot()
            },
            frameAutosaveName: NSWindow.FrameAutosaveName(uniqueName("SurfaceTests")))
        return (surface, popover, { groupsBuilds }, { settingsBuilds })
    }

    // MARK: Screen switching — lazy build + setContent routing

    @Test func startsOnMixerAndHostsThePanelThroughSetContent() throws {
        let (surface, popover, groupsBuilds, settingsBuilds) = makeSurface()
        #expect(surface.selectedScreen == .mixer)
        #expect(surface.test_mixerPanel == nil, "nothing is built before the first show")

        surface.show(anchorRect: NSRect(x: 900, y: 1000, width: 30, height: 24))

        let panel = try #require(surface.test_mixerPanel, "showing claims the Mixer panel")
        #expect(surface.test_hostedContentViewController === panel,
                "the panel is mounted via the shell's setContent (R3)")
        #expect(groupsBuilds() == 0, "Groups is not built until first selected")
        #expect(settingsBuilds() == 0, "Settings is not built until first selected")
        _ = popover
    }

    /// Red if `invalidateSettingsScreen()` stopped making the next Settings
    /// mount build afresh (a pane shown or hidden by `app-config.json` would
    /// keep its launch-time list), or swapped out the Settings screen the
    /// user is looking at.
    @Test func anInvalidatedSettingsScreenIsRebuiltOnItsNextMountOnly() throws {
        let (surface, _, _, settingsBuilds) = makeSurface()
        surface.show(anchorRect: nil)
        surface.select(.settings)
        let first = try #require(surface.test_settingsScreen)

        surface.invalidateSettingsScreen()
        #expect(surface.test_hostedContentViewController === first, "the screen on show stays")

        surface.select(.mixer)
        surface.select(.settings)
        #expect(settingsBuilds() == 2)
        #expect(surface.test_hostedContentViewController !== first)

        surface.select(.mixer)
        surface.select(.settings)
        #expect(settingsBuilds() == 2, "one invalidation, one rebuild")
    }

    @Test func selectingScreensBuildsEachExactlyOnceAndRoutesThroughSetContent() throws {
        let (surface, _, groupsBuilds, settingsBuilds) = makeSurface()
        surface.show(anchorRect: nil)

        surface.select(.groups)
        let groupsScreen = try #require(surface.test_groupsScreen)
        #expect(surface.selectedScreen == .groups)
        #expect(surface.test_hostedContentViewController === groupsScreen)
        #expect(groupsBuilds() == 1)

        surface.select(.speakers)
        let speakersScreen = try #require(surface.test_speakersScreen)
        #expect(surface.selectedScreen == .speakers)
        #expect(surface.test_hostedContentViewController === speakersScreen)

        surface.select(.settings)
        let settingsScreen = try #require(surface.test_settingsScreen)
        #expect(surface.test_hostedContentViewController === settingsScreen)
        #expect(settingsBuilds() == 1)

        surface.select(.groups)
        surface.select(.speakers)
        #expect(surface.test_speakersScreen === speakersScreen, "revisiting reuses the built screen")
        surface.select(.settings)
        #expect(groupsBuilds() == 1, "revisiting reuses the built screen")
        #expect(settingsBuilds() == 1, "revisiting reuses the built screen")

        surface.select(.mixer)
        #expect(surface.test_hostedContentViewController === surface.test_mixerPanel)
    }

    /// One frame for the whole session, so a drag affordance would only ever
    /// fight it: the resize bit is flipped OFF once at construction and no
    /// screen and no manner profile flips it back.
    @Test func noScreenIsEverUserResizable() throws {
        let (surface, _, _, _) = makeSurface()
        surface.show(anchorRect: nil)
        #expect(!surface.shell.isUserResizable, "the Mixer wears the fixed frame")

        surface.select(.groups)
        #expect(!surface.shell.isUserResizable, "Groups has no drag memory any more")

        surface.select(.settings)
        #expect(!surface.shell.isUserResizable)

        surface.select(.mixer)
        #expect(!surface.shell.isUserResizable)

        // Pinning is a manner change, not a resize.
        surface.setPinned(true)
        #expect(!surface.shell.isUserResizable)
        surface.select(.groups)
        #expect(!surface.shell.isUserResizable, "Groups is not resizable pinned either")
    }

    @Test func selectingTheCurrentScreenIsANoOp() {
        let (surface, popover, _, _) = makeSurface()
        surface.show(anchorRect: nil)
        let rebuilds = popover.test_rebuildCount
        surface.select(.mixer)
        #expect(popover.test_rebuildCount == rebuilds, "re-selecting Mixer must not re-open/rebuild")
    }

    @Test func reShowingAnAlreadyShownSurfaceOnlyFrontsIt() {
        // The pinned always-front click (and a repeat menu-bar click) reach
        // `show` while the surface is already up. That is the SAME open
        // session: no second surfaceDidShow, and no re-run of the open
        // ritual — rebuildForOpen would discard the user's mid-open collapse
        // toggles.
        let (surface, popover, _, _) = makeSurface()
        var meteringStates: [Bool] = []
        popover.onMeteringActiveChange = { meteringStates.append($0) }

        surface.show(anchorRect: nil)
        let rebuilds = popover.test_rebuildCount
        surface.show(anchorRect: nil)

        #expect(popover.test_rebuildCount == rebuilds, "no open ritual on a re-front")
        #expect(meteringStates == [true], "no duplicate surfaceDidShow")
    }

    // MARK: Per-screen sizes

    /// The whole contract in one test: one frame, measured once at open from
    /// the Mixer, worn unchanged by every screen — same SIZE and same ORIGIN,
    /// because a window that moves under the cursor on a tab click reads as
    /// the surface twitching.
    @Test func oneFrameForEveryScreen() throws {
        let (surface, _, _, _) = makeSurface()
        surface.show(anchorRect: NSRect(x: 900, y: 1000, width: 30, height: 24))
        let window = try #require(surface.shell.window)
        let panel = try #require(surface.test_mixerPanel)
        let frame = window.frame

        let contentHeight = window.contentRect(forFrameRect: frame).height
        #expect(abs(contentHeight - max(600, panel.preferredContentSize.height)) < 0.5,
                "the frame is the Mixer's fit, floored at 600 (got \(contentHeight))")
        #expect(frame.width == SurfaceLayout.width, "the one fixed width")

        surface.select(.groups)
        #expect(window.frame == frame, "Groups wears the same frame, and does not move it")
        surface.select(.settings)
        #expect(window.frame == frame, "so does Settings")
        surface.select(.mixer)
        #expect(window.frame == frame, "and coming back changes nothing")

        surface.togglePin()
        #expect(window.frame.size == frame.size, "a pin flip is a manner change, not a resize")
    }

    /// Settings sections swap content behind fixed glass — the pane host
    /// scrolls, the window does not move.
    @Test func settingsSectionSwitchLeavesTheFrameAlone() throws {
        let (surface, _, _, _) = makeSurface()
        surface.show(anchorRect: nil)
        surface.select(.settings)
        let window = try #require(surface.shell.window)
        let root = try #require(surface.test_settingsRoot)

        let frame = window.frame
        root.selectSection(at: 2)
        #expect(window.frame == frame,
                "the tallest section must not resize the surface")
    }

    /// A fold moves rows INSIDE the frame. The content's published size
    /// changes (that is what a collapse is); the window's frame must not.
    @Test func foldsNeverMoveTheFrame() throws {
        let (surface, popover, _, _) = makeSurface()
        surface.show(anchorRect: nil)
        let window = try #require(surface.shell.window)
        let panel = try #require(surface.test_mixerPanel)

        let frame = window.frame
        let fit = panel.preferredContentSize.height
        _ = popover.test_toggleCard(title: PopoverController.outputDevicesCardTitle)
        #expect(panel.preferredContentSize.height != fit, "the content really moved")
        #expect(window.frame == frame, "…inside the frame, which did not")

        _ = popover.test_toggleCard(title: PopoverController.outputDevicesCardTitle)
        #expect(window.frame == frame, "and un-folding does not move it back")
    }

    /// The floor is a floor, not the size: a Mixer with a real fleet fits
    /// taller than 600, and the frame follows it — up to the screen.
    @Test func theMixerFitRaisesTheHeightAboveTheFloor() throws {
        let backend = MockBackend(fleet: .demoFleet, staggerDiscovery: false,
                                  emitsLevels: false, simulatesDropouts: false)
        backend.start()
        let popover = PopoverController(
            appRouting: AppRoutingController(store: AppRouteStore(directory: scratchDir),
                                             loadPersisted: false),
            runningAppsProvider: { [] })
        popover.test_isShownOverride = true
        popover.update(devices: backend.devices)
        let surface = AppSurfaceController(
            popoverController: popover,
            settings: AppSettings(defaults: isolatedDefaults),
            groupsContent: { NSViewController() },
            speakersContent: { NSViewController() },
            settingsContent: { [self] in makeSettingsRoot() },
            frameAutosaveName: NSWindow.FrameAutosaveName(uniqueName("SurfaceTests")))

        surface.show(anchorRect: nil)
        let window = try #require(surface.shell.window)
        let panel = try #require(surface.test_mixerPanel)

        let contentHeight = window.contentRect(forFrameRect: window.frame).height
        #expect(abs(contentHeight - max(600, panel.preferredContentSize.height)) < 0.5,
                "the fit decides the height once it clears the floor (got \(contentHeight))")
        let visible = try #require(NSScreen.main).visibleFrame.height
        #expect(window.frame.height <= visible - 16,
                "…and the screen caps it (got \(window.frame.height), cap \(visible - 16))")
    }

    // Removing the guarded seed at the end of `AppSurfaceController.mount` leaves the Mixer tab unfocused after a swap with keyboard navigation on; reverting it to `selectNextKeyView(nil)` drops focus into the stub text field with it off, so this test turns red.
    @Test func screenSwapSeedsAFirstResponderForTab() throws {
        let backend = MockBackend(fleet: .demoFleet, staggerDiscovery: false,
                                  emitsLevels: false, simulatesDropouts: false)
        backend.start()
        let popover = PopoverController(
            appRouting: AppRoutingController(store: AppRouteStore(directory: scratchDir),
                                             loadPersisted: false),
            runningAppsProvider: { [] })
        popover.test_isShownOverride = true
        popover.update(devices: backend.devices)
        let field = NSTextField(frame: NSRect(x: 10, y: 10, width: 200, height: 24))
        let surface = AppSurfaceController(
            popoverController: popover,
            settings: AppSettings(defaults: isolatedDefaults),
            groupsContent: {
                let vc = NSViewController()
                vc.view = NSView(frame: NSRect(x: 0, y: 0, width: SurfaceLayout.width, height: 464))
                vc.view.addSubview(field)
                return vc
            },
            speakersContent: { NSViewController() },
            settingsContent: { [self] in makeSettingsRoot() },
            frameAutosaveName: NSWindow.FrameAutosaveName(uniqueName("SurfaceTests")))

        surface.show(anchorRect: nil)
        let window = try #require(surface.shell.window)
        #expect(window.initialFirstResponder === surface.test_toolbarController.test_tabButton(.mixer))
        let mixerTab = surface.test_toolbarController.test_tabButton(.mixer)
        let keyboardNavigation = NSApplication.shared.isFullKeyboardAccessEnabled
        #expect(window.firstResponder === (keyboardNavigation ? mixerTab : window))
        surface.select(.groups)
        #expect(window.firstResponder === (keyboardNavigation ? mixerTab : window))
        #expect((window.firstResponder as? NSTextView)?.delegate !== field, "a swap never drops focus into content")
    }

    // MARK: Mixer show/hide lifecycle (U2 seams)

    @Test func mixerLifecycleDrivesMeteringAndRebuild() {
        let (surface, popover, _, _) = makeSurface()
        var meteringStates: [Bool] = []
        popover.onMeteringActiveChange = { meteringStates.append($0) }

        surface.show(anchorRect: nil)
        #expect(meteringStates == [true], "showing the Mixer turns metering on (surfaceDidShow)")

        let rebuildsBeforeSwitch = popover.test_rebuildCount
        surface.select(.groups)
        #expect(meteringStates == [true, false],
                "leaving the Mixer screen turns metering off (surfaceDidHide)")

        surface.select(.mixer)
        #expect(meteringStates == [true, false, true], "returning turns it back on")
        #expect(popover.test_rebuildCount > rebuildsBeforeSwitch,
                "returning to the Mixer re-runs the open rebuild (hidden means idle)")
    }

    @Test func closingTheSurfaceHidesTheMixerAndReshowingReopensIt() {
        let (surface, popover, _, _) = makeSurface()
        var meteringStates: [Bool] = []
        popover.onMeteringActiveChange = { meteringStates.append($0) }
        var closes = 0
        surface.onClose = { closes += 1 }

        surface.show(anchorRect: nil)
        surface.shell.test_isPanelVisibleOverride = true
        surface.performClose()

        #expect(!surface.isShown)
        #expect(closes == 1, "the real-close path fired onClose")
        #expect(meteringStates == [true, false], "a real close is a Mixer hide")

        surface.show(anchorRect: nil)
        #expect(surface.isShown)
        #expect(meteringStates == [true, false, true], "reshow is a fresh Mixer show")
    }

    /// Escape on the Scenes screen steps back a level when the screen can;
    /// with nothing left to pop, the same press closes the surface. Headless,
    /// a panel closes once per show, so each test closes exactly once.
    @Test func escapeStepsBackOnTheGroupsScreenBeforeItClosesTheSurface() {
        let (surface, _, _, _) = makeSurface()
        var closes = 0
        surface.onClose = { closes += 1 }
        var canStepBack = true
        var asked = 0
        surface.groupsCancelHandler = { asked += 1; return canStepBack }

        surface.show(anchorRect: nil)
        surface.shell.test_isPanelVisibleOverride = true
        surface.select(.groups)
        surface.shell.test_panel?.cancelOperation(nil)
        #expect(asked == 1)
        #expect(closes == 0, "the editor popped; the surface stays open")

        canStepBack = false
        surface.shell.test_panel?.cancelOperation(nil)
        #expect(asked == 2)
        #expect(closes == 1, "with nothing to pop, Escape closes the surface")
    }

    /// Red if Escape with the thank-you card up closed the whole surface: the
    /// customer loses the card and the Mixer in one press, where the first
    /// Escape should take the card only.
    @Test func escapeWithTheThankYouCardUpClosesTheCardNotTheSurface() {
        let (surface, popover, _, _) = makeSurface()
        var closes = 0
        surface.onClose = { closes += 1 }
        var owed = true
        popover.thankYouCardOwedProvider = { owed }
        popover.onThankYouShown = { owed = false }

        surface.show(anchorRect: nil)
        surface.shell.test_isPanelVisibleOverride = true
        #expect(popover.test_noteViewIsThankYouCard, "the owed card is up on open")

        surface.shell.test_panel?.cancelOperation(nil)
        #expect(closes == 0, "the first Escape took the card, not the surface")
        #expect(!popover.test_noteViewIsThankYouCard)
        #expect(!owed, "closing the card records it as seen")

        surface.shell.test_panel?.cancelOperation(nil)
        #expect(closes == 1, "with no card left, Escape closes the surface")
    }

    @Test func escapeOnTheMixerScreenClosesWithoutAskingTheGroupsScreen() {
        let (surface, _, _, _) = makeSurface()
        var closes = 0
        surface.onClose = { closes += 1 }
        var asked = 0
        surface.groupsCancelHandler = { asked += 1; return true }

        surface.show(anchorRect: nil)
        surface.shell.test_isPanelVisibleOverride = true
        surface.shell.test_panel?.cancelOperation(nil)

        #expect(asked == 0, "the Mixer screen has no level to step back from")
        #expect(closes == 1)
    }

    // MARK: Pin — persistence round-trip + chrome inset

    @Test func pinPersistsAndRestores() {
        let settings = AppSettings(defaults: isolatedDefaults)
        let (surface, _, _, _) = makeSurface(settings: settings)
        #expect(!surface.isPinned, "fresh install: transient bubble")

        surface.show(anchorRect: nil)
        surface.togglePin()
        #expect(surface.isPinned)
        #expect(surface.shell.isPinned, "the pin drives U1's manner flip on the shell")
        #expect(settings.surfacePinned, "the choice persisted")

        // A NEW surface over the same settings restores the pinned manner.
        let (restored, _, _, _) = makeSurface(settings: settings)
        #expect(restored.isPinned, "surfacePinned restored at construction")
        #expect(restored.shell.isPinned)

        restored.setPinned(false)
        #expect(!settings.surfacePinned, "unpinning persists too")
    }

    @Test func toolbarChromeInsetSeatsContentBelowTheStripInBothProfiles() throws {
        let (surface, _, _, _) = makeSurface()
        surface.show(anchorRect: nil)
        surface.select(.groups)
        let groupsScreen = try #require(surface.test_groupsScreen)
        let panel = try #require(surface.test_mixerPanel)

        // The toolbar strip overlaps `.fullSizeContentView` content in BOTH
        // manner profiles now — the inset is measured, never zero.
        let unpinnedInset = surface.test_chromeTopInset
        #expect(unpinnedInset > 0, "the unified toolbar strip costs real height unpinned")
        #expect(groupsScreen.test_contentTopInset == unpinnedInset,
                "screens seat below the measured strip")
        #expect(panel.test_contentTopInset == unpinnedInset,
                "the Mixer panel insets its own content")

        surface.togglePin()
        let pinnedInset = surface.test_chromeTopInset
        #expect(pinnedInset > 0, "pinned keeps the one toolbar strip — no separate title bar")
        #expect(groupsScreen.test_contentTopInset == pinnedInset)
        #expect(panel.test_contentTopInset == pinnedInset)
    }

    // MARK: Toolbar header — the one strip, host-synced (D1)

    @Test func toolbarIsAttachedUnifiedWithTitleHidden() throws {
        let (surface, _, _, _) = makeSurface()
        let window = try #require(surface.shell.window)
        #expect(window.toolbar === surface.test_toolbarController.toolbar,
                "the surface's toolbar IS the shell window's toolbar")
        #expect(window.toolbarStyle == .unified)
        #expect(window.titleVisibility == .hidden,
                "no separate title bar ever — the toolbar IS the one header strip")
        #expect(window.titlebarAccessoryViewControllers.isEmpty,
                "one header line only, never a second row")
    }

    /// The surface width is FIXED, so every header item has to fit inside it —
    /// AppKit's answer to a strip that does not fit is to sweep items into the
    /// overflow chevron, and primary navigation cannot live behind one. This is
    /// the guard that says so, and the reason the tabs draw no name: three
    /// translated labels are exactly what would push the strip past this line.
    ///
    /// Measured off the materialized item viewers, since standard toolbar items
    /// expose no view and no fitting width of their own — which is why the
    /// guard lives here with the view-tree walk rather than in
    /// SurfaceToolbarTests. Bounds only: AppKit's rounding grid varies per run.
    @Test func everyHeaderItemFitsTheFixedSurfaceWidth() throws {
        let (surface, _, _, _) = makeSurface()
        surface.show(anchorRect: nil)
        let window = try #require(surface.shell.window)
        window.layoutIfNeeded()
        let themeFrame = try #require(window.contentView?.superview)
        let viewers = allViews(in: themeFrame, namedLike: "NSToolbarItemViewer")
            .map { $0.convert($0.bounds, to: themeFrame) }
            .sorted { $0.minX < $1.minX }
        #expect(viewers.count >= 2,
                "the toolbar materialized at least the tabs' capsule and Pin")
        var used: CGFloat = 0
        for frame in viewers {
            used += frame.width
        }
        #expect(used > 0, "the header has real width to measure")
        let fits = used < SurfaceLayout.width
        #expect(fits, "every header item fits the fixed surface width (used \(used), width \(SurfaceLayout.width))")
    }

    /// The header names the current screen by GROWING that tab, so the
    /// toolbar has to re-place the item around it — a capsule that widened
    /// inside an item AppKit never re-measured would clip the name or overlap
    /// Pin. Measured on the real materialized item viewers, and re-measured
    /// under every selection, with the fixed-width guard above re-run each
    /// time so the expanded strip is held to the same line as the collapsed
    /// one.
    @Test func theToolbarRePlacesTheTabsItemAsTheOpenNameChangesItsWidth() throws {
        let (surface, _, _, _) = makeSurface()
        surface.show(anchorRect: nil)
        let window = try #require(surface.shell.window)
        let themeFrame = try #require(window.contentView?.superview)
        let toolbar = surface.test_toolbarController

        func viewerWidths() -> [CGFloat] {
            window.layoutIfNeeded()
            return allViews(in: themeFrame, namedLike: "NSToolbarItemViewer")
                .map { $0.convert($0.bounds, to: themeFrame) }
                .sorted { $0.minX < $1.minX }
                .map(\.width)
        }

        var slack: [CGFloat] = []
        for screen in SurfaceScreen.allCases {
            surface.select(screen)
            FoldAnimator.shared.test_settleNow()
            let widths = viewerWidths()
            let capsuleWidth = try #require(toolbar.test_capsuleFittingWidth)
            let viewer = try #require(widths.first)
            #expect(viewer >= capsuleWidth,
                    Comment(rawValue: "with \(screen.label) open the tabs' item viewer is \(viewer) pt around a capsule asking for \(capsuleWidth)"))
            // The DELTA, not the width: AppKit pads its own item viewer around
            // a custom view, and its rounding grid varies per run, so the
            // number that carries information is that the padding is the same
            // under every selection — the viewer followed the capsule out
            // rather than staying at some size of its own.
            slack.append(viewer - capsuleWidth)
            #expect(capsuleWidth > SurfaceToolbarSeat.capsuleSize.width,
                    Comment(rawValue: "and the capsule really did grow past its all-collapsed width"))
            #expect(widths.reduce(0, +) < SurfaceLayout.width,
                    Comment(rawValue: "the expanded strip still fits the fixed surface — \(widths.reduce(0, +)) against \(SurfaceLayout.width)"))
        }
        let spread = (slack.max() ?? 0) - (slack.min() ?? 0)
        #expect(spread <= 1,
                Comment(rawValue: "the viewer sits the same distance around the capsule whichever name is open — \(slack)"))
    }

    @Test func toolbarTracksSelectionAndPin() {
        let (surface, _, _, _) = makeSurface()
        surface.show(anchorRect: nil)
        surface.select(.groups)
        surface.select(.settings)
        #expect(surface.test_toolbarController.selectedScreen == .settings,
                "the toolbar shows the selected tab")

        surface.select(.groups)
        #expect(surface.test_toolbarController.selectedScreen == .groups,
                "a switch between built screens re-syncs the toolbar")

        surface.togglePin()
        #expect(surface.test_toolbarController.isPinned, "the toolbar shows the pinned state")
    }

    @Test func toolbarTabTapSwitchesTheScreen() {
        let (surface, _, _, _) = makeSurface()
        surface.show(anchorRect: nil)

        surface.test_toolbarController.test_selectTab(.groups)

        #expect(surface.selectedScreen == .groups, "a toolbar tab IS the screen switch")
        #expect(surface.test_hostedContentViewController === surface.test_groupsScreen)
    }

    @Test func toolbarPinTapTogglesTheSurfacePin() {
        let (surface, _, _, _) = makeSurface()
        surface.show(anchorRect: nil)

        surface.test_toolbarController.test_tapPin()
        #expect(surface.isPinned, "the toolbar Pin item drives the surface's pin flip")
        surface.test_toolbarController.test_tapPin()
        #expect(!surface.isPinned)
    }

    /// ⌘1–⌘4 moved from the retired header buttons' key equivalents to the
    /// shell panel's pre-dispatch seam (a toolbar item group carries none).
    @Test func commandNumberShortcutsSelectScreensThroughTheShellSeam() throws {
        let (surface, _, _, _) = makeSurface()
        surface.show(anchorRect: nil)
        let handler = try #require(surface.shell.keyEquivalentHandler,
                                   "the surface installs the shortcut handler")

        func keyEvent(_ character: String, command: Bool) -> NSEvent? {
            NSEvent.keyEvent(with: .keyDown, location: .zero,
                             modifierFlags: command ? [.command] : [],
                             timestamp: 0, windowNumber: 0, context: nil,
                             characters: character, charactersIgnoringModifiers: character,
                             isARepeat: false, keyCode: 0)
        }

        let cmd2 = try #require(keyEvent("2", command: true))
        #expect(handler(cmd2), "⌘2 is consumed")
        #expect(surface.selectedScreen == .groups)

        let cmd3 = try #require(keyEvent("3", command: true))
        #expect(handler(cmd3), "⌘3 is consumed")
        #expect(surface.selectedScreen == .speakers)

        let cmd4 = try #require(keyEvent("4", command: true))
        #expect(handler(cmd4), "⌘4 is consumed")
        #expect(surface.selectedScreen == .settings)

        let cmd1 = try #require(keyEvent("1", command: true))
        #expect(handler(cmd1), "⌘1 is consumed")
        #expect(surface.selectedScreen == .mixer)

        let bare2 = try #require(keyEvent("2", command: false))
        #expect(!handler(bare2), "an un-modified key falls through to stock dispatch")
        #expect(surface.selectedScreen == .mixer)
    }

    // MARK: Menu-bar click policy — all four cases (U4)

    /// The resign-key notification AppKit delivers when the user clicks
    /// somewhere else in this app — including on the status item. Driven
    /// directly because `swift test` can never make a window key on screen
    /// (same seam `ControlPanelWindowControllerTests` uses).
    private func resignKey(_ surface: AppSurfaceController) {
        surface.shell.test_appIsActiveOverride = true
        surface.shell.test_hasAttachedSheetOverride = false
        surface.shell.windowDidResignKey(
            Notification(name: NSWindow.didResignKeyNotification, object: surface.shell.window))
        // The dismissal decides a runloop pass later; headless, nothing turns.
        surface.shell.test_settleResignDismissal()
    }

    /// (a) Setup owns the click outright: no surface action of any kind, so a
    /// menu-bar click can never bury the window the user is being asked to
    /// finish.
    @Test func setupOpenTakesTheClickAndLeavesTheSurfaceAlone() {
        let (surface, _, _, _) = makeSurface()

        let action = surface.clickAction(setupIsOpen: true)
        surface.perform(action, anchorRect: nil)

        #expect(action == .refrontSetup)
        #expect(!surface.isShown, "the surface must not open behind Setup")
        #expect(surface.test_mixerPanel == nil, "nor build anything")
    }

    /// (b) Unpinned is a toggle — the transient bubble's whole contract.
    @Test func unpinnedClickTogglesTheSurface() {
        let (surface, _, _, _) = makeSurface()
        surface.shell.test_isPanelVisibleOverride = false

        let opening = surface.clickAction(setupIsOpen: false)
        surface.perform(opening, anchorRect: nil)
        #expect(opening == .show)
        #expect(surface.isShown)

        surface.shell.test_isPanelVisibleOverride = true
        var closes = 0
        surface.onClose = { closes += 1 }
        let closing = surface.clickAction(setupIsOpen: false)
        surface.perform(closing, anchorRect: nil)

        #expect(closing == .dismiss)
        #expect(closes == 1, "a toggle-close goes through the real close path")
        #expect(!surface.isShown)
    }

    /// Only an unpinned `.show` keeps the menu-bar item darkened (the macOS 27
    /// expanded-interface session stays open for it alone).
    // Turns red if `opensUnpinnedPanel` answers true for a pinned surface or for any action other than `.show`.
    @Test func onlyAnUnpinnedShowOpensTheUnpinnedPanel() {
        let (surface, _, _, _) = makeSurface()
        surface.show(anchorRect: nil)

        #expect(surface.opensUnpinnedPanel(.show))
        let others: [AppSurfaceController.ClickAction] = [.front, .dismiss, .ignore, .refrontSetup]
        for action in others {
            #expect(!surface.opensUnpinnedPanel(action), "\(action) never opens the unpinned panel")
        }

        surface.test_toolbarController.test_tapPin()
        #expect(surface.isPinned)
        #expect(!surface.opensUnpinnedPanel(.show), "a pinned surface is an ordinary window")
    }

    /// (b) A panel AppKit counts visible but the user cannot see — left on
    /// another Space after a Space switch (the app deactivates but the panel
    /// does not tuck away), or fully occluded — must be RE-SHOWN by a click,
    /// never toggled shut. Dismissing it is the click that "does nothing":
    /// live probe trace 2026-09-05, where every failed click was a `.dismiss`
    /// of an off-Space panel and only the follow-up `.show` produced it.
    @Test func aClickOnAPanelTheUserCannotSeeReshowsItInsteadOfDismissing() {
        let (surface, _, _, _) = makeSurface()
        surface.show(anchorRect: nil)
        surface.shell.test_isPanelVisibleOverride = true
        surface.shell.test_isPanelSeenByUserOverride = false

        let action = surface.clickAction(setupIsOpen: false)
        #expect(action == .show, "an unseen panel is re-shown, never toggled shut")

        // Seen again (same Space, unoccluded): the ordinary toggle returns.
        surface.shell.test_isPanelSeenByUserOverride = true
        #expect(surface.clickAction(setupIsOpen: false) == .dismiss)
    }

    /// (b, R1) The status click IS the click that made the unpinned surface
    /// resign key, and AppKit delivers that resign — and the close it causes —
    /// BEFORE the button's action runs. Without the guard the handler sees a
    /// closed surface, concludes "it wasn't open", and reopens it: the surface
    /// could never be dismissed from the menu bar, it would just flicker.
    @Test func theClickThatDismissedTheSurfaceDoesNotReopenIt() {
        let (surface, _, _, _) = makeSurface()
        surface.show(anchorRect: nil)
        surface.shell.test_isPanelVisibleOverride = true

        resignKey(surface)
        #expect(!surface.isShown, "the resign closed it")
        // What the app really sees a moment later, when the button action runs.
        surface.shell.test_isPanelVisibleOverride = false

        let sameClick = surface.clickAction(setupIsOpen: false)
        surface.perform(sameClick, anchorRect: nil)
        #expect(sameClick == .ignore)
        #expect(!surface.isShown, "the dismissing click must not bounce it back open")

        // The stamp is consumed, so the NEXT click is an ordinary open — the
        // guard swallows exactly one click, never two.
        let nextClick = surface.clickAction(setupIsOpen: false)
        surface.perform(nextClick, anchorRect: nil)
        #expect(nextClick == .show)
        #expect(surface.isShown)
    }

    /// (c) Pinned + open (visible, or sitting behind another app) fronts the
    /// window. Never a toggle: a pinned window is an ordinary window, and a
    /// click that closed it would make "pinned" mean nothing.
    @Test func pinnedClickFrontsAnOpenWindowInsteadOfTogglingIt() {
        let (surface, popover, _, _) = makeSurface()
        surface.show(anchorRect: nil)
        surface.togglePin()
        surface.shell.test_isPanelVisibleOverride = true
        var closes = 0
        surface.onClose = { closes += 1 }
        let rebuilds = popover.test_rebuildCount

        let action = surface.clickAction(setupIsOpen: false)
        surface.perform(action, anchorRect: nil)

        #expect(action == .front)
        #expect(closes == 0, "a pinned window is never toggled shut from the menu bar")
        #expect(surface.isShown)
        #expect(popover.test_rebuildCount == rebuilds,
                "fronting an open surface is the same session — no open ritual")
    }

    /// (d) Closing a pinned window does NOT unpin it: the next click reopens
    /// it, still pinned, at the frame it remembers.
    @Test func pinnedClickReopensAClosedWindowStillPinned() {
        let (surface, _, _, _) = makeSurface()
        surface.show(anchorRect: nil)
        surface.togglePin()
        surface.shell.test_isPanelVisibleOverride = true
        surface.performClose()
        surface.shell.test_isPanelVisibleOverride = false
        #expect(!surface.isShown)
        #expect(surface.isPinned, "closing is not unpinning")

        let action = surface.clickAction(setupIsOpen: false)
        surface.perform(action, anchorRect: nil)

        #expect(action == .show)
        #expect(surface.isShown, "the pinned surface came back")
        #expect(surface.isPinned)
    }

    /// A pinned window never self-dismisses on resign, so no stamp can be
    /// standing when its click arrives — but a stamp left over from an earlier
    /// unpinned spell must not swallow a pinned click either.
    @Test func aLeftoverDismissalNeverSwallowsAPinnedClick() {
        let (surface, _, _, _) = makeSurface()
        surface.show(anchorRect: nil)
        surface.shell.test_isPanelVisibleOverride = true
        resignKey(surface)                        // stamps a dismissal, unpinned
        surface.setPinned(true)
        surface.shell.test_isPanelVisibleOverride = false

        #expect(surface.clickAction(setupIsOpen: false) == .show,
                "pinned reads its own state, never a stale unpinned dismissal")
    }

    /// (R7) A sheet-bearing unpinned surface (e.g. the New Group sheet) must
    /// not be handed `.dismiss`: `performClose` refuses on a window with an
    /// attached sheet and AppKit beeps, while the sheet survives untouched
    /// anyway — a beep with no effect. The click should front the window
    /// instead, bringing the sheet to the user.
    @Test func sheetBearingSurfaceFrontsInsteadOfDismissing() {
        let (surface, _, _, _) = makeSurface()
        surface.show(anchorRect: nil)
        surface.shell.test_isPanelVisibleOverride = true
        surface.shell.test_hasAttachedSheetOverride = true
        var closes = 0
        surface.onClose = { closes += 1 }

        let action = surface.clickAction(setupIsOpen: false)
        surface.perform(action, anchorRect: nil)

        #expect(action == .front, "not .dismiss — that would beep and leave the sheet stranded")
        #expect(closes == 0, "the sheet-bearing surface is never closed by this click")
        #expect(surface.isShown)
    }

    /// The same sheet guard applies before a click even reaches the
    /// pinned/unpinned split — a sheet on a currently-closed (pinned, reopening)
    /// surface still just shows, never dismisses (there's nothing to dismiss).
    @Test func sheetBearingClosedSurfaceStillShows() {
        let (surface, _, _, _) = makeSurface()
        surface.shell.test_isPanelVisibleOverride = false
        surface.shell.test_hasAttachedSheetOverride = true

        #expect(surface.clickAction(setupIsOpen: false) == .show)
    }

    /// Every other case here stubs the Scenes screen, and a real
    /// `NSSplitViewController` is exactly what breaks differently: mounted
    /// before its view is laid out it collapses to a near-zero intrinsic size,
    /// and its own minimums fight a host that asks for less. So this mounts the
    /// REAL content the app hands over and checks the geometry survives.
    @Test func theRealGroupsSplitViewMountsAtItsDesignedSize() throws {
        let backend = MockBackend(fleet: .demoFleet, staggerDiscovery: false,
                                  emitsLevels: false, simulatesDropouts: false)
        let groups = MixerWindowController(
            groupController: GroupController(backend: backend,
                                             store: GroupStore(directory: scratchDir),
                                             loadPersisted: false),
            settings: AppSettings(defaults: isolatedDefaults))
        let popover = PopoverController(
            appRouting: AppRoutingController(store: AppRouteStore(directory: scratchDir),
                                             loadPersisted: false),
            runningAppsProvider: { [] })
        let surface = AppSurfaceController(
            popoverController: popover,
            settings: AppSettings(defaults: isolatedDefaults),
            groupsContent: { groups.scenesContentController },
            speakersContent: { groups.speakersContentController },
            settingsContent: { [self] in makeSettingsRoot() },
            frameAutosaveName: NSWindow.FrameAutosaveName(uniqueName("SurfaceTests")))

        surface.show(anchorRect: nil)
        let window = try #require(surface.shell.window)
        let frameBefore = window.frame
        surface.select(.groups)

        #expect(window.frame == frameBefore,
                "the real split view mounts INTO the session frame: it neither snaps the window to a 500×500 fallback nor widens it to its own minimum")
        let screen = try #require(surface.test_groupsScreen)
        screen.view.layoutSubtreeIfNeeded()
        #expect(screen.content.view.frame.height > 0,
                "the hosted split view has real height (it is laid out, not collapsed)")
    }

    /// The one header must be a FIXED landmark: the tab strip sits at the
    /// window's leading edge on every screen. The regression this pins (live
    /// build, 2026-08-22) was AppKit's, not ours — a split view item with
    /// `.sidebar` BEHAVIOR anywhere in the window makes the toolbar reserve its
    /// whole leading region for that sidebar, so every toolbar item starts at
    /// the content pane's edge instead of the window's while that screen is
    /// mounted. Hence the behavior assertions: they are what the live bug
    /// actually turned on, and no headless measurement can stand in for them —
    /// a window that never orders on screen skips the reservation pass, so the
    /// geometry below stayed green through a build that shifted ~210pt in front
    /// of the owner. Both must hold. Measured on the REAL content; a stub
    /// screen has no sidebar to trigger any of it. Measured off the leading
    /// tab's own view, which the controller hands over — the tabs are
    /// separate items now, so there is no group picker to find by class name.
    @Test func theTabStripNeverMovesAcrossScreens() throws {
        let backend = MockBackend(fleet: .demoFleet, staggerDiscovery: false,
                                  emitsLevels: false, simulatesDropouts: false)
        let groups = MixerWindowController(
            groupController: GroupController(backend: backend,
                                             store: GroupStore(directory: scratchDir),
                                             loadPersisted: false))
        let popover = PopoverController(
            appRouting: AppRoutingController(store: AppRouteStore(directory: scratchDir),
                                             loadPersisted: false),
            runningAppsProvider: { [] })
        let surface = AppSurfaceController(
            popoverController: popover,
            settings: AppSettings(defaults: isolatedDefaults),
            groupsContent: { groups.scenesContentController },
            speakersContent: { groups.speakersContentController },
            settingsContent: { [self] in makeSettingsRoot() },
            frameAutosaveName: NSWindow.FrameAutosaveName(uniqueName("SurfaceTests")))

        surface.show(anchorRect: nil)
        let window = try #require(surface.shell.window)

        // The tabs are standard bordered items now, so they expose no custom
        // `view`; AppKit wraps each in a private item viewer. Matched by class
        // NAME, the idiom this suite already uses for private AppKit.
        //
        // The LEADING EDGE of the whole strip, not "whichever viewer the tree
        // walk hits first": subview order is not display order, so picking the
        // first match compares different items on different screens and the
        // measurement wanders on its own.
        func tabStripLeadingX() throws -> CGFloat {
            window.layoutIfNeeded()
            let themeFrame = try #require(window.contentView?.superview)
            let viewers = allViews(in: themeFrame, namedLike: "NSToolbarItemViewer")
            #expect(!viewers.isEmpty, "the toolbar materialized item viewers in the chrome")
            return viewers.map { $0.convert($0.bounds, to: themeFrame).minX }.min() ?? 0
        }

        // Mixer twice: the first layout pass of a freshly attached toolbar
        // settles the strip's width, so the SECOND visit is the reference.
        _ = try tabStripLeadingX()
        surface.select(.speakers)
        surface.select(.mixer)
        let onMixer = try tabStripLeadingX()

        surface.select(.speakers)
        #expect(try tabStripLeadingX() == onMixer,
                "the Speakers sidebar must not push the tab strip right")
        surface.select(.settings)
        #expect(try tabStripLeadingX() == onMixer,
                "nor may the Settings sidebar")
        surface.select(.mixer)
        #expect(try tabStripLeadingX() == onMixer, "and it comes back unchanged")

        let speakersSplit = try #require(surface.test_speakersScreen?.content as? NSSplitViewController)
        #expect(speakersSplit.splitViewItems[0].behavior != .sidebar,
                "the Speakers sidebar is a PLAIN split item — `.sidebar` behavior reserves the toolbar's leading region")
        let settingsRoot = try #require(surface.test_settingsRoot)
        #expect(settingsRoot.test_sidebarSplitItem.behavior != .sidebar,
                "and so is the Settings one")
    }

    /// Every view in `root`'s subtree whose class name contains `name`.
    private func allViews(in root: NSView, namedLike name: String) -> [NSView] {
        var found: [NSView] = []
        if String(describing: type(of: root)).contains(name) { found.append(root) }
        for subview in root.subviews { found += allViews(in: subview, namedLike: name) }
        return found
    }

    /// The Speakers screen is a SPLIT: the speaker sidebar on the left, the
    /// content pane on the right. Both halves must be mounted, laid out and
    /// side by side at the surface's real size — a screen showing only
    /// the content has no way to change selection at all.
    // Turns red when the surface is handed the speakers content half alone, or the sidebar split item is dropped.
    @Test func theSpeakersScreenShowsTheSidebarAndTheContentPane() throws {
        let backend = MockBackend(fleet: .demoFleet, staggerDiscovery: false,
                                  emitsLevels: false, simulatesDropouts: false)
        backend.start()
        let groupController = GroupController(backend: backend,
                                              store: GroupStore(directory: scratchDir),
                                              loadPersisted: false)
        // A saved group over a fully-discovered fleet, so the screen mounts a
        // POPULATED content pane — the
        // state the live regression was reported in.
        _ = try groupController.createGroup(name: "Group 1",
                                            memberIDs: ["sonos-move", "office"])
        let groups = MixerWindowController(groupController: groupController,
                                           settings: AppSettings(defaults: isolatedDefaults))
        groups.test_isVisibleOverride = true
        groups.update(devices: backend.devices)
        let popover = PopoverController(
            appRouting: AppRoutingController(store: AppRouteStore(directory: scratchDir),
                                             loadPersisted: false),
            runningAppsProvider: { [] })
        let surface = AppSurfaceController(
            popoverController: popover,
            settings: AppSettings(defaults: isolatedDefaults),
            groupsContent: { groups.scenesContentController },
            speakersContent: { groups.speakersContentController },
            settingsContent: { [self] in makeSettingsRoot() },
            frameAutosaveName: NSWindow.FrameAutosaveName(uniqueName("SurfaceTests")))

        surface.show(anchorRect: nil)
        // Reach Speakers via the Settings screen, so the split is laid out
        // after a swap.
        surface.select(.settings)
        surface.shell.window?.contentView?.layoutSubtreeIfNeeded()
        surface.select(.speakers)
        let screen = try #require(surface.test_speakersScreen)
        screen.view.layoutSubtreeIfNeeded()

        let split = try #require(screen.content as? NSSplitViewController,
                                 "the Speakers screen's content IS the split view controller")
        #expect(split.splitViewItems.count == 2, "sidebar item + content item")
        #expect(split.splitViewItems.first?.isCollapsed == false,
                "the sidebar item is not collapsed")

        let sidebar = groups.test_sidebar.view
        // With nothing selected the content pane is the Speakers page.
        let content = groups.test_speakersPage.view
        #expect(sidebar.isDescendant(of: screen.view),
                "the speaker sidebar is mounted in the Speakers screen")
        #expect(content.isDescendant(of: screen.view),
                "the content pane is mounted beside the sidebar")
        #expect(!sidebar.isHiddenOrHasHiddenAncestor, "and it is not hidden")

        // Compare in ONE coordinate space — the two panes have different
        // superviews, so raw `frame`s are not comparable.
        let sidebarBox = sidebar.convert(sidebar.bounds, to: screen.view)
        let contentBox = content.convert(content.bounds, to: screen.view)
        #expect(sidebarBox.width >= 200 && sidebarBox.height > 0,
                "the sidebar gets its real width, not a zero-width sliver (got \(sidebarBox))")
        #expect(contentBox.width > 0 && contentBox.height > 0,
                "the content pane gets real space (got \(contentBox))")
        #expect(contentBox.minX >= sidebarBox.maxX - 1,
                "the content sits to the RIGHT of the sidebar — a real split, not a stack")
    }

    /// Scenes and Speakers mount independent sidebar splits; ⌘3 reaches Speakers.
    // Removing the Scenes sidebar, allowing it to collapse, or mounting the Speakers split in Scenes turns it red.
    @Test func scenesAndSpeakersMountTheirOwnSidebarSplits() throws {
        let backend = MockBackend(fleet: .demoFleet, staggerDiscovery: false,
                                  emitsLevels: false, simulatesDropouts: false)
        let groups = MixerWindowController(
            groupController: GroupController(backend: backend,
                                             store: GroupStore(directory: scratchDir),
                                             loadPersisted: false),
            settings: AppSettings(defaults: isolatedDefaults))
        let popover = PopoverController(
            appRouting: AppRoutingController(store: AppRouteStore(directory: scratchDir),
                                             loadPersisted: false),
            runningAppsProvider: { [] })
        let surface = AppSurfaceController(
            popoverController: popover,
            settings: AppSettings(defaults: isolatedDefaults),
            groupsContent: { groups.scenesContentController },
            speakersContent: { groups.speakersContentController },
            settingsContent: { [self] in makeSettingsRoot() },
            frameAutosaveName: NSWindow.FrameAutosaveName(uniqueName("SurfaceTests")))
        surface.show(anchorRect: nil)

        let handler = try #require(surface.shell.keyEquivalentHandler)
        let cmd3 = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
            windowNumber: 0, context: nil, characters: "3", charactersIgnoringModifiers: "3",
            isARepeat: false, keyCode: 0))
        #expect(handler(cmd3), "⌘3 is consumed")
        #expect(surface.selectedScreen == .speakers)
        let speakersScreen = try #require(surface.test_speakersScreen)
        #expect(surface.test_hostedContentViewController === speakersScreen)
        #expect(speakersScreen.content is NSSplitViewController,
                "the Speakers tab mounts the sidebar split")

        surface.select(.groups)
        let scenesScreen = try #require(surface.test_groupsScreen)
        #expect(surface.test_hostedContentViewController === scenesScreen)
        #expect(scenesScreen.content === groups.scenesContentController,
                "the Scenes tab mounts its own content")
        #expect(scenesScreen.content !== speakersScreen.content)
        let scenesSplit = try #require(scenesScreen.content as? NSSplitViewController)
        #expect(scenesSplit.splitViewItems.count == 2)
        let sidebar = try #require(scenesSplit.splitViewItems.first)
        #expect(sidebar.viewController === groups.test_scenesSidebar)
        #expect(!sidebar.canCollapse)
        #expect(sidebar.minimumThickness == 210)
        #expect(sidebar.maximumThickness == 210)
        #expect(scenesSplit.splitViewItems.last?.viewController is ContentPaneHostViewController)
    }

    // MARK: Visible-screen publishing (the Groups content's hidden-work gate)

    @Test func visibleScreenIsPublishedOnShowSwitchAndClose() {
        let (surface, _, _, _) = makeSurface()
        var published: [SurfaceScreen?] = []
        surface.onVisibleScreenChange = { published.append($0) }

        surface.show(anchorRect: nil)
        surface.show(anchorRect: nil)          // re-front: same visible screen
        surface.select(.groups)
        surface.select(.groups)                // no-op switch
        surface.shell.test_isPanelVisibleOverride = true
        surface.performClose()

        #expect(published == [.mixer, .groups, nil],
                "one announcement per real change — a re-front or a no-op switch is not one")
    }

    @Test func aScreenSwitchWhileClosedAnnouncesNothing() {
        let (surface, _, _, _) = makeSurface()
        var published: [SurfaceScreen?] = []
        surface.onVisibleScreenChange = { published.append($0) }

        surface.select(.groups)

        #expect(published.isEmpty, "nothing is visible, so nothing became visible")
        #expect(surface.visibleScreen == nil)
    }

    // MARK: The fixed frame's two hard budgets

    /// The Groups editor pane SCROLLS (roadmap 039), so a seven-device fleet
    /// no longer spends the frame's height budget: the pane itself asks for no
    /// more than the frame gives it, and the content that does not fit lives in
    /// the scroll document and scrolls. The floor in
    /// `AppSurfaceController.minimumContentSize` stays where it is — an editor
    /// that overflows is now the scroller's problem, not the frame's.
    @Test func theSevenDeviceEditorScrollsInsideTheMinimumFrame() throws {
        let (surface, groups, groupID) = try makeRealGroupsSurface()
        surface.show(anchorRect: nil)
        surface.select(.groups)
        groups.test_select(.group(id: groupID))
        let screen = try #require(surface.test_groupsScreen)
        screen.view.layoutSubtreeIfNeeded()

        let editor = groups.test_editor.view
        #expect(editor.fittingSize.height <= editor.frame.height,
                Comment(rawValue: "the editor asks for \(editor.fittingSize.height)pt but the "
                        + "fixed frame gives the pane \(editor.frame.height)pt — the scroll "
                        + "view is meant to absorb the overflow, not pass it to the window."))
        #expect(groups.test_editor.test_hasScrollView)
        #expect(groups.test_editor.test_scrollDocumentHeight > 0,
                "the scroll document carries the editor's real content height")
    }

    /// AppKit widens a window to its content's fitting width, and this window
    /// must never widen. Every Groups pane — a group, a device, Main Out —
    /// has to stay inside the frame.
    @Test func noGroupsPaneAsksForMoreThanTheFrameWidth() throws {
        let (surface, groups, groupID) = try makeRealGroupsSurface()
        surface.show(anchorRect: nil)
        surface.select(.groups)
        let screen = try #require(surface.test_groupsScreen)
        let window = try #require(surface.shell.window)

        for selection in [SidebarSelection.group(id: groupID),
                          .device(id: "office"),
                          .mainOut] {
            groups.test_select(selection)
            screen.view.layoutSubtreeIfNeeded()
            #expect(screen.content.view.fittingSize.width <= SurfaceLayout.width,
                    Comment(rawValue: "\(selection) asks for "
                            + "\(screen.content.view.fittingSize.width)pt of width"))
            #expect(window.frame.width == SurfaceLayout.width,
                    Comment(rawValue: "\(selection) widened the window"))
        }
    }

    /// The real Groups content over a discovered fleet with one saved group,
    /// hosted on a surface whose popover has NO devices — so the Mixer's fit
    /// cannot raise the frame above the floor and both budget tests measure
    /// the worst case.
    private func makeRealGroupsSurface() throws
        -> (AppSurfaceController, MixerWindowController, String) {
        let backend = MockBackend(fleet: .demoFleet, staggerDiscovery: false,
                                  emitsLevels: false, simulatesDropouts: false)
        backend.start()
        let groupController = GroupController(backend: backend,
                                              store: GroupStore(directory: scratchDir),
                                              loadPersisted: false)
        let group = try groupController.createGroup(name: "Group 1",
                                                    memberIDs: ["sonos-move", "office"])
        let groups = MixerWindowController(groupController: groupController)
        groups.test_isVisibleOverride = true
        groups.update(devices: backend.devices)
        let popover = PopoverController(
            appRouting: AppRoutingController(store: AppRouteStore(directory: scratchDir),
                                             loadPersisted: false),
            runningAppsProvider: { [] })
        let surface = AppSurfaceController(
            popoverController: popover,
            settings: AppSettings(defaults: isolatedDefaults),
            groupsContent: { groups.scenesContentController },
            speakersContent: { groups.speakersContentController },
            settingsContent: { [self] in makeSettingsRoot() },
            frameAutosaveName: NSWindow.FrameAutosaveName(uniqueName("SurfaceTests")))
        return (surface, groups, group.group.id)
    }

    // MARK: Launch splash

    /// Run `body` as if this were a real (non-headless) launch that has never
    /// shown a splash, and put both process-wide facts back afterwards.
    private func asAFirstRealLaunch(reduceMotion: Bool = false,
                                    _ body: () throws -> Void) rethrows {
        SurfaceSplashView.test_headlessOverride = false
        SurfaceSplashView.test_reduceMotionOverride = reduceMotion
        SurfaceSplashView.test_resetProcessFlag()
        defer {
            SurfaceSplashView.test_headlessOverride = nil
            SurfaceSplashView.test_reduceMotionOverride = nil
            SurfaceSplashView.test_resetProcessFlag()
        }
        try body()
    }

    @Test func theDecisionIsARealRunsFirstOpenAndNothingElse() {
        #expect(SurfaceSplashView.shouldPresent(headless: false, reduceMotion: false,
                                                alreadyShown: false))
        #expect(!SurfaceSplashView.shouldPresent(headless: true, reduceMotion: false,
                                                 alreadyShown: false),
                "a headless run renders the screen it was pointed at, never ornament")
        #expect(!SurfaceSplashView.shouldPresent(headless: false, reduceMotion: true,
                                                 alreadyShown: false),
                "Reduce Motion skips it entirely — it is pure ornament")
        #expect(!SurfaceSplashView.shouldPresent(headless: false, reduceMotion: false,
                                                 alreadyShown: true),
                "once per process, never once per open")
    }

    @Test func theFirstShowRevealsTheBrandMarkOnlyOnceDiscoverySettles() throws {
        try asAFirstRealLaunch {
            let (surface, _, _, _) = makeSurface()
            surface.show(anchorRect: nil)
            // The reveal is DEFERRED: the window is fronted once, already at the
            // settled size, so the centred mark never slides. Nothing on screen
            // yet — just a settle tracker gating the reveal.
            #expect(surface.test_splash == nil,
                    "no splash on screen until discovery settles — the reveal is deferred")
            #expect(surface.test_settleTracker != nil, "a settle tracker gates the first reveal")
            #expect(surface.test_isRevealPending)

            surface.test_settleDiscovery()
            let splash = try #require(surface.test_splash,
                                      "settling reveals the surface with its branded hold")
            #expect(splash.test_isVisible)
            #expect(!surface.test_isRevealPending)
            #expect(splash.superview === surface.shell.window?.contentView,
                    "it covers the mounted screen, not the window chrome")
            // Content is in place and discovery already quiet at reveal, so only
            // the hold gates the cross-fade — "splash solid, then cross-fade onto
            // an already-settled list".
            splash.test_fireHoldTimer()
            #expect(!splash.test_isVisible)
            #expect(splash.superview == nil, "it takes itself off when it leaves")
        }
    }

    /// The reveal is deferred until discovery quiets, and the window is fronted
    /// ONCE at the settled size — the fleet that streams in during the wait is
    /// measured at reveal, never guessed early. Fronting off screen until then
    /// is what keeps the resize (`preferredContentSize` grows a REAL ordered
    /// window on screen — the trap that stayed invisible headless) off the
    /// user's view: while the reveal is pending there is no on-screen window to
    /// slide.
    @Test func theWindowIsFrontedOnceAtTheSettledSizeAfterDiscoverySettles() throws {
        try asAFirstRealLaunch {
            let (surface, popover, _, _) = makeSurface()
            popover.test_isShownOverride = true
            surface.show(anchorRect: nil)
            #expect(surface.test_isRevealPending, "the reveal waits off screen for discovery to settle")

            // Discovery streams a full fleet in during the pre-reveal wait.
            let backend = MockBackend(fleet: .demoFleet, staggerDiscovery: false,
                                      emitsLevels: false, simulatesDropouts: false)
            backend.start()
            popover.update(devices: backend.devices)

            surface.test_settleDiscovery()
            #expect(!surface.test_isRevealPending, "settling fronts the surface")
            let window = try #require(surface.shell.window)
            let settledHeight = window.contentRect(forFrameRect: window.frame).height
            // The full fleet raises the fit well above the 600 floor, and the
            // window opens at exactly that measured size — its first and only
            // on-screen frame.
            #expect(settledHeight > 600.5,
                    "the settled fleet's fit decides the one frame the user sees (got \(settledHeight))")
        }
    }

    @Test func aClickTakesTheSplashAwayAtOnce() throws {
        try asAFirstRealLaunch {
            let (surface, _, _, _) = makeSurface()
            surface.show(anchorRect: nil)
            surface.test_settleDiscovery()
            let splash = try #require(surface.test_splash)
            splash.test_click()
            #expect(!splash.test_isVisible)
        }
    }

    /// Discovery may never quiet — the reveal backstop must still front the
    /// surface (and its branded hold) so the user is never left waiting on a
    /// click that seemed to do nothing.
    @Test func theRevealBackstopFrontsTheSurfaceWithNoSettleSignal() throws {
        try asAFirstRealLaunch {
            let (surface, _, _, _) = makeSurface()
            surface.show(anchorRect: nil)
            #expect(surface.test_splash == nil, "nothing on screen while discovery is still quieting")
            #expect(surface.test_isRevealPending)
            surface.test_fireRevealCeiling()
            let splash = try #require(surface.test_splash,
                                      "the backstop fronts the surface even if discovery never quiets")
            #expect(!surface.test_isRevealPending)
            splash.test_fireHoldTimer()
            #expect(!splash.test_isVisible, "and the hold then cross-fades it away")
        }
    }

    @Test func reduceMotionOpensStraightOntoTheScreen() {
        asAFirstRealLaunch(reduceMotion: true) {
            let (surface, _, _, _) = makeSurface()
            surface.show(anchorRect: nil)
            #expect(surface.test_splash == nil)
            #expect(surface.test_settleTracker == nil,
                    "no splash ⇒ no settle wait; the surface opens immediately on the old timing")
        }
    }

    /// P0-1: the wait used to SWALLOW every further menu-bar click, so a user
    /// who saw nothing happen and clicked again got nothing again, for up to
    /// three seconds. A second click is the user asking for the surface NOW —
    /// it cuts the wait short and fronts at the size measured so far, with the
    /// splash over it.
    @Test func aSecondClickCancelsTheRevealWaitAndFrontsAtOnce() throws {
        try asAFirstRealLaunch {
            let (surface, _, _, _) = makeSurface()
            surface.show(anchorRect: nil)
            #expect(surface.test_isRevealPending, "the first click starts the wait")

            surface.show(anchorRect: nil)
            #expect(!surface.test_isRevealPending, "the second click ends it")
            #expect(surface.test_splash != nil, "and the surface is on screen with its hold")
        }
    }

    /// The backstop is now a bound on how long a click can appear to do
    /// nothing, so it must stay above the settle's own quiet window — a ceiling
    /// at or below it would pre-empt the settled reveal on every warm open.
    @Test func theRevealCeilingStaysAboveTheSettleQuietWindow() {
        #expect(AppSurfaceController.revealCeiling > AppSurfaceController.revealQuietWindow)
        #expect(AppSurfaceController.revealCeiling <= 1.0,
                "a click must not look dead for longer than this")
    }

    // MARK: Occlusion gating (perf P2-12)

    /// A PINNED surface can sit fully covered by another window for days, and
    /// "is it open" was the only question anyone asked — so metering and the
    /// Mixer's monitors ran full tilt against pixels nobody could see. Covering
    /// it now puts the Mixer to sleep; uncovering runs the full open ritual.
    /// The latch is what keeps a stream of occlusion notifications from tearing
    /// the panel down over and over.
    @Test func aCoveredSurfacePutsTheMixerToSleepAndWakesItOnce() {
        let (surface, popover, _, _) = makeSurface()
        var meteringTransitions: [Bool] = []
        popover.onMeteringActiveChange = { meteringTransitions.append($0) }
        surface.show(anchorRect: nil)
        #expect(meteringTransitions == [true], "showing the Mixer turns metering on")

        surface.test_notePixelVisibility(false)
        #expect(surface.test_surfaceCoveredHidden)
        #expect(meteringTransitions == [true, false], "covered ⇒ metering off")

        surface.test_notePixelVisibility(false)
        #expect(meteringTransitions == [true, false], "the latch swallows a repeat")

        let rebuildsBefore = popover.test_rebuildCount
        surface.test_notePixelVisibility(true)
        #expect(!surface.test_surfaceCoveredHidden)
        #expect(meteringTransitions == [true, false, true], "uncovered ⇒ metering back on")
        #expect(popover.test_rebuildCount > rebuildsBefore,
                "waking runs the Mixer open ritual — hidden means stale")

        surface.test_notePixelVisibility(true)
        #expect(meteringTransitions == [true, false, true],
                "and a repeat wake is a no-op too")
    }

    /// A surface that is not on screen has no pixels to lose.
    @Test func occlusionIsIgnoredWhileTheSurfaceIsClosed() {
        let (surface, popover, _, _) = makeSurface()
        var meteringTransitions: [Bool] = []
        popover.onMeteringActiveChange = { meteringTransitions.append($0) }
        surface.test_notePixelVisibility(false)
        #expect(!surface.test_surfaceCoveredHidden)
        #expect(meteringTransitions.isEmpty)
    }

    @Test func aSecondSurfaceInTheSameProcessGetsNoSplash() throws {
        try asAFirstRealLaunch {
            let (first, _, _, _) = makeSurface()
            first.show(anchorRect: nil)
            first.test_settleDiscovery()   // reveal the first open's splash (sets the once-per-process flag)
            #expect(first.test_splash != nil)
            let (second, _, _, _) = makeSurface()
            second.show(anchorRect: nil)
            #expect(second.test_splash == nil)
        }
    }

    // MARK: The wizard's mic-prompt closures reach the shell

    /// Defect this would catch: the surface stops wiring the popover's
    /// mic-prompt closures to its shell, so the fix is silently absent in the
    /// shipping app.
    @Test func theSurfaceWiresThePopoversMicPromptClosuresToItsShell() throws {
        let (surface, popover, _, _) = makeSurface()

        popover.onMicPromptInFlightChanged?(true)
        #expect(surface.shell.test_panel?.hidesOnDeactivate == false)

        popover.onMicPromptInFlightChanged?(false)
        #expect(surface.shell.test_panel?.hidesOnDeactivate == true)

        popover.onMicPromptAnswered?()
        #expect(surface.shell.test_returnToFrontCount == 1)
    }
}

/// The expired-trial survey card over the shell's content view. Nested under
/// `SerializedSharedState` because these tests install the process-global
/// `Analytics` sink (`StructuredEvents`). The card advances synchronously
/// under `HeadlessRuntime`, so nothing here waits.
extension SerializedSharedState {
    @MainActor
    @Suite final class AppSurfaceControllerTests_Survey: IsolatedSuite {

        /// `consent: false` turns usage statistics off before any card opens.
        private func makeSurface(consent: Bool = true) -> (AppSurfaceController, PopoverController) {
            let popover = PopoverController(
                appRouting: AppRoutingController(store: AppRouteStore(directory: scratchDir), loadPersisted: false),
                runningAppsProvider: { [] })
            let settings = AppSettings(defaults: isolatedDefaults, licenseServerURL: Self.server)
            if !consent { settings.telemetryAsked = true }
            let surface = AppSurfaceController(
                popoverController: popover,
                settings: settings,
                groupsContent: {
                    let vc = NSViewController()
                    vc.view = NSView(frame: NSRect(x: 0, y: 0, width: SurfaceLayout.width, height: 464))
                    return vc
                },
                speakersContent: { NSViewController() },
                settingsContent: { SettingsRootViewController(sections: []) },
                frameAutosaveName: NSWindow.FrameAutosaveName(uniqueName("SurveySurfaceTests")))
            surface.show(anchorRect: nil)
            surface.shell.test_isPanelVisibleOverride = true
            return (surface, popover)
        }

        private static let server = URL(string: "https://license.example.com")!
        private static let directTarget = RemoteSurvey.DirectTarget(
            host: URL(string: "https://eu.i.posthog.com")!, token: "phc_test", distinctID: "install-distinct-id",
            appProperties: ["$app_namespace": "com.audiout.Audiout"])

        /// Points the surface's direct `survey sent` at `directTarget` and
        /// returns what it posts.
        private func recordDirectSends(_ surface: AppSurfaceController) -> () -> [URLRequest] {
            var requests: [URLRequest] = []
            surface.surveyDirectTarget = { Self.directTarget }
            surface.surveyDirectSend = { request, done in requests.append(request); done(200) }
            return { requests }
        }

        private func presentCard(_ surface: AppSurfaceController, _ popover: PopoverController) -> TrialSurveyCardView? {
            popover.onSurveyAnswer?(ExpiredTrialSurveyFixture.survey)
            return surface.test_surveyCard
        }

        /// Red if Answer stopped raising the card, or raised it anywhere but
        /// over the shell's content view (a new window or sheet).
        @Test func answeringPutsTheCardOverTheContentView() {
            let (surface, popover) = makeSurface()
            let card = presentCard(surface, popover)
            #expect(card != nil)
            #expect(card?.superview === surface.shell.test_panel?.contentView)
        }

        /// Red if Escape with the card up closed the whole surface, kept the
        /// card, or stopped reporting it as dismissed.
        @Test func escapeWithTheCardUpDismissesTheCardNotTheSurface() {
            let (surface, popover) = makeSurface()
            var closes = 0
            surface.onClose = { closes += 1 }
            _ = presentCard(surface, popover)
            let seen = StructuredEvents.recording { surface.shell.test_panel?.cancelOperation(nil) }
            #expect(closes == 0)
            #expect(surface.test_surveyCard == nil)
            #expect(seen.names() == ["survey dismissed"])
        }

        /// Red if a reason without a follow-up stopped going straight to the
        /// text step, or the progress line stopped counting the skipped step.
        @Test func thePriceGoesStraightToTheTextStep() throws {
            let (surface, popover) = makeSurface()
            let card = try #require(presentCard(surface, popover))
            card.test_pick(try #require(card.test_tileTitles.firstIndex(of: "The price")))
            #expect(card.test_step == .text)
            #expect(card.test_progressFraction == 1)
        }

        /// Red if the multi-select follow-up lost a tick, its answer stopped
        /// reaching PostHog as an array, the reason or the typed text went
        /// missing from `survey sent`, or Done left the card up.
        @Test func aMissingFeatureAnswerIsSentWithItsTicksAndText() throws {
            let (surface, popover) = makeSurface()
            let card = try #require(presentCard(surface, popover))
            let seen = StructuredEvents.recording {
                card.test_pick(card.test_tileTitles.firstIndex(of: "It's missing something I need")!)
                card.test_pick(0)
                card.test_pick(1)
                card.test_continue()
                card.test_textView?.string = "  More inputs  "
                card.test_send()
            }
            #expect(seen.names() == ["survey sent"])
            let props = try #require(seen.all.first?.1)
            #expect((props["$survey_response_q2"] as? [String])?.count == 2)
            #expect(props["$survey_response_q1"] as? String == "It's missing something I need")
            #expect(props["$survey_response_q5"] as? String == "More inputs")
            #expect(card.test_step == .thanks)
            card.test_done()
            #expect(surface.test_surveyCard == nil)
        }

        /// Red if the text step went back to a single-line field (Return
        /// sending instead of starting a line), or Send trimmed inside the answer.
        @Test func aTypedMultiLineAnswerIsSentWithItsNewline() throws {
            let (surface, popover) = makeSurface()
            let card = try #require(presentCard(surface, popover))
            card.test_pick(try #require(card.test_tileTitles.firstIndex(of: "The price")))
            let area = try #require(card.test_textView)
            let seen = StructuredEvents.recording {
                area.insertText("  Line one", replacementRange: area.selectedRange())
                area.insertNewline(nil)
                area.insertText("line two  \n", replacementRange: area.selectedRange())
                #expect(card.test_step == .text)
                card.test_send()
            }
            #expect(seen.names() == ["survey sent"])
            #expect(seen.all.first?.1["$survey_response_q5"] as? String == "Line one\nline two")
        }

        /// Red if the number keys stopped choosing the tile they label.
        @Test func aNumberKeyChoosesItsTile() throws {
            let (surface, popover) = makeSurface()
            let card = try #require(presentCard(surface, popover))
            let titles = card.test_tileTitles
            card.test_pressKey("3")
            #expect(card.answers.reason == titles[2])
        }

        /// Red if switching screens with the card up left it on a content
        /// view that is being replaced, or stopped reporting the dismissal.
        @Test func switchingScreensDismissesTheCard() {
            let (surface, popover) = makeSurface()
            _ = presentCard(surface, popover)
            let seen = StructuredEvents.recording { surface.select(.groups) }
            #expect(seen.names() == ["survey dismissed"])
            #expect(surface.test_surveyCard == nil)
        }

        /// Red if a window covering the Mixer counts as an unanswered close of
        /// the survey invite, or a real close stops counting as one.
        @Test func onlyARealCloseCountsAgainstTheInvite() {
            let (surface, popover) = makeSurface()
            var unanswered = 0
            popover.surveyInviteProvider = { ExpiredTrialSurveyFixture.survey }
            popover.onSurveyInviteUnanswered = { unanswered += 1; return false }
            popover.setUnregisteredNote(.trialEnded)
            popover.test_simulateOpen()
            #expect(popover.test_systemAirPlayNoteText == PopoverController.surveyInviteText)
            for _ in 0..<3 {
                surface.test_notePixelVisibility(false)
                surface.test_notePixelVisibility(true)
            }
            #expect(unanswered == 0)
            surface.performClose()
            #expect(unanswered == 1)
        }

        // MARK: Remote survey card

        private func presentRemoteCard(_ surface: AppSurfaceController,
                                       _ popover: PopoverController) -> SurveyCardView? {
            popover.onRemoteSurveyAnswer?(RemoteSurveyFixture.nps)
            return surface.test_remoteSurveyCard
        }

        /// Answers the fixture's two rating rows with 9 and 4 and skips both
        /// open questions, leaving the card on the email step.
        private func walkToEmail(_ card: SurveyCardView) {
            card.test_pick(9)
            card.test_pick(3)
            card.test_skip()
            card.test_skip()
        }

        /// Red if a rating pick stopped moving on, the rating went to PostHog as
        /// anything but its number as a string, the last question's primary
        /// stopped reading Send, `survey sent` went out more than once, or Done
        /// left the card up.
        @Test func npsSurveyWalksFiveStepsAndSendsOnce() throws {
            let (surface, popover) = makeSurface()
            let card = try #require(presentRemoteCard(surface, popover))
            var requests: [URLRequest] = []
            surface.surveyEmailSend = { request, done in requests.append(request); done(202) }
            let directSends = recordDirectSends(surface)
            let seen = StructuredEvents.recording {
                card.test_pick(9)
                card.test_pick(3)
                #expect(card.test_index == 2)
                #expect(card.test_progressFraction == 3.0 / 5)
                card.test_textView?.string = "Drops"
                card.test_primary()
                card.test_skip()
                #expect(card.test_index == 4)
                #expect(card.test_primaryTitle == "Send")
                card.test_skip()
                card.test_done()
            }
            #expect(seen.names() == ["survey sent"])
            let props = try #require(seen.all.first?.1)
            #expect(props["$survey_response_q1"] as? String == "9")
            #expect(props["$survey_response_q2"] as? String == "4")
            #expect(props["$survey_response_q3"] as? String == "Drops")
            #expect(requests.isEmpty)
            #expect(directSends().isEmpty)
            #expect(surface.test_remoteSurveyCard == nil)
        }

        /// Red if Send with usage statistics off goes through `Analytics`,
        /// posts `survey sent` other than once under the install's distinct id,
        /// or stops posting the email to the licence server.
        @Test func consentOffSendPostsOnceDirect() throws {
            let (surface, popover) = makeSurface(consent: false)
            let card = try #require(presentRemoteCard(surface, popover))
            var emailRequests: [URLRequest] = []
            surface.surveyEmailSend = { request, done in emailRequests.append(request); done(202) }
            let directSends = recordDirectSends(surface)
            let seen = StructuredEvents.recording {
                walkToEmail(card)
                card.test_typeEmail("pat@example.com")
                card.test_primary()
            }
            #expect(seen.names().isEmpty)
            #expect(emailRequests.count == 1)
            let request = try #require(directSends().first)
            #expect(directSends().count == 1)
            let data = try #require(request.httpBody)
            let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(body["event"] as? String == "survey sent")
            #expect(body["distinct_id"] as? String == "install-distinct-id")
            let props = try #require(body["properties"] as? [String: Any])
            #expect(props["$survey_response_q1"] as? String == "9")
        }

        /// Red if closing the card with usage statistics off reports
        /// `survey dismissed`, partly answered or not, by either path.
        @Test func consentOffDismissSendsNothing() throws {
            let (surface, popover) = makeSurface(consent: false)
            let card = try #require(presentRemoteCard(surface, popover))
            let directSends = recordDirectSends(surface)
            let seen = StructuredEvents.recording {
                card.test_pick(9)
                surface.shell.test_panel?.cancelOperation(nil)
            }
            #expect(surface.test_remoteSurveyCard == nil)
            #expect(seen.names().isEmpty)
            #expect(directSends().isEmpty)
        }

        /// Red if the primary button's title goes back to reading "Send" only
        /// on the last question by index: a question whose branching ends the
        /// survey would read "Continue" and then send.
        @Test func primaryReadsSendWhenBranchingEndsTheSurvey() throws {
            let (surface, popover) = makeSurface()
            let questions: [[String: Any]] = [
                ["id": "q1", "type": "open", "question": "A", "branching": ["type": "end"]],
                ["id": "q2", "type": "open", "question": "B"],
            ]
            let survey = try #require(RemoteSurvey.parseAll(RemoteSurveyFixture.payload(
                [RemoteSurveyFixture.json(questions: questions, emailQuestions: [])]),
                now: RemoteSurveyFixture.now).first)
            popover.onRemoteSurveyAnswer?(survey)
            let card = try #require(surface.test_remoteSurveyCard)
            #expect(card.test_index == 0)
            #expect(card.test_primaryTitle == "Send")
        }

        /// Red if a typed address stopped reaching `surveyEmailSend` as one
        /// subscribe request, or reached PostHog as anything but `provided`.
        @Test func emailGoesToTheServerAndNeverToPostHog() throws {
            let (surface, popover) = makeSurface()
            let card = try #require(presentRemoteCard(surface, popover))
            var requests: [URLRequest] = []
            surface.surveyEmailSend = { request, done in requests.append(request); done(202) }
            walkToEmail(card)
            let seen = StructuredEvents.recording {
                card.test_typeEmail("  pat@example.com ")
                card.test_primary()
            }
            #expect(seen.names() == ["survey sent"])
            let props = try #require(seen.all.first?.1)
            #expect(props["$survey_response_q5"] as? String == "provided")
            #expect(!String(describing: props).contains("pat@example.com"))
            #expect(requests.count == 1)
            #expect(requests.first?.url == Self.server.appending(path: "v1/updates/subscribe"))
            let body = try #require(requests.first?.httpBody.flatMap { String(data: $0, encoding: .utf8) })
            #expect(body.contains("pat@example.com"))
        }

        /// Red if Skip on the email step still posted to the licence server or
        /// sent an email response to PostHog.
        @Test func skippedEmailSendsNoRequest() throws {
            let (surface, popover) = makeSurface()
            let card = try #require(presentRemoteCard(surface, popover))
            var requests: [URLRequest] = []
            surface.surveyEmailSend = { request, done in requests.append(request); done(202) }
            let seen = StructuredEvents.recording {
                walkToEmail(card)
                card.test_skip()
            }
            #expect(seen.names() == ["survey sent"])
            #expect(seen.all.first?.1["$survey_response_q5"] == nil)
            #expect(requests.isEmpty)
        }

        /// Red if the email step's Send stopped waiting for a plausible
        /// address: a half-typed one would end the survey.
        @Test func invalidEmailKeepsSendDisabled() throws {
            let (surface, popover) = makeSurface()
            let card = try #require(presentRemoteCard(surface, popover))
            walkToEmail(card)
            card.test_typeEmail("pat@example")
            #expect(!card.test_primaryEnabled)
            let seen = StructuredEvents.recording { card.test_primary() }
            #expect(seen.names().isEmpty)
            #expect(card.test_index == 4)
            card.test_typeEmail("pat@example.com")
            #expect(card.test_primaryEnabled)
        }

        /// Red if the 0–10 row stopped drawing 0 through 10, its 0 key stopped
        /// answering 0, or a 1–5 row took a key outside its own numbers.
        @Test func zeroToTenRowAnswersToItsKeys() throws {
            let (surface, popover) = makeSurface()
            let card = try #require(presentRemoteCard(surface, popover))
            #expect(card.test_ratingValues == Array(0...10))
            card.test_pressKey("0")
            #expect(card.answers[0] == .rating(0))
            #expect(card.test_ratingValues == Array(1...5))
            card.test_pressKey("0")
            #expect(card.test_index == 1)
            card.test_pressKey("5")
            #expect(card.answers[1] == .rating(5))
        }

        /// Red if Back stopped clearing the answer of the step it returns to,
        /// which would send an answer the user went back to change.
        @Test func backClearsBothSteps() throws {
            let (surface, popover) = makeSurface()
            let card = try #require(presentRemoteCard(surface, popover))
            card.test_pick(9)
            card.test_pick(3)
            card.test_back()
            #expect(card.test_index == 1)
            #expect(card.answers == [0: .rating(9)])
            card.test_back()
            #expect(card.test_index == 0)
            #expect(card.answers.isEmpty)
        }

        /// Red if Escape on the remote card closed the surface, kept the card,
        /// or reported the dismissal without the answer already given.
        @Test func escapeReportsAPartialDismissal() throws {
            let (surface, popover) = makeSurface()
            var closes = 0
            surface.onClose = { closes += 1 }
            let card = try #require(presentRemoteCard(surface, popover))
            card.test_pick(9)
            let seen = StructuredEvents.recording { surface.shell.test_panel?.cancelOperation(nil) }
            #expect(closes == 0)
            #expect(surface.test_remoteSurveyCard == nil)
            #expect(seen.names() == ["survey dismissed"])
            let props = try #require(seen.all.first?.1)
            #expect(props["$survey_partially_completed"] as? Bool == true)
            #expect(props["$survey_response_q1"] as? String == "9")
        }
    }

    /// The first-open licence gate over the shell's content view. Serialized
    /// with the survey suite because presenting it reports
    /// `license:gate_shown` through the process-global `Analytics`.
    @MainActor
    @Suite final class AppSurfaceControllerTests_LicenseGate: IsolatedSuite {

        private func makeSurface() -> (AppSurfaceController, LicenseGateViewController) {
            let popover = PopoverController(
                appRouting: AppRoutingController(store: AppRouteStore(directory: scratchDir), loadPersisted: false),
                runningAppsProvider: { [] })
            let settings = AppSettings(defaults: isolatedDefaults,
                                       licenseServerURL: URL(string: "https://license.example.com"))
            let surface = AppSurfaceController(
                popoverController: popover,
                settings: settings,
                groupsContent: {
                    let vc = NSViewController()
                    vc.view = NSView(frame: NSRect(x: 0, y: 0, width: SurfaceLayout.width, height: 464))
                    return vc
                },
                speakersContent: { NSViewController() },
                settingsContent: { SettingsRootViewController(sections: []) },
                frameAutosaveName: NSWindow.FrameAutosaveName(uniqueName("GateSurfaceTests")))
            surface.show(anchorRect: nil)
            let gate = LicenseGateViewController(settings: settings, openURL: { _ in }, onPassed: {})
            return (surface, gate)
        }

        /// Every view reachable through the accessibility tree from `root`.
        private func accessibleViews(under root: NSView) -> [NSView] {
            var found: [NSView] = []
            var queue: [Any] = root.accessibilityChildren() ?? []
            while !queue.isEmpty {
                let element = queue.removeFirst()
                if let view = element as? NSView { found.append(view) }
                if let node = element as? NSAccessibilityProtocol {
                    queue.append(contentsOf: node.accessibilityChildren() ?? [])
                }
            }
            return found
        }

        /// Red if the gate stopped landing on top of the mounted screen, rode
        /// up under the toolbar strip, or let a click through to the Mixer.
        @Test func presentingPutsTheGateOverTheContentBelowTheToolbar() throws {
            let (surface, gate) = makeSurface()
            surface.presentLicenseGate(gate)
            let content = try #require(surface.shell.window?.contentView)
            let overlay = try #require(surface.test_licenseGateView)
            content.layoutSubtreeIfNeeded()

            #expect(overlay.superview === content)
            #expect(content.subviews.last === overlay, "the gate is the topmost view")
            #expect(abs(overlay.frame.maxY - (content.bounds.height - surface.test_chromeTopInset)) < 0.5)
            let mid = NSPoint(x: content.bounds.midX, y: content.bounds.midY)
            let hit = try #require(content.hitTest(mid))
            #expect(hit === overlay || hit.isDescendant(of: overlay))
        }

        /// Red if the Mixer under the gate stayed reachable by VoiceOver, or the
        /// gate's panel stopped being reachable at all.
        @Test func theGatedMixerExposesOnlyTheGateToAccessibility() throws {
            let (surface, gate) = makeSurface()
            let content = try #require(surface.shell.window?.contentView)
            #expect(!accessibleViews(under: content).isEmpty, "the bare Mixer has accessible views")

            surface.presentLicenseGate(gate)
            let overlay = try #require(surface.test_licenseGateView)
            let reachable = accessibleViews(under: content)
            #expect(reachable.contains { $0.accessibilityLabel() == "Unlock Audiout" && $0.accessibilityRole() == .group })
            #expect(reachable.allSatisfy { $0.isDescendant(of: overlay) },
                    "Mixer views stay reachable: \(reachable.filter { !$0.isDescendant(of: overlay) })")
        }

        /// Red if Settings stayed covered, or returning to the Mixer left it
        /// uncovered.
        @Test func settingsLiftsTheGateAndTheMixerBringsItBack() throws {
            let (surface, gate) = makeSurface()
            surface.presentLicenseGate(gate)
            let overlay = try #require(surface.test_licenseGateView)

            surface.select(.settings)
            #expect(overlay.superview == nil)

            surface.select(.mixer)
            #expect(overlay.superview === surface.shell.window?.contentView)
        }

        /// Red if dismissing left the overlay in the window, or left the
        /// Mixer hidden from accessibility.
        @Test func dismissingRemovesTheGate() throws {
            let (surface, gate) = makeSurface()
            surface.presentLicenseGate(gate)
            let overlay = try #require(surface.test_licenseGateView)
            let content = try #require(surface.shell.window?.contentView)

            surface.dismissLicenseGate(animated: false)
            #expect(overlay.superview == nil)
            #expect(surface.test_licenseGateView == nil)
            #expect(accessibleViews(under: content).contains { !$0.isDescendant(of: overlay) })
        }
    }
}
