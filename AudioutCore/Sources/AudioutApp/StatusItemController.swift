// SPDX-License-Identifier: GPL-2.0-or-later

import AppKit
import AudioutCore
import AudioutSharedUI

/// Owns the menu-bar status item.
///
/// Follows the brief (`dev/notes/p1-menu-brief.md` §4) and SPEC §9:
/// - never init `NSStatusItem` directly — use `statusItem(withLength:)`;
/// - customize ONLY via `.button` (the item's `.view`/`.title`/`.image` are
///   deprecated).
///
/// The button image always comes from `AudioutSharedUI.StatusItemIcon.make`
/// and is always a TEMPLATE image, so tint and legibility track the menu
/// bar's appearance and vibrancy (see `StatusItemIcon`'s doc comment for why
/// an accent-colored non-template icon was tried and reverted). Settings ›
/// General picks the style (`AppSettings.menuBarIconStyle`): the drawn Audiout
/// icon, a hi-fi speaker with three rings beside it, or the stock speaker symbol.
///
/// What it shows is decided by the pure `AudioutSharedUI.MenuBarStatus`:
/// - the rings (or the symbol's waves) show the Main Out master as the
///   integer percent the panel shows; a mute slides the rings away, moves
///   the speaker to the middle of the icon and draws a slash through it;
/// - the speaker is solid while anything leaves the Mac (Main Out or a live
///   per-app route), an outline otherwise; while a Main Out member connects the
///   rings pulse outward (`MenuBarStatus.connectingPulse`) on a display link
///   capped at 30 frames a second, held on its first frame under Reduce
///   Motion and stopped under mute;
/// - a mark shows when a Main Out member has FAILED or waits for a password.
///   Main Out membership decides this (`GroupController.isMainOutMember`), not
///   `Device.isSelected`, which the backend clears in the same update that
///   fails a speaker;
/// - the tooltip and the VoiceOver value say the same facts in words, under
///   the accessibility label "Audiout".
///
/// The icon re-renders on a change of state, percent or mute, on any defaults
/// change (the style setting), and on an accessibility display change
/// (Increase Contrast). A change of rings or mute fades from the old look to
/// the new one (`MenuBarStatus.IconBlend`).
///
/// While the panel is open and unpinned after a menu-bar click, macOS darkens
/// the item's cell itself; nothing here draws a background. On macOS 27 that
/// comes from the status item's expanded-interface session, which this class
/// starts and ends as `NSStatusItemExpandedInterfaceDelegate`. A primary click
/// that begins a session arrives through that delegate; one made while a
/// session is active begins none and reaches only the button action. Earlier
/// systems use `button.highlight(_:)` (`setPanelOpen`). The macOS 27 code is
/// compiled only by Swift 6.4 or later: Xcode 26's SDK lacks the type.
///
/// SPEC §9 revised: the dropdown is the one-surface panel, so the button's
/// *action* drives it (rather than assigning `.menu`, which would auto-open a
/// menu). The action closure is wired in `onButtonClicked`.
final class StatusItemController: NSObject {

    private let statusItem: NSStatusItem
    private let settings: AppSettings
    private var presentation = MenuBarStatus.presentation(
        devices: [], liveRoutedAppNames: [:], isMainOutMember: { _ in false },
        masterVolumePercent: 0, isMuted: false)
    /// `nil` until the first percent arrives.
    private var percent: Int?
    private var isMuted = false
    /// Runs only while the connecting pulse animates.
    private var pulseLink: CADisplayLink?
    /// The first tick's timestamp, and the time since it.
    private var pulseStart: CFTimeInterval?
    private var pulseElapsed: TimeInterval = 0
    // The icon's fade between resting looks (`MenuBarStatus.IconFader`, where
    // its rules live and are tested). `fadeLink` ticks it only while it fades.
    private var fader = MenuBarStatus.IconFader(
        resting: .resting(state: .idle, percent: 0, isMuted: false))
    private var fadeLink: CADisplayLink?

    /// Invoked when the user clicks the status button — the app toggles the
    /// panel relative to `button`. Returns `true` when this click started
    /// opening the unpinned panel.
    var onButtonClicked: ((NSStatusBarButton) -> Bool)?

    /// Invoked when macOS ends the status item's expanded-interface session
    /// (macOS 27 only).
    var onPanelSessionEnded: (() -> Void)?

    /// The `eventNumber` of the last secondary click that raised the menu, so
    /// one click seen by both the delegate and the button action raises it once.
    /// Never 0: status-item clicks carry 0, which means unknown.
    private var lastSecondaryClickEventNumber: Int?

    /// Set when `statusItem(_:didBegin:)` raised the menu for a secondary
    /// click, so the button action for that same click skips it once (macOS 27).
    private var secondaryMenuShownBySession = false

