// SPDX-License-Identifier: GPL-2.0-or-later

import AppKit
import Testing
@testable import AudioutCore
@testable import AudioutSettingsUI
@testable import AudioutSharedUI

/// W1 (Warm Signal spec §1.3 / §5.2): the Appearance pane's **Accent dial**
/// (persist + live `Tokens.accentStyle` remap + notification) and the Audio
/// pane's **live hint lines** (the "`Buffer: 120 ms — safe for Wi-Fi
/// speakers`" pattern — a hint re-writes on every value change). Headless like
/// every other settings suite: structure and seams via `test_` hooks, with
/// layout measured in an invisible borderless host.
///
/// Nested into `SerializedSharedState`: `Tokens.accentStyle` is process-global
/// (each test that moves the dial restores it with `defer` on the main actor,
/// since a `deinit` runs on the test runner's thread and the setter's
/// notification would repaint AppKit views there), and
/// `OnboardingPermissionColorTests` mutates the
/// same global — under swift-testing's in-process concurrency the two suites
/// running at once produced real, reproducible failures (color comparisons
/// racing a concurrent accent-style write), invisible under XCTest's
/// one-process-per-test-method model.
extension SerializedSharedState {

@MainActor
@Suite final class SettingsAccentAndHintsTests: IsolatedSuite {

    private var settings: AppSettings { AppSettings(defaults: isolatedDefaults) }

    private func help(in view: NSView, subject: String) -> HelpButton? {
        if let button = view as? HelpButton, button.accessibilityLabel() == "Help for \(subject)" {
            return button
        }
        return view.subviews.lazy.compactMap { self.help(in: $0, subject: subject) }.first
    }

    private func row(in view: NSView, title: String) -> ListRowView? {
        if let row = view as? ListRowView, row.titleLabel.stringValue == title { return row }
        return view.subviews.lazy.compactMap { self.row(in: $0, title: title) }.first
    }

    // Leaving usage-statistics help at its initial consent value turns it red.
    @Test func consentHelpTracksTheActualSwitchAction() throws {
        settings.telemetryAsked = true
        settings.telemetryOptIn = false
        let pane = GeneralSettingsViewController(loginItem: StubLoginItem(), settings: settings)
        let consentRow = try #require(row(in: pane.view, title: "Share anonymous usage statistics"))
        let control = try #require(consentRow.accessory as? NSSwitch)
        let button = try #require(help(in: consentRow, subject: "Share anonymous usage statistics"))
        #expect(button.toolTip == "No usage data leaves this Mac.")
        control.state = .on
        _ = control.sendAction(control.action, to: control.target)
        #expect(button.toolTip == "Anonymous feature counts, speaker timings and crash reports help improve Audiout.")
        #expect(button.accessibilityHelp() == button.toolTip)
        control.state = .off
        _ = control.sendAction(control.action, to: control.target)
        #expect(button.toolTip == "No usage data leaves this Mac.")
    }

    // Dropping the consent re-read from the General pane's viewWillAppear turns it red.
    @Test func generalPaneRereadsConsentWhenItAppearsAgain() throws {
        Analytics.install(Analytics.Sink(capture: { _, _ in }, captureError: { _, _ in },
                                         consentChanged: { _ in }, anonymousID: { "abc-123" }),
                          consent: true)
        defer { Analytics.install(nil, consent: false) }
        let s = settings
        s.telemetryAsked = true
        s.telemetryOptIn = true
        let pane = GeneralSettingsViewController(loginItem: StubLoginItem(), settings: s)
        let consentRow = try #require(row(in: pane.view, title: "Share anonymous usage statistics"))
        let control = try #require(consentRow.accessory as? NSSwitch)
        let button = try #require(help(in: consentRow, subject: "Share anonymous usage statistics"))
        let sharingHint = "Anonymous feature counts, speaker timings and crash reports help improve Audiout."
        #expect(control.state == .on)
        #expect(button.toolTip == sharingHint)
        #expect(row(in: pane.view, title: "Anonymous ID") != nil)

        s.telemetryOptIn = false
        Analytics.setConsent(false)
        pane.viewWillAppear()
        #expect(control.state == .off)
        #expect(button.toolTip == "No usage data leaves this Mac.")
        #expect(row(in: pane.view, title: "Anonymous ID") == nil)

        s.telemetryOptIn = true
        Analytics.setConsent(true)
        pane.viewWillAppear()
        #expect(control.state == .on)
        #expect(button.toolTip == sharingHint)
        #expect(row(in: pane.view, title: "Anonymous ID") != nil)
    }

