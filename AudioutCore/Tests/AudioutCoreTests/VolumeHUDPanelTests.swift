// SPDX-License-Identifier: GPL-2.0-or-later

import AppKit
import Testing
import AudioutCore
@testable import AudioutSharedUI

/// Guards the volume HUD's readout — the replacement for the system volume
/// HUD that macOS stops drawing once Audiout is swallowing the keys. The pure
/// `Content` decision is asserted directly; the `show` path is asserted
/// through the panel's view read-back seams, which run in full headlessly
/// (only the actual `orderFront` is gated).
@Suite @MainActor struct VolumeHUDPanelTests {

    /// Turns red if muting swaps the level number for a word or stops dimming it.
    @Test func content_muted_keepsTheLevelDimmedBehindASlash() {
        let content = VolumeHUDPanel.content(volumePercent: 80, isMuted: true)
        #expect(content.symbolName == "speaker.slash.fill")
        #expect(content.text == "80%")
        #expect(content.isDimmed)
    }

    /// Turns red if the unmuted number loses its percent, dims, or the
    /// leading glyph stops being the plain speaker.
    @Test func content_unmuted_carriesThePercent() {
        let content = VolumeHUDPanel.content(volumePercent: 55, isMuted: false)
        #expect(content.symbolName == "speaker.fill")
        #expect(content.text == "55%")
        #expect(!content.isDimmed)
    }

    @Test func show_appliesTheLevelToTheViews() {
        let panel = VolumeHUDPanel()
        panel.show(volumePercent: 80, isMuted: false, on: nil)
        #expect(panel.test_text == "80%")
        #expect(panel.test_textColor == .labelColor)
        #expect(panel.test_symbolName == "speaker.fill")
        #expect(panel.test_isShown)
    }

    /// Turns red if `show` stops dimming the number to the secondary label
    /// colour (tertiary is too faint to read) or stops swapping the leading
    /// glyph to the slash when muted.
    @Test func show_appliesTheMutedStateToTheViews() {
        let panel = VolumeHUDPanel()
        panel.show(volumePercent: 80, isMuted: true, on: nil)
        #expect(panel.test_text == "80%")
        #expect(panel.test_textColor == .secondaryLabelColor)
        #expect(panel.test_symbolName == "speaker.slash.fill")
    }

    /// A keypress landing mid-fade must win: `show()` re-arms the panel, and
    /// the in-flight dismiss it interrupted must not later order it back out.
    @Test func showDuringInFlightDismiss_leavesThePanelShownAtFullOpacity() {
        let panel = VolumeHUDPanel()
        panel.show(volumePercent: 50, isMuted: false, on: nil)
        panel.test_simulateDismiss()
        panel.show(volumePercent: 60, isMuted: false, on: nil)
        #expect(panel.test_isShown)
        #expect(panel.alphaValue == 1)
    }

    @Test func panel_isNonRestorableAndNonInteractive() {
        let panel = VolumeHUDPanel()
        // A menu-bar app restores no windows, and a transient readout must
        // never eat a click aimed at whatever is underneath it.
        #expect(panel.isRestorable == false)
        #expect(panel.ignoresMouseEvents)
    }

    /// One key press must move exactly one step. The expected sequence is
    /// WALKED from `VolumeStep.next` itself, not hardcoded — the four
    /// transitions `VolumeKeyInterceptionTests` pins (0→6, 6→13, 13→19,
    /// 50→56) are not the whole detent sequence.
    @Test func filledSegments_landsOnAWholeSegmentAtEveryCoarseDetent() {
        var percent = 0
        var expectedSegment = 0.0
        #expect(VolumeHUDPanel.filledSegments(volumePercent: percent, isMuted: false) == expectedSegment)
        for _ in 0..<Int(VolumeStep.coarseDetents) {
            percent = VolumeStep.next(from: percent, up: true, fineStep: false)
            expectedSegment += 1
            #expect(VolumeHUDPanel.filledSegments(volumePercent: percent, isMuted: false) == expectedSegment)
        }
        #expect(percent == 100)
    }