    // macOS 27 session bookkeeping, all in `CACurrentMediaTime()` seconds.
    // Whether the unpinned panel is open, which is the one case the session
    // should outlive the click that began it.
    private var panelOpen = false
    /// When `statusItem(_:didBegin:)` last handled a primary click.
    private var sessionClickAt: CFTimeInterval = 0
    /// When the button action last saw a primary mouse click.
    private var lastPrimaryClickAt: CFTimeInterval = 0
    /// When the button action last handled a primary click itself.
    private var actionClickAt: CFTimeInterval = 0
    /// True while this app cancels the session, so `didEnd` can tell its own
    /// cancel from one macOS ended (keyboard navigation of the menu bar).
    private var isEndingSession = false
    private var isInsideDidBegin = false
    /// How soon after the button action handled a click a session beginning
    /// still belongs to that click. Unmeasured: whether macOS 27 sends the
    /// session or the release first is not known, so both orders are handled.
    private static let sameClickInterval: CFTimeInterval = 0.5

    /// Supplies the menu to show on a SECONDARY click (right-click or
    /// control-click) of the status button — the discoverable home for Quit,
    /// Settings, and Groups in a menu-bar-only app that has no Dock menu.
    /// Returning `nil` falls back to the ordinary primary-click behavior.
    var secondaryClickMenu: (() -> NSMenu?)?

    init(settings: AppSettings) {
        self.settings = settings
        // Variable length so the button sizes to its content (brief §4).
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        // Remembers where the user dragged the item, so its menu-bar position
        // survives relaunch instead of landing back at the far right.
        statusItem.autosaveName = "AudioutStatusItem"
        NotificationCenter.default.addObserver(
            self, selector: #selector(defaultsChanged),
            name: UserDefaults.didChangeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(accessibilityDisplayOptionsChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        guard !configureButton() else { return }
        // No button means no menu bar entry at all — a menu-bar-only app with
        // nothing to click. It is transient in practice (the status bar can be
        // mid-rebuild), so give it exactly one more run-loop turn before
        // reporting the app as unreachable. `log(_:)` lives on `AppDelegate`;
        // this is the target-shared raw writer.
        audioutEmergencyWriteStderr(
            "[Audiout] status item has no button — retrying once next run-loop turn\n")
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.configureButton() else { return }
            audioutEmergencyWriteStderr(
                "[Audiout] status item still has no button — the app has no menu-bar entry\n")
        }
    }

    /// Renders and wires the button. Returns `false` when the status item has
    /// no button to configure — the caller decides what to do about that.
    @discardableResult
    private func configureButton() -> Bool {
        guard statusItem.button != nil else { return false }
        renderButtonImage()
        wireButtonAction()
        #if compiler(>=6.4)
        if #available(macOS 27.0, *) { statusItem.expandedInterfaceDelegate = self }
        #endif
        return true
    }

    /// The status button (for anchoring the popover). Non-nil once the item is
    /// in the menu bar.
    var button: NSStatusBarButton? { statusItem.button }

    private func wireButtonAction() {
        guard let button = statusItem.button else { return }
        button.target = self
        button.action = #selector(buttonClicked(_:))
        // Fire on right-mouse too so a secondary click can raise the context menu
        // instead of toggling the popover.
        //
        // On macOS 14.4 to 26 both stay on mouse-UP deliberately. On macOS 27
        // the expanded-interface session (`statusItem(_:didBegin:)`) opens the
        // panel on whatever event begins the session instead. Firing the
        // primary on mouse-DOWN was tried against the "a fast click does
        // nothing" report (2026-09-05)
        // and did NOT fix it — the cause was the surface fronting inside this
        // click's event dispatch, not a lost event (see
        // `AppSurfaceController.frontAfterClickDispatch`). Acting on down only
        // widens the window of focus churn the fresh panel has to survive.
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    @objc private func buttonClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let isSecondary = Self.isSecondaryClick(event)
        #if compiler(>=6.4)
        if #available(macOS 27.0, *) {
            // A press with no mouse behind it (VoiceOver, keyboard navigation
            // of the menu bar) starts no session, so it opens the panel directly.
            if isSecondary, secondaryMenuShownBySession {
                secondaryMenuShownBySession = false
            } else if isSecondary, let event {
                _ = showSecondaryClickMenu(for: event, button: sender)
            }
            if !isSecondary, !Self.isMouseClick(event) { _ = onButtonClicked?(sender) }
            if !isSecondary, Self.isMouseClick(event) { primaryMouseClick(sender) }
            return
        }
        #endif
        if isSecondary, let event, showSecondaryClickMenu(for: event, button: sender) { return }
        _ = onButtonClicked?(sender)
    }

