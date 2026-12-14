// SPDX-License-Identifier: GPL-2.0-or-later

import AppKit
import Testing
@testable import AudioutCore
@testable import AudioutSharedUI

/// Regression coverage for the menu-bar status icon. Both styles must ALWAYS
/// be template images (see `StatusItemIcon`'s doc comment): a prior version
/// rendered the streaming state with a non-template accent palette, which went
/// nearly invisible on an accent-matched wallpaper. The drawn `.audiout` style
/// is checked by drawing it into an offscreen 2x bitmap of the 22 × 18 pt icon
/// (44 × 36 pixels), no window, and reading pixels by (column, row) from the
/// top-left; pixel (c, r) covers x c/2 to (c+1)/2 pt and y r/2 to (r+1)/2 pt.
@Suite struct StatusItemIconTests {

    private func speaker(_ state: MenuBarStatus.State) -> NSImage? {
        StatusItemIcon.make(style: .speaker, state: state, masterVolumePercent: 50,
                            isMuted: false, increaseContrast: false)
    }

    // Making the Speaker style's idle symbol a non-template image turns it red.
    @Test func idleIcon_isTemplate() {
        #expect(speaker(.idle)?.isTemplate == true)
    }

    // Making the Speaker style's streaming symbol a non-template image turns it red.
    @Test func streamingIcon_isTemplate() {
        #expect(speaker(.streaming)?.isTemplate == true)
    }

    /// Non-nil is the real assertion here: it proves the badge symbol
    /// (`speaker.badge.exclamationmark`) actually resolves on the runner's
    /// macOS, so the failure state can never render as a blank menu bar.
    // Naming a symbol this macOS lacks for the failure state turns it red.
    @Test func failureIcon_isTemplate() {
        let image = speaker(.failure(whileStreaming: false))
        #expect(image != nil)
        #expect(image?.isTemplate == true)
    }

    // MARK: - The drawn Audiout style

    private static let allStates: [MenuBarStatus.State] = [
        .idle, .connecting, .streaming,
        .failure(whileStreaming: false), .failure(whileStreaming: true),
        .needsPassword(whileStreaming: false), .needsPassword(whileStreaming: true),
    ]