    // MARK: AppSettings scalar (UserDefaults idiom)

    @Test func accentStyleDefaultsToFullGold() {
        #expect(settings.accentStyle == .fullGold)
    }

    @Test func accentStyleRoundTripsEveryCase() {
        for style in AccentStyle.allCases {
            settings.accentStyle = style
            #expect(AppSettings(defaults: isolatedDefaults).accentStyle == style)
        }
    }

    @Test func accentStyleUnknownStoredValueFallsBack() {
        isolatedDefaults.set("chartreuse", forKey: "appearance.accentStyle")
        #expect(settings.accentStyle == .fullGold)
    }

    /// The dial used to have a third position, Follow System Accent. A Mac
    /// that had it selected still has `"systemAccent"` in its defaults, and it
    /// must land on the flagship default rather than on nothing.
    @Test func accentStyleStoredFollowSystemFallsBackToFullGold() {
        isolatedDefaults.set("systemAccent", forKey: "appearance.accentStyle")
        #expect(settings.accentStyle == .fullGold)
    }

    // MARK: Appearance pane — Accent dial

    private func makeAppearancePane() -> AppearanceSettingsViewController {
        AppearanceSettingsViewController(settings: settings)
    }

    @Test func accentDialDefaultsToFullGold() {
        #expect(makeAppearancePane().test_selectedAccentStyle == .fullGold)
    }

    @Test func accentDialInitialisesFromPersistedStyle() {
        settings.accentStyle = .subtle
        #expect(makeAppearancePane().test_selectedAccentStyle == .subtle)
    }

    @Test func selectingAccentPersistsRemapsAndNotifies() {
        defer { Tokens.accentStyle = .fullGold }
        let pane = makeAppearancePane()
        var notified: [AccentStyle] = []
        pane.onAccentChanged = { notified.append($0) }

        pane.test_selectAccentStyle(.subtle)

        #expect(pane.test_selectedAccentStyle == .subtle)
        #expect(settings.accentStyle == .subtle)
        #expect(Tokens.accentStyle == .subtle)
        #expect(notified == [.subtle])
    }

    // MARK: Token remap (spec §1.3 table)

    /// Resolve `color` to concrete sRGB under an explicit appearance (the same
    /// way AppKit resolves a dynamic provider at draw time).
    private func resolved(_ color: NSColor, appearanceName: NSAppearance.Name) -> NSColor {
        var result = color
        NSAppearance(named: appearanceName)?.performAsCurrentDrawingAppearance {
            result = color.usingColorSpace(.sRGB) ?? color
        }
        return result
    }