    /// A right click, or a Control-click, on its way down or up: macOS 27's
    /// expanded-interface session may begin on the mouse-down.
    private static func isSecondaryClick(_ event: NSEvent?) -> Bool {
        guard let event else { return false }
        switch event.type {
        case .rightMouseUp, .rightMouseDown: return true
        case .leftMouseUp, .leftMouseDown: return event.modifierFlags.contains(.control)
        default: return false
        }
    }

    private static func isMouseClick(_ event: NSEvent?) -> Bool {
        guard let event else { return false }
        return [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp].contains(event.type)
    }

    /// Raises the secondary-click menu under `button`. A second call for the
    /// same click does nothing, judged by `eventNumber`; a zero event number
    /// means unknown (status-item clicks carry 0), so it is never matched or
    /// stored. Returns `false` when there is no menu to show.
    private func showSecondaryClickMenu(for event: NSEvent, button: NSStatusBarButton) -> Bool {
        let number = event.eventNumber
        guard number == 0 || number != lastSecondaryClickEventNumber else { return true }
        guard let menu = secondaryClickMenu?() else { return false }
        if number != 0 { lastSecondaryClickEventNumber = number }
        // Assign the menu just for this click, let AppKit position + track it
        // under the button, then clear it so ordinary clicks keep toggling the
        // popover. This is the documented way to mix a click-action with an
        // on-demand menu on one status item.
        statusItem.menu = menu
        button.performClick(nil)
        statusItem.menu = nil
        return true
    }

    /// Feeds the icon the live facts. Re-renders only when what the button
    /// shows, the percent or the mute flag changed.
    func update(devices: [Device],
                liveRoutedAppNames: [String: [String]],
                isMainOutMember: (String) -> Bool,
                masterVolumePercent: Int,
                isMainOutMuted: Bool) {
        defer { updatePulse() }
        let next = MenuBarStatus.presentation(
            devices: devices, liveRoutedAppNames: liveRoutedAppNames,
            isMainOutMember: isMainOutMember,
            masterVolumePercent: masterVolumePercent, isMuted: isMainOutMuted)
        guard next != presentation || masterVolumePercent != percent || isMainOutMuted != isMuted
        else { return }
        let previous = presentation.state
        let wasMuted = isMuted
        presentation = next
        percent = masterVolumePercent
        isMuted = isMainOutMuted
        // `pulseElapsed` still holds the pulse's last frame: `updatePulse` runs later.
        let fading = fader.change(
            fromState: previous, fromMuted: wasMuted,
            toState: next.state, percent: masterVolumePercent, isMuted: isMainOutMuted,
            pulseShowing: MenuBarStatus.connectingRings(
                fader.shown.rings, elapsed: pulseElapsed, weight: pulseWeight),
            animated: settings.menuBarIconStyle == .audiout && statusItem.button != nil)
        setFadeLinkRunning(fading)
        renderButtonImage()
    }