    private func drawn(_ state: MenuBarStatus.State,
                       percent: Int = 50,
                       isMuted: Bool = false,
                       increaseContrast: Bool = false,
                       elapsed: TimeInterval = 0,
                       blend: MenuBarStatus.IconBlend? = nil,
                       pulseWeight: Double = 1) throws -> NSBitmapImageRep {
        let image = try #require(StatusItemIcon.make(
            style: .audiout, state: state, masterVolumePercent: percent, isMuted: isMuted,
            increaseContrast: increaseContrast, pulseElapsed: elapsed, blend: blend,
            pulseWeight: pulseWeight))
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 44, pixelsHigh: 36, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = NSSize(width: 22, height: 18)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: 22, height: 18))
        return rep
    }

    private func alpha(_ rep: NSBitmapImageRep, _ column: Int, _ row: Int) -> CGFloat {
        rep.colorAt(x: column, y: row)?.alphaComponent ?? -1
    }

    /// One pixel on each ring's solid near side, inner then middle then outer: (23, 18),
    /// (29, 24) and (35, 6). Each lies wholly inside that ring's band, touches no other ink,
    /// and sits clear of the mute slash's band.
    private func rings(_ rep: NSBitmapImageRep) -> [CGFloat] {
        [alpha(rep, 23, 18), alpha(rep, 29, 24), alpha(rep, 35, 6)]
    }

    private func isUnlit(_ value: CGFloat) -> Bool { value > 0.22 && value < 0.38 }

    /// (13, 7) is inside the cabinet between its top wall and the tweeter, clear
    /// of the mute slash: ink only when the speaker is solid. (10, 4) is on the
    /// top wall: ink either way.
    private func cabinetInside(_ rep: NSBitmapImageRep) -> CGFloat { alpha(rep, 13, 7) }
    private func cabinetWall(_ rep: NSBitmapImageRep) -> CGFloat { alpha(rep, 10, 4) }

    // Changing the canvas size or dropping `isTemplate` from the drawn style turns it red.
    @Test func drawnIcon_is22By18Template_inEveryState() throws {
        for state in Self.allStates {
            let image = try #require(StatusItemIcon.make(
                style: .audiout, state: state, masterVolumePercent: 50, isMuted: false,
                increaseContrast: false))
            #expect(image.size == NSSize(width: 22, height: 18))
            #expect(image.isTemplate)
        }
    }

    // Drawing any part of the icon in a colour other than black turns it red.
    @Test func drawnIcon_isBlackOnly() throws {
        for state in Self.allStates {
            let rep = try drawn(state, isMuted: state == .streaming)
            for row in 0..<rep.pixelsHigh {
                for column in 0..<rep.pixelsWide {
                    let color = try #require(rep.colorAt(x: column, y: row))
                    #expect(color.redComponent == 0 && color.greenComponent == 0 && color.blueComponent == 0,
                            "state \(state) pixel (\(column), \(row))")
                }
            }
        }
    }

    // Lighting the wrong number of rings at 50 %, or changing the unlit alpha from 0.30 or 0.55, turns it red.
    @Test func drawnIcon_ringsLightWithVolume() throws {
        let lit = rings(try drawn(.streaming))
        #expect(lit[0] > 0.9)
        #expect(lit[1] > 0.9)
        #expect(isUnlit(lit[2]))
        let contrast = rings(try drawn(.streaming, increaseContrast: true))
        #expect(contrast[2] > 0.45 && contrast[2] < 0.65)
    }

    // Lighting a ring at 0 %, or leaving the middle or outer ring drawn under mute, turns it red.
    @Test func drawnIcon_zeroIsGrey_muteHasNoRings() throws {
        let zero = try drawn(.streaming, percent: 0)
        let muted = try drawn(.streaming, percent: 100, isMuted: true)
        for ring in rings(zero) { #expect(isUnlit(ring)) }
        // The inner ring's probe lies under the centred muted speaker.
        let gone = rings(muted)
        #expect(gone[1] < 0.05 && gone[2] < 0.05)
        #expect(zero.tiffRepresentation != muted.tiffRepresentation)
    }

    // Drawing connecting exactly like idle turns it red.
    @Test func drawnIcon_connectingDiffersFromIdle() throws {
        let connecting = try drawn(.connecting)
        let idle = try drawn(.idle)
        #expect(connecting.tiffRepresentation != idle.tiffRepresentation)
    }

    // Drawing the streaming speaker as an outline, or moving the cabinet off pixel (10, 7), turns it red.
    @Test func drawnIcon_speakerIsSolidWhileStreaming() throws {
        #expect(cabinetInside(try drawn(.streaming)) > 0.9)
    }

    // Filling the speaker when nothing plays, or letting idle rings show the volume, turns it red.
    @Test func drawnIcon_idleIsAnOutlineWithDimRings() throws {
        for state in [MenuBarStatus.State.idle, .connecting] {
            let rep = try drawn(state, percent: 100)
            #expect(cabinetInside(rep) < 0.1)
            #expect(cabinetWall(rep) > 0.9)
        }
        for ring in rings(try drawn(.idle, percent: 100)) { #expect(isUnlit(ring)) }
    }

    /// (16, 25) is inside the muted speaker, centred and clear of the slash.
    private func mutedCabinetInside(_ rep: NSBitmapImageRep) -> CGFloat { alpha(rep, 16, 25) }

    // Leaving the speaker on the left under mute, moving the slash off it, or dropping its clear band turns it red.
    @Test func drawnIcon_muteCentresAndSlashesTheSpeaker() throws {
        let muted = try drawn(.streaming, percent: 100, isMuted: true)
        let playing = try drawn(.streaming, percent: 100)
        #expect(alpha(muted, 13, 12) > 0.9)
        #expect(alpha(playing, 13, 12) < 0.05)
        #expect(alpha(muted, 7, 5) < 0.02)
        #expect(alpha(playing, 7, 5) > 0.95)
        #expect(mutedCabinetInside(muted) > 0.9)
        // (24, 16) is solid speaker beside the slash: the clear band empties it.
        let unslashed = MenuBarStatus.IconBlend(rings: [1, 1, 1], solidity: 1, slash: 0, ringsAway: 1)
        #expect(alpha(try drawn(.streaming, percent: 100, blend: unslashed), 24, 16) > 0.9)
        #expect(alpha(muted, 24, 16) < 0.05)
        #expect(alpha(try drawn(.idle, isMuted: true), 13, 12) > 0.9)
    }

    // Filling the speaker for a mute while nothing plays turns it red.
    @Test func drawnIcon_mutedIdleKeepsTheOutline() throws {
        #expect(mutedCabinetInside(try drawn(.idle, isMuted: true)) < 0.1)
        #expect(mutedCabinetInside(try drawn(.streaming, isMuted: true)) > 0.9)
    }

    // Dropping the "!" from the woofer while others play, or hiding the volume behind it, turns it red.
    @Test func drawnIcon_failureWhileStreaming_putsTheMarkInTheWoofer() throws {
        let streaming = try drawn(.streaming)
        #expect(alpha(streaming, 10, 23) > 0.95)
        for state in [MenuBarStatus.State.failure(whileStreaming: true), .needsPassword(whileStreaming: true)] {
            let rep = try drawn(state)
            #expect(alpha(rep, 10, 23) < 0.05)
            #expect(cabinetInside(rep) > 0.9)
            #expect(rings(rep)[0] > 0.9)
            #expect(rep.tiffRepresentation != streaming.tiffRepresentation)
        }
    }

    // Drawing rings or a solid speaker behind the mark when nothing plays, or moving the mark's bar, turns it red.
    @Test func drawnIcon_failureWithNothingPlaying_isTheMarkAlone() throws {
        let rep = try drawn(.failure(whileStreaming: false))
        #expect(alpha(rep, 31, 14) > 0.9)
        #expect(alpha(try drawn(.streaming), 31, 14) < 0.05)
        // The middle ring's probe lies under the mark's dot, so only the other two are read.
        let probes = rings(rep)
        #expect(probes[0] < 0.05 && probes[2] < 0.05)
        #expect(cabinetInside(rep) < 0.1)
        #expect(cabinetWall(rep) > 0.9)
    }

    // Letting volume light rings while connecting, or moving a ring's peak in the pulse, turns it red;
    // half-way between peaks a ring reads 0.30 + 0.70 × 0.5 = 0.65.
    @Test func drawnIcon_connectingPulsesTheRingsOutward() throws {
        let start = rings(try drawn(.connecting, percent: 100, elapsed: 0))
        #expect(start[0] > 0.9)
        #expect(isUnlit(start[1]) && isUnlit(start[2]))
        let halfway = rings(try drawn(.connecting, percent: 100, elapsed: 0.3))
        #expect(halfway[0] > 0.55 && halfway[0] < 0.75)
        #expect(halfway[1] > 0.55 && halfway[1] < 0.75)
        #expect(isUnlit(halfway[2]))
        let middle = rings(try drawn(.connecting, percent: 100, elapsed: 0.6))
        #expect(middle[1] > 0.9)
        #expect(isUnlit(middle[0]) && isUnlit(middle[2]))
    }

    // Letting the pulse move the rings under mute turns it red.
    @Test func drawnIcon_mutedConnectingDoesNotPulse() throws {
        let start = try drawn(.connecting, isMuted: true, elapsed: 0)
        let later = try drawn(.connecting, isMuted: true, elapsed: 0.6)
        #expect(start.tiffRepresentation == later.tiffRepresentation)
    }

    // MARK: - Part-way through a fade

    private static let dark = MenuBarStatus.IconBlend(rings: [0, 0, 0], solidity: 0, slash: 0)

    // Ignoring the fill amount, or filling from the top instead of the bottom, turns it red.
    @Test func drawnIcon_halfFilledSpeakerIsSolidBelowOutlineAbove() throws {
        let half = MenuBarStatus.IconBlend(rings: [1, 1, 1], solidity: 0.5, slash: 0)
        let rep = try drawn(.streaming, percent: 90, blend: half)
        #expect(alpha(rep, 10, 28) > 0.9)
        #expect(alpha(try drawn(.idle), 10, 28) < 0.1)
        #expect(cabinetInside(rep) < 0.1)
        #expect(cabinetWall(rep) > 0.9)
    }

    // Fading the slash in place, or drawing it from its bottom end, turns it red.
    @Test func drawnIcon_halfSlashIsDrawnFromItsTopEnd() throws {
        let half = MenuBarStatus.IconBlend(rings: [1, 1, 1], solidity: 1, slash: 0.5, ringsAway: 1)
        let rep = try drawn(.streaming, percent: 90, isMuted: true, blend: half)
        let full = try drawn(.streaming, percent: 90, isMuted: true)
        #expect(alpha(rep, 13, 2) > 0.9)
        #expect(alpha(full, 30, 32) > 0.9)
        #expect(alpha(rep, 30, 32) < 0.05)
    }

    // Leaving the rings in place, or not fading them, while they slide away turns it red.
    @Test func drawnIcon_ringsSlideRightAndFadeAsTheyLeave() throws {
        let still = rings(try drawn(.streaming, percent: 100))
        let leaving = MenuBarStatus.IconBlend(rings: [1, 1, 1], solidity: 1, slash: 0, ringsAway: 0.5)
        let moved = rings(try drawn(.streaming, percent: 100, blend: leaving))
        #expect(still[2] > 0.9)
        #expect(moved[2] < 0.5)
    }

    // Ignoring the pulse weight, so the pulse snaps on when connecting begins, turns it red.
    @Test func drawnIcon_pulseWeightEasesThePulseIn() throws {
        let before = rings(try drawn(.connecting, blend: Self.dark, pulseWeight: 0))
        #expect(isUnlit(before[0]))
        let after = rings(try drawn(.connecting, blend: Self.dark, pulseWeight: 1))
        #expect(after[0] > 0.9)
    }
}