    @Test func subtleRemapsGoldAndKeepsAQuieterGlow() {
        defer { Tokens.accentStyle = .fullGold }
        let fullGold = resolved(Tokens.Color.gold, appearanceName: .darkAqua)
        let fullGlow = resolved(Tokens.Color.glow, appearanceName: .darkAqua)

        Tokens.accentStyle = .subtle
        let subtleGold = resolved(Tokens.Color.gold, appearanceName: .darkAqua)
        #expect(subtleGold != fullGold, "Subtle must desaturate the gold channel")
        // Subtle keeps a quieter halo instead of going clear, so the connect
        // pulse survives the dial.
        for name in [NSAppearance.Name.darkAqua, .aqua] {
            let subtleGlow = resolved(Tokens.Color.glow, appearanceName: name)
            #expect(subtleGlow.alphaComponent == 1, "Subtle glow must still render")
            #expect(subtleGlow != resolved(Tokens.Color.gold, appearanceName: name),
                    "the bead must be tellable from the wire it lands on")
        }
        #expect(resolved(Tokens.Color.glow, appearanceName: .darkAqua) != fullGlow,
                "Subtle glow is quieter than Full glow")
    }

    @Test func accentDialNeverRemapsFailureRimOrRing() {
        defer { Tokens.accentStyle = .fullGold }
        let failure = resolved(Tokens.Color.failure, appearanceName: .darkAqua)
        let rim = resolved(Tokens.Color.rim, appearanceName: .darkAqua)
        let ring = resolved(Tokens.Color.ring, appearanceName: .darkAqua)
        for style in AccentStyle.allCases {
            Tokens.accentStyle = style
            #expect(resolved(Tokens.Color.failure, appearanceName: .darkAqua) == failure)
            #expect(resolved(Tokens.Color.rim, appearanceName: .darkAqua) == rim)
            #expect(resolved(Tokens.Color.ring, appearanceName: .darkAqua) == ring)
        }
    }

    // MARK: Audio pane — live hint lines

    private func makeAudioPane(latency: LatencySettingModel? = nil,
                               wakeRestore: WakeAudioRestoreModel? = nil) -> AudioSettingsViewController {
        let store = ExcludedAppsStore(directory: scratchDir)
        return AudioSettingsViewController(excluded: ExcludedAppsController(store: store),
                                           runningAppsProvider: { [] },
                                           settings: settings,
                                           latency: latency,
                                           wakeRestore: wakeRestore)
    }

    // Leaving the help text at the initial volume turns it red.
    @Test func connectVolumeHintTracksTheSlider() {
        let pane = makeAudioPane()
        pane.test_setConnectVolume(percent: 35)
        #expect(pane.test_connectVolumeHint.contains("35%"),
                      "hint must state the CURRENT value: \(pane.test_connectVolumeHint)")
        let moderate = pane.test_connectVolumeHint

        pane.test_setConnectVolume(percent: 90)
        #expect(pane.test_connectVolumeHint.contains("90%"))
        #expect(pane.test_connectVolumeHint != moderate,
                          "the consequence wording must follow the value band")
    }

    // Removing the reconnect warning from Audio buffer help turns it red.
    @Test func bufferHintTracksTheSelection() async {
        let latency = LatencySettingModel(optionsMs: AppSettings.startBufferOptionsMs,
                                          initialMs: 1000,
                                          envOverrideMs: nil,
                                          isStreaming: { false },
                                          apply: { _ in (0, 0) })
        let pane = makeAudioPane(latency: latency)
        #expect(pane.test_bufferHint.contains("1,000 ms") || pane.test_bufferHint.contains("1000 ms"),
                      "hint must state the current value: \(pane.test_bufferHint)")
        let initialHint = pane.test_bufferHint
        #expect(initialHint.hasSuffix("Changing this reconnects your active speakers."))

        await pane.test_selectLatencyOption(ms: 2250)
        #expect(pane.test_bufferHint.contains("2,250 ms") || pane.test_bufferHint.contains("2250 ms"))
        #expect(pane.test_bufferHint != initialHint)
    }

    @Test func wakeRestoreHintTracksTheSelection() {
        var applied: [Int] = []
        let model = WakeAudioRestoreModel(minuteOptions: AppSettings.wakeRestoreMinuteOptions,
                                          initialMinutes: 2,
                                          apply: { applied.append($0) })
        let pane = makeAudioPane(wakeRestore: model)
        let initialHint = pane.test_wakeRestoreHint
        #expect(!initialHint.isEmpty)

        pane.test_selectWakeRestore(minutes: 0)
        #expect(pane.test_wakeRestoreHint != initialHint)
        #expect(pane.test_wakeRestoreHint.localizedCaseInsensitiveContains("never"),
                      "the Never position needs its own honest wording: \(pane.test_wakeRestoreHint)")
        #expect(applied == [0])
    }

    // MARK: Audio pane — Advanced disclosure (roadmap 050)

    // Publishing a pane size or leaving the Advanced clip expanded after collapse turns it red.
    @Test func advancedDisclosureLaysOutAndShrinksInsideAFixedHost() throws {
        let latency = LatencySettingModel(optionsMs: AppSettings.startBufferOptionsMs,
                                          initialMs: 1000,
                                          envOverrideMs: nil,
                                          isStreaming: { false },
                                          apply: { _ in (0, 0) })
        let pane = makeAudioPane(latency: latency)
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: SettingsForm.contentWidth, height: 800),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSView(frame: NSRect(x: 0, y: 0, width: SettingsForm.contentWidth, height: 800))
        window.contentView = host
        host.addSubview(pane.view)
        NSLayoutConstraint.activate([
            pane.view.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            pane.view.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            pane.view.topAnchor.constraint(equalTo: host.topAnchor),
            pane.view.bottomAnchor.constraint(lessThanOrEqualTo: host.bottomAnchor),
        ])
        let column = try #require(pane.view.subviews.first as? NSStackView)
        let clip = try #require(column.arrangedSubviews.compactMap { $0 as? FoldingClipView }.first)
        host.layoutSubtreeIfNeeded()
        #expect(!window.isVisible)
        #expect(!pane.test_advancedExpanded, "Advanced must ship collapsed")
        #expect(clip.frame.height == 0)
        let collapsedHeight = column.frame.height

        pane.test_toggleAdvanced()
        host.layoutSubtreeIfNeeded()
        #expect(pane.test_advancedExpanded)
        let card = try #require((clip.content as? NSStackView)?.arrangedSubviews.first)
        #expect(card.frame.height > 0, "the Advanced card must occupy real layout space")
        #expect(clip.frame.height >= card.frame.height)
        #expect(column.frame.height > collapsedHeight)

        pane.test_tapAdvancedTitle()
        host.layoutSubtreeIfNeeded()
        #expect(!pane.test_advancedExpanded)
        #expect(clip.frame.height == 0)
        #expect(abs(column.frame.height - collapsedHeight) < 1,
                "collapse must give back the Advanced card's measured height")
        #expect(pane.preferredContentSize == .zero, "the fixed Settings host consumes layout, never a published pane size")
        #expect(!window.isVisible)
    }

    // MARK: General pane — reconnect-at-launch (roadmap 050)

    private final class StubLoginItem: LoginItemManaging {
        var isEnabled = false
        func setEnabled(_ enabled: Bool) throws { isEnabled = enabled }
    }

    // Dropping reconnect persistence or leaving the switch stale after its action turns it red.
    @Test func reconnectAtLaunchTogglePersistsAndSwitchTracks() {
        let pane = GeneralSettingsViewController(loginItem: StubLoginItem(), settings: settings)
        #expect(!pane.test_reconnectAtLaunchIsOn, "defaults off")

        pane.test_toggleReconnectAtLaunch(true)
        #expect(AppSettings(defaults: isolatedDefaults).reconnectAtLaunch)
        #expect(pane.test_reconnectAtLaunchIsOn)

        pane.test_toggleReconnectAtLaunch(false)
        #expect(!AppSettings(defaults: isolatedDefaults).reconnectAtLaunch)
        #expect(!pane.test_reconnectAtLaunchIsOn)
    }

    // MARK: General pane — menu bar icon

    // Dropping the style write, leaving the pop-up on the old item, or dropping or rewording the row's help text turns it red.
    @Test func menuBarIconChoicePersistsAndPopupTracks() {
        let pane = GeneralSettingsViewController(loginItem: StubLoginItem(), settings: settings)
        #expect(pane.test_menuBarIconTitle == "Audiout")
        #expect(pane.test_menuBarIconHelpText == "Hold ⌘ and drag the icon to move it. The Speaker style is narrower.")

        pane.test_selectMenuBarIcon(.speaker)
        #expect(AppSettings(defaults: isolatedDefaults).menuBarIconStyle == .speaker)
        #expect(pane.test_menuBarIconTitle == "Speaker")
    }
}

} // extension SerializedSharedState
