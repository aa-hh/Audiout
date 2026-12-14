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
/// starts and ends as `NSStatusItemExpandedInterfaceDelegate`, and primary
/// clicks arrive through that delegate instead of the button action. Earlier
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
    // The icon's fade between two resting looks: what it is showing now, where
    // the running fade began and where it is heading. `fadeLink` ticks only
    // while a fade runs.
    private var blendShown = MenuBarStatus.IconBlend.resting(state: .idle, percent: 0, isMuted: false)
    private var blendFrom = MenuBarStatus.IconBlend.resting(state: .idle, percent: 0, isMuted: false)
    private var blendTarget = MenuBarStatus.IconBlend.resting(state: .idle, percent: 0, isMuted: false)
    private var fadeLink: CADisplayLink?
    private var fadeStart: CFTimeInterval?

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
            // The expanded-interface delegate owns primary mouse clicks here. A
            // press with no mouse behind it (VoiceOver, keyboard navigation of
            // the menu bar) starts no session, so it opens the panel directly.
            if isSecondary, secondaryMenuShownBySession {
                secondaryMenuShownBySession = false
            } else if isSecondary, let event {
                _ = showSecondaryClickMenu(for: event, button: sender)
            }
            if !isSecondary, !Self.isMouseClick(event) { _ = onButtonClicked?(sender) }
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
        let wasPulsing = presentation.state == .connecting && !isMuted
        let stillPulsing = next.state == .connecting && !isMainOutMuted
        presentation = next
        percent = masterVolumePercent
        isMuted = isMainOutMuted
        if wasPulsing && !stillPulsing {
            // The pulse draws over the resting rings; start the fade from the
            // frame it was showing so leaving connecting never snaps.
            // `pulseElapsed` still holds that frame: `updatePulse` runs later.
            blendShown.rings = MenuBarStatus.connectingRings(
                blendShown.rings, elapsed: pulseElapsed, weight: pulseWeight)
            if fadeLink != nil {
                // A fade still running toward the same look must continue
                // from these rings, not from where it began.
                blendFrom = blendShown
                fadeStart = nil
            }
        }
        startFade()
        renderButtonImage()
    }

    /// Heads the icon for its new resting look. A fade already running starts
    /// over from wherever it has reached, so a quick run of volume steps
    /// never jumps. The Speaker style has nothing to fade and snaps.
    private func startFade() {
        let target = MenuBarStatus.IconBlend.resting(
            state: presentation.state, percent: percent ?? 0, isMuted: isMuted)
        // Same target, but the rings were just reseeded from the pulse: fade
        // them home too, or they would freeze part-lit.
        guard target != blendTarget || (fadeLink == nil && blendShown != target) else { return }
        blendFrom = blendShown
        blendTarget = target
        fadeStart = nil
        guard settings.menuBarIconStyle == .audiout, let button = statusItem.button else {
            blendShown = target
            return
        }
        if fadeLink == nil {
            let link = button.displayLink(target: self, selector: #selector(fadeTick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            link.add(to: .main, forMode: .common)
            fadeLink = link
        }
    }

    @objc private func fadeTick(_ link: CADisplayLink) {
        let start = fadeStart ?? link.timestamp
        fadeStart = start
        let elapsed = link.timestamp - start
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if elapsed >= MenuBarStatus.IconBlend.duration(from: blendFrom, to: blendTarget,
                                                         reduceMotion: reduceMotion) {
            blendShown = blendTarget
            link.invalidate()
            fadeLink = nil
            fadeStart = nil
        } else {
            blendShown = MenuBarStatus.IconBlend.between(blendFrom, blendTarget, elapsed: elapsed,
                                                         reduceMotion: reduceMotion)
        }
        renderButtonImage()
    }

    /// Darkens the status button's cell while the panel is open and unpinned.
    /// On macOS 27 the expanded-interface session already holds the darkened
    /// cell, so opening does nothing and closing ends the session.
    func setPanelOpen(_ open: Bool) {
        #if compiler(>=6.4)
        if #available(macOS 27.0, *) {
            if !open { statusItem.expandedInterfaceSession?.cancel() }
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
            blend: blendShown,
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
    /// A click on the item. A secondary click ends the session and raises the
    /// menu; a primary click ends it unless it started opening the unpinned panel.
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
        guard let button = statusItem.button, onButtonClicked?(button) == true else {
            session.cancel()
            return
        }
    }

    func statusItemDidEndExpandedInterfaceSession(_ statusItem: NSStatusItem, animated: Bool) {
        onPanelSessionEnded?()
    }
}
#endif