    private func setFadeLinkRunning(_ running: Bool) {
        if running, fadeLink == nil, let button = statusItem.button {
            let link = button.displayLink(target: self, selector: #selector(fadeTick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            link.add(to: .main, forMode: .common)
            fadeLink = link
        } else if !running, let link = fadeLink {
            link.invalidate()
            fadeLink = nil
        }
    }

    @objc private func fadeTick(_ link: CADisplayLink) {
        let running = fader.tick(
            now: link.timestamp,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        setFadeLinkRunning(running)
        renderButtonImage()
    }

    /// Darkens the status button's cell while the panel is open and unpinned.
    /// On macOS 27 the expanded-interface session already holds the darkened
    /// cell, so opening does nothing and closing ends the session.
    func setPanelOpen(_ open: Bool) {
        #if compiler(>=6.4)
        if #available(macOS 27.0, *) {
            panelOpen = open
            syncSession()
            return
        }
        #endif
        statusItem.button?.highlight(open)
    }

    @objc private func defaultsChanged() {
        // A setting written off the main thread posts its notification there.
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.defaultsChanged() }
            return
        }
        renderButtonImage()
        updatePulse()
    }

    @objc private func accessibilityDisplayOptionsChanged() {
        renderButtonImage()
        updatePulse()
    }

    /// Starts the connecting pulse's display link when the icon should
    /// animate, and stops it when it should not.
    private func updatePulse() {
        let animates = MenuBarStatus.animatesConnectingPulse(
            state: presentation.state, style: settings.menuBarIconStyle, isMuted: isMuted,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        if animates, pulseLink == nil, let button = statusItem.button {
            let link = button.displayLink(target: self, selector: #selector(pulseTick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 10, maximum: 30, preferred: 30)
            link.add(to: .main, forMode: .common)
            pulseLink = link
        } else if !animates, let link = pulseLink {
            link.invalidate()
            pulseLink = nil
            pulseStart = nil
            pulseElapsed = 0
            renderButtonImage()
        }
    }

    private var pulseWeight: Double {
        MenuBarStatus.connectingPulseWeight(
            elapsed: pulseElapsed,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    @objc private func pulseTick(_ link: CADisplayLink) {
        let start = pulseStart ?? link.timestamp
        pulseStart = start
        pulseElapsed = link.timestamp - start
        renderButtonImage()
    }

    private func renderButtonImage() {
        guard let button = statusItem.button else { return }
        button.image = StatusItemIcon.make(
            style: settings.menuBarIconStyle,
            state: presentation.state,
            masterVolumePercent: percent ?? 0,
            isMuted: isMuted,
            increaseContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast,
            pulseElapsed: pulseElapsed,
            blend: fader.shown,
            pulseWeight: pulseWeight)
        button.toolTip = presentation.toolTip
        button.setAccessibilityLabel("Audiout")
        button.setAccessibilityValue(presentation.accessibilityValue)
        // Opt-in dev disambiguator: when `AUDIOUT_STATUS_LABEL` is set, show it
        // as a text tag beside the icon so a side-by-side test build is visually
        // distinct from an installed copy (identical bundle glyphs otherwise look
        // the same). Inert in normal builds — no env var, no title.
        if let label = ProcessInfo.processInfo.environment["AUDIOUT_STATUS_LABEL"], !label.isEmpty {
            button.title = " \(label)"
            button.imagePosition = .imageLeading
        }
    }
}

#if compiler(>=6.4)
@available(macOS 27.0, *)
extension StatusItemController: NSStatusItemExpandedInterfaceDelegate {
    /// A click on the item that macOS began a session for. A secondary click
    /// ends the session and raises the menu; a primary click toggles the panel,
    /// and the session stays only if that left the unpinned panel open.
    func statusItem(_ statusItem: NSStatusItem,
                    didBegin session: NSStatusItemExpandedInterfaceSession) {
        let event = NSApp.currentEvent
        if Self.isSecondaryClick(event), let event {
            session.cancel()
            if let button = statusItem.button,
               showSecondaryClickMenu(for: event, button: button) {
                secondaryMenuShownBySession = true
            }
            return
        }
        let now = CACurrentMediaTime()
        // The button action already toggled the panel for this click, its
        // release having arrived first: keep or end the session to match.
        let handledByAction = now - actionClickAt < Self.sameClickInterval
        Telemetry.log(.surface, "status_session_began", [
            "handled_by_action": handledByAction ? "true" : "false"])
        if !handledByAction, let button = statusItem.button {
            sessionClickAt = now
            isInsideDidBegin = true
            panelOpen = onButtonClicked?(button) == true
            isInsideDidBegin = false
        }
        DispatchQueue.main.async { [weak self] in self?.syncSession() }
    }

    func statusItemDidEndExpandedInterfaceSession(_ statusItem: NSStatusItem, animated: Bool) {
        Telemetry.log(.surface, "status_session_ended", [
            "by": isEndingSession ? "app" : "system"])
        if !isEndingSession { onPanelSessionEnded?() }
    }

    /// A primary mouse click as the button action sees it on macOS 27.
    ///
    /// A click that began a session was handled by `statusItem(_:didBegin:)`,
    /// which ran after the previous click's release. Any other click reached
    /// no session callback: macOS starts no session while one is active, so a
    /// click on the item with the panel open, or with a session left behind a
    /// closed panel, lands only here. Without this the open panel cannot be
    /// closed from the menu bar, and a leftover session swallows every click.
    private func primaryMouseClick(_ button: NSStatusBarButton) {
        let now = CACurrentMediaTime()
        defer { lastPrimaryClickAt = now }
        let handledBySession = sessionClickAt > lastPrimaryClickAt
        Telemetry.log(.surface, "status_click", [
            "session": statusItem.expandedInterfaceSession == nil ? "none" : "active",
            "handled_by_session": handledBySession ? "true" : "false"])
        guard !handledBySession else { return }
        actionClickAt = now
        panelOpen = onButtonClicked?(button) == true
        syncSession()
    }

    /// Ends the session unless the unpinned panel is open: the one place the
    /// macOS 27 session is cancelled, so every close and every pin ends it.
    /// Never inside `statusItem(_:didBegin:)`: that cancel ends this app's
    /// session but, unproven either way, may not reach the menu bar's own
    /// record of it, which is what keeps the cell dark (owner report
    /// 2026-12-14). It waits one run-loop turn instead.
    private func syncSession() {
        guard !panelOpen, let session = statusItem.expandedInterfaceSession else { return }
        guard !isInsideDidBegin else {
            DispatchQueue.main.async { [weak self] in self?.syncSession() }
            return
        }
        isEndingSession = true
        session.cancel()
        isEndingSession = false
    }
}
#endif