    /// A `⇧⌥` fine step must quarter-fill a step, not move it proportionally.
    @Test func filledSegments_landsOnAnExactQuarterAtFineDetents() {
        #expect(VolumeHUDPanel.filledSegments(volumePercent: 2, isMuted: false) == 0.25)
        #expect(VolumeHUDPanel.filledSegments(volumePercent: 48, isMuted: false) == 7.75)
        #expect(VolumeHUDPanel.filledSegments(volumePercent: 52, isMuted: false) == 8.25)
    }

    /// Turns red if muting drains the fill instead of keeping the level the
    /// unmute returns to.
    @Test func filledSegments_mutedKeepsTheLevel() {
        #expect(VolumeHUDPanel.filledSegments(volumePercent: 80, isMuted: true) == 12.75)
    }

    @Test func filledSegments_clampsOutOfRangePercent() {
        #expect(VolumeHUDPanel.filledSegments(volumePercent: -10, isMuted: false) == 0)
        #expect(VolumeHUDPanel.filledSegments(volumePercent: 150, isMuted: false) == VolumeStep.coarseDetents)
    }

    @Test func show_pushesTheRightSegmentCountToTheBar() {
        let panel = VolumeHUDPanel()
        // A second `show` on an up panel slides the fill; Reduce Motion makes
        // it land at once so the drawn value can be read straight back.
        panel.test_reduceMotionOverride = true
        panel.show(volumePercent: 80, isMuted: false, on: nil)
        // 12.75 written out, not re-derived from `filledSegments`: comparing
        // production against the very expression `show` calls can only fail if
        // `show` stops calling it at all.
        #expect(panel.test_filledSegments == 12.75)
        panel.show(volumePercent: 80, isMuted: true, on: nil)
        #expect(panel.test_filledSegments == 12.75)
    }

    /// Turns red if the marks stop fading with distance from the fill end
    /// (1, 0.5, 0.25, 0.10, then gone past 3.5 steps) or stop reading the
    /// drawn fill: 50 % peaks on mark 8, a 53 % fine step (8.5 steps) splits
    /// marks 8 and 9 evenly, and 0 % fades right from mark 0.
    @Test func show_weightsTheMarksByDistanceFromTheFill() {
        let panel = VolumeHUDPanel()
        panel.test_reduceMotionOverride = true
        func expectWeights(_ expected: [Int: CGFloat]) {
            let weights = panel.test_markWeights
            for (mark, weight) in expected {
                #expect(abs(weights[mark] - weight) < 1e-9, "mark \(mark)")
            }
        }
        panel.show(volumePercent: 50, isMuted: false, on: nil)
        expectWeights([8: 1, 7: 0.5, 9: 0.5, 5: 0.10, 11: 0.10, 4: 0, 12: 0])
        panel.show(volumePercent: 53, isMuted: false, on: nil)
        expectWeights([8: 0.75, 9: 0.75])
        panel.show(volumePercent: 0, isMuted: false, on: nil)
        expectWeights([0: 1, 3: 0.10, 4: 0])
    }

    /// Turns red if muting keeps drawing marks, or the fill goes back to
    /// gold or loses its muted dimming.
    @Test func show_muted_drawsNoMarksAndAMonochromeFill() {
        let panel = VolumeHUDPanel()
        panel.test_reduceMotionOverride = true
        panel.show(volumePercent: 50, isMuted: false, on: nil)
        #expect(panel.test_fillColor == .labelColor)
        #expect(panel.test_fillColor != Tokens.Color.gold)
        panel.show(volumePercent: 50, isMuted: true, on: nil)
        #expect(panel.test_markWeights.allSatisfy { $0 == 0 })
        #expect(panel.test_fillColor == .tertiaryLabelColor)
        #expect(panel.test_fillColor != Tokens.Color.gold)
    }

    @Test func show_recordsTheSpokenAnnouncement() {
        let panel = VolumeHUDPanel()
        panel.show(volumePercent: 80, isMuted: false, on: nil)
        #expect(panel.test_lastAnnouncement == "Volume 80%")
        panel.show(volumePercent: 80, isMuted: true, on: nil)
        #expect(panel.test_lastAnnouncement == "Volume muted")
    }
}
