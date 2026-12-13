// SPDX-License-Identifier: GPL-2.0-or-later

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
        #expect(!panel.test_textIsDimmed)
        #expect(panel.test_symbolName == "speaker.fill")
        #expect(panel.test_isShown)
    }

    /// Turns red if `show` stops dimming the number or swapping the leading
    /// glyph to the slash when muted.
    @Test func show_appliesTheMutedStateToTheViews() {
        let panel = VolumeHUDPanel()
        panel.show(volumePercent: 80, isMuted: true, on: nil)
        #expect(panel.test_text == "80%")
        #expect(panel.test_textIsDimmed)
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

    /// Turns red if the tick scale stops counting tick 0 as reached, lights
    /// the next tick on a partial step, or lights tick 0 gold at 0 %: 50 %
    /// reaches ticks 0…8, a `⇧⌥` fine step past it (52 % = 8.25 steps) still
    /// reaches only those, and an empty track reaches none.
    @Test func show_reachesTheTicksUpToTheFill() {
        let panel = VolumeHUDPanel()
        panel.test_reduceMotionOverride = true
        panel.show(volumePercent: 50, isMuted: false, on: nil)
        #expect(panel.test_reachedTickCount == 9)
        panel.show(volumePercent: 52, isMuted: false, on: nil)
        #expect(panel.test_reachedTickCount == 9)
        panel.show(volumePercent: 48, isMuted: false, on: nil)
        #expect(panel.test_reachedTickCount == 8)
        panel.show(volumePercent: 0, isMuted: false, on: nil)
        #expect(panel.test_reachedTickCount == 0)
    }

    @Test func show_recordsTheSpokenAnnouncement() {
        let panel = VolumeHUDPanel()
        panel.show(volumePercent: 80, isMuted: false, on: nil)
        #expect(panel.test_lastAnnouncement == "Volume 80%")
        panel.show(volumePercent: 80, isMuted: true, on: nil)
        #expect(panel.test_lastAnnouncement == "Volume muted")
    }
}
