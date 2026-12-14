// SPDX-License-Identifier: GPL-2.0-or-later

import Testing
@testable import AudioutCore
@testable import AudioutSharedUI

/// Guards the menu-bar status item's idle-vs-streaming decision
/// (`MenuBarStatus`, AppKit-free by design — see its doc comment). "Actively
/// streaming" means ANY audio is currently leaving the Mac by ANY mechanism:
/// a `.connected` device in the main Audio Out (Main Out / Selected Devices)
/// OR a live per-app redirect (`liveRoutedAppNames`), per the resolved design
/// question ("anything counts," not just Main Out).
@Suite final class MenuBarStatusTests: IsolatedSuite {

    private func device(id: String = "dev-1",
                        name: String = "Test Speaker",
                        connectionState: ConnectionState = .off,
                        isSelected: Bool = false) -> Device {
        Device(id: id, name: name, kind: .generic,
               isSelected: isSelected, connectionState: connectionState)
    }

    /// `MenuBarStatus.state`, with Main Out membership given as a set of ids.
    private func state(_ devices: [Device],
                       members: Set<String> = [],
                       routes: [String: [String]] = [:]) -> MenuBarStatus.State {
        MenuBarStatus.state(devices: devices, liveRoutedAppNames: routes,
                            isMainOutMember: members.contains)
    }

    /// `MenuBarStatus.presentation` at 60 %, with membership as a set of ids.
    private func presentation(_ devices: [Device],
                              members: Set<String> = [],
                              routes: [String: [String]] = [:],
                              isMuted: Bool = false) -> MenuBarStatus.Presentation {
        MenuBarStatus.presentation(devices: devices, liveRoutedAppNames: routes,
                                   isMainOutMember: members.contains,
                                   masterVolumePercent: 60, isMuted: isMuted)
    }

    private var failure: ConnectionState {
        .failed(ConnectionFailure(cause: .notResponding))
    }

    // MARK: Idle state

    @Test func isStreaming_false_whenNoDevicesAndNoRoutedApps() {
        #expect(!MenuBarStatus.isStreaming(devices: [], liveRoutedAppNames: [:]))
    }

    @Test func isStreaming_false_whenDeviceIsOff() {
        let devices = [device(connectionState: .off)]
        #expect(!MenuBarStatus.isStreaming(devices: devices, liveRoutedAppNames: [:]))
    }

    @Test func isStreaming_false_whenDeviceIsConnectingOnly() {
        // .connecting is not yet .connected — the icon shouldn't light up on a
        // handshake that hasn't landed yet.
        let devices = [device(connectionState: .connecting)]
        #expect(!MenuBarStatus.isStreaming(devices: devices, liveRoutedAppNames: [:]))
    }

    @Test func isStreaming_false_whenRoutedAppsMapHasOnlyEmptyEntries() {
        // A device entry with an empty appNames array means "nothing confirmed
        // streaming there" (mirrors PopoverController's own bookkeeping, which
        // never persists an empty entry) — must not count as streaming.
        let devices = [device(connectionState: .off)]
        #expect(
            !MenuBarStatus.isStreaming(devices: devices, liveRoutedAppNames: ["dev-1": []])
        )
    }

    // Giving connecting its own symbol, or filling the idle one, turns it red.
    @Test func symbolName_outline_whenIdleOrConnecting() {
        #expect(MenuBarStatus.symbolName(for: .idle) == "speaker.wave.3")
        #expect(MenuBarStatus.symbolName(for: .connecting) == "speaker.wave.3")
    }

    // MARK: Streaming via Main Out (whole-system output set)

    @Test func isStreaming_true_whenAnyDeviceConnected() {
        let devices = [device(id: "dev-1", connectionState: .off), device(id: "dev-2", connectionState: .connected)]
        #expect(MenuBarStatus.isStreaming(devices: devices, liveRoutedAppNames: [:]))
    }

    @Test func isStreaming_false_whenDeviceReconnectingButNotConnected() {
        // .reconnecting is a drop from .connected, not a live stream — the main
        // output set only counts an actually-`.connected` device.
        let devices = [device(connectionState: .reconnecting)]
        #expect(!MenuBarStatus.isStreaming(devices: devices, liveRoutedAppNames: [:]))
    }

    // MARK: Streaming via a per-app redirect (independent of Main Out)

    @Test func isStreaming_true_whenOnlyAPerAppRouteIsLive() {
        // The resolved design question: routing a SINGLE app to a speaker with
        // Main Out otherwise idle/passthrough must still light up the icon.
        let devices = [device(connectionState: .off)]
        #expect(
            MenuBarStatus.isStreaming(devices: devices, liveRoutedAppNames: ["dev-1": ["Music"]])
        )
    }

    @Test func isStreaming_true_whenBothMainOutAndPerAppRouteAreLive() {
        let devices = [device(id: "dev-1", connectionState: .connected)]
        #expect(
            MenuBarStatus.isStreaming(devices: devices, liveRoutedAppNames: ["dev-2": ["Safari"]])
        )
    }

    // Swapping the streaming symbol for the outline one turns it red.
    @Test func symbolName_filled_whenStreaming() {
        #expect(MenuBarStatus.symbolName(for: .streaming) == "speaker.wave.3.fill")
    }

    // Dropping the badge from any failure or password state turns it red.
    @Test func symbolName_badged_whenFailureOrPassword() {
        for whileStreaming in [false, true] {
            #expect(MenuBarStatus.symbolName(for: .failure(whileStreaming: whileStreaming))
                        == "speaker.badge.exclamationmark")
            #expect(MenuBarStatus.symbolName(for: .needsPassword(whileStreaming: whileStreaming))
                        == "speaker.badge.exclamationmark")
        }
    }

    // MARK: The five-state decision

    @Test func state_idle_whenNothingIsHappening() {
        #expect(state([]) == .idle)
    }

    @Test func state_streaming_whenADeviceIsConnected() {
        #expect(state([device(connectionState: .connected)]) == .streaming)
    }

    // Turns red if the decision reads `Device.isSelected` again: the backend
    // clears that flag in the same update that fails a speaker, which
    // `MockBackendTests.scriptedFailGoesConnectingThenFailedWithIsSelectedFalse` pins.
    @Test func state_failure_whenAMainOutMemberFailedWithIsSelectedFalse() {
        let devices = [device(connectionState: failure, isSelected: false)]
        #expect(state(devices, members: ["dev-1"]) == .failure(whileStreaming: false))
    }

    // Dropping the "others still playing" fact from the failure state turns it red.
    @Test func state_failureWhileStreaming_whenAnotherMemberIsConnected() {
        let devices = [
            device(id: "dev-1", connectionState: .connected),
            device(id: "dev-2", connectionState: failure),
        ]
        #expect(state(devices, members: ["dev-1", "dev-2"]) == .failure(whileStreaming: true))
    }

    // Turns red if any failed device raises the failure look: a failed speaker
    // stays `.failed` after the user deselects it, which
    // `MockBackendTests.failedStateIsStickyAcrossDeselect` pins.
    @Test func state_idle_whenTheFailedDeviceIsNotAMember() {
        #expect(state([device(connectionState: failure)]) == .idle)
    }

    // Letting a non-member's failure outrank a live per-app route turns it red.
    @Test func state_streaming_whenAFailedNonMemberSitsBesideALiveRoute() {
        let devices = [device(connectionState: failure)]
        #expect(state(devices, routes: ["dev-2": ["Music"]]) == .streaming)
    }

    // Ranking the password state below streaming, or not at all, turns it red.
    @Test func state_needsPassword_whenAMemberAwaitsAPassword() {
        let devices = [device(connectionState: .awaitingPassword)]
        #expect(state(devices, members: ["dev-1"]) == .needsPassword(whileStreaming: false))
        let withPlaying = devices + [device(id: "dev-2", connectionState: .connected)]
        #expect(state(withPlaying, members: ["dev-1"]) == .needsPassword(whileStreaming: true))
    }

    // Checking the password state before the failure state turns it red.
    @Test func state_failure_outranksNeedsPassword() {
        let devices = [
            device(id: "dev-1", connectionState: .awaitingPassword),
            device(id: "dev-2", connectionState: failure),
        ]
        #expect(state(devices, members: ["dev-1", "dev-2"]) == .failure(whileStreaming: false))
    }

    // Counting a non-member's password prompt turns it red.
    @Test func state_idle_whenANonMemberAwaitsAPassword() {
        #expect(state([device(connectionState: .awaitingPassword)]) == .idle)
    }

    // Dropping either `.connecting` or `.reconnecting` from the connecting test turns it red.
    @Test func state_connecting_whenAMemberIsConnectingOrReconnecting() {
        #expect(state([device(connectionState: .connecting)], members: ["dev-1"]) == .connecting)
        #expect(state([device(connectionState: .reconnecting)], members: ["dev-1"]) == .connecting)
        #expect(state([device(connectionState: .connecting)]) == .idle)
    }

    // Ranking connecting above streaming turns it red.
    @Test func state_streaming_whenAMemberConnectsWhileAnotherDeviceIsConnected() {
        let devices = [
            device(id: "dev-1", connectionState: .connecting),
            device(id: "dev-2", connectionState: .connected),
        ]
        #expect(state(devices, members: ["dev-1"]) == .streaming)
    }

    // MARK: Rings

    // Moving any cut-off (0, 33 or 66) by one percent turns it red.
    @Test func ringLevel_cutOffs() {
        #expect(MenuBarStatus.ringLevel(percent: 0) == 0)
        #expect(MenuBarStatus.ringLevel(percent: 1) == 1)
        #expect(MenuBarStatus.ringLevel(percent: 32) == 1)
        #expect(MenuBarStatus.ringLevel(percent: 33) == 2)
        #expect(MenuBarStatus.ringLevel(percent: 65) == 2)
        #expect(MenuBarStatus.ringLevel(percent: 66) == 3)
        #expect(MenuBarStatus.ringLevel(percent: 100) == 3)
    }

    // MARK: Connecting pulse

    private func pulse(_ ring: Int, _ elapsed: Double) -> Double {
        MenuBarStatus.connectingPulse(ring: ring, elapsed: elapsed)
    }

    // Moving a ring's peak off ring × 0.6 s, or narrowing the bump below 1.2 s, turns it red.
    @Test func connectingPulse_peaksAndHalfWay() {
        #expect(abs(pulse(0, 0) - 1) < 1e-9)
        #expect(abs(pulse(1, 0)) < 1e-9)
        #expect(abs(pulse(2, 0)) < 1e-9)
        #expect(abs(pulse(1, 0.6) - 1) < 1e-9)
        #expect(abs(pulse(2, 1.2) - 1) < 1e-9)
        #expect(abs(pulse(0, 0.3) - 0.5) < 1e-9)
        #expect(abs(pulse(1, 0.3) - 0.5) < 1e-9)
    }

    // Measuring distance to a peak without wrapping around the 1.8 s loop turns it red.
    @Test func connectingPulse_wrapsAroundTheLoop() {
        #expect(abs(pulse(0, 1.5) - 0.5) < 1e-9)
        #expect(abs(pulse(0, 1.8) - 1) < 1e-9)
    }

    // Changing the bump shape so the three rings no longer add up to 1 turns it red.
    @Test func connectingPulse_ringsAddUpToOne() {
        #expect(abs(pulse(0, 0.47) + pulse(1, 0.47) + pulse(2, 0.47) - 1) < 1e-9)
    }

    // Animating in any state but connecting, in the Speaker style, under mute or under Reduce Motion turns it red.
    @Test func animatesConnectingPulse_onlyWhenAllFourAllow() {
        func animates(_ state: MenuBarStatus.State = .connecting,
                      _ style: MenuBarIconStyle = .audiout,
                      muted: Bool = false, reduceMotion: Bool = false) -> Bool {
            MenuBarStatus.animatesConnectingPulse(state: state, style: style,
                                                  isMuted: muted, reduceMotion: reduceMotion)
        }
        #expect(animates())
        #expect(!animates(.idle))
        #expect(!animates(.streaming))
        #expect(!animates(.connecting, .speaker))
        #expect(!animates(muted: true))
        #expect(!animates(reduceMotion: true))
    }

    // MARK: Tooltip and VoiceOver value

    // Dropping the level or "not streaming" from the idle wording turns it red.
    @Test func presentation_idle() {
        let shown = presentation([])
        #expect(shown.accessibilityValue == "60%")
        #expect(shown.toolTip == "Audiout: 60%, not streaming")
    }

    // Losing the level behind mute in the tooltip turns it red.
    @Test func presentation_idle_muted() {
        let shown = presentation([], isMuted: true)
        #expect(shown.accessibilityValue == "muted")
        #expect(shown.toolTip == "Audiout: muted (60%), not streaming")
    }

    // Unsorted names or a hand-joined list turn it red.
    @Test func presentation_streaming_toMainOutMembers() {
        let devices = [
            device(id: "k", name: "Kitchen", connectionState: .connected),
            device(id: "d", name: "Den", connectionState: .connected),
        ]
        let shown = presentation(devices, members: ["k", "d"])
        #expect(shown.accessibilityValue == "60%, streaming")
        #expect(shown.toolTip == "Audiout: 60%, streaming to Den and Kitchen")
    }

    // Speaking the percent while muted turns it red.
    @Test func presentation_streaming_muted() {
        let devices = [device(id: "k", name: "Kitchen", connectionState: .connected)]
        let shown = presentation(devices, members: ["k"], isMuted: true)
        #expect(shown.accessibilityValue == "muted, streaming")
        #expect(shown.toolTip == "Audiout: muted (60%), streaming to Kitchen")
    }

    // Listing routes for devices the caller does not know, or out of name order, turns it red.
    @Test func presentation_streaming_perAppRoutesOnly() {
        let devices = [
            device(id: "k", name: "Kitchen"),
            device(id: "d", name: "Den"),
        ]
        let routes = ["k": ["Music"], "d": ["Safari", "Podcasts"], "gone": ["TV"], "o": []]
        let shown = presentation(devices, routes: routes)
        #expect(shown.accessibilityValue == "60%, streaming")
        #expect(shown.toolTip == "Audiout: Podcasts and Safari to Den; Music to Kitchen")
    }

    // Naming a non-member that streams as a Main Out destination turns it red.
    @Test func presentation_streaming_noNamesToGive() {
        let devices = [device(id: "x", name: "Office", connectionState: .connected)]
        let shown = presentation(devices)
        #expect(shown.accessibilityValue == "60%, streaming")
        #expect(shown.toolTip == "Audiout: 60%, streaming")
    }

    // Naming every connecting device instead of the members turns it red.
    @Test func presentation_connecting() {
        let devices = [
            device(id: "k", name: "Kitchen", connectionState: .connecting),
            device(id: "o", name: "Office", connectionState: .connecting),
        ]
        let shown = presentation(devices, members: ["k"])
        #expect(shown.accessibilityValue == "60%, connecting")
        #expect(shown.toolTip == "Audiout: connecting to Kitchen")
        #expect(presentation(devices, members: ["k"], isMuted: true).accessibilityValue == "muted, connecting")
    }

    // Adding the level to the failure wording turns it red.
    @Test func presentation_failure_nothingPlaying() {
        let devices = [device(id: "k", name: "Kitchen", connectionState: failure)]
        let shown = presentation(devices, members: ["k"], isMuted: true)
        #expect(shown.accessibilityValue == "speaker connection failed")
        #expect(shown.toolTip == "Audiout: Kitchen failed")
    }

    // Getting the is/are agreement wrong, or naming no player, turns it red.
    @Test func presentation_failure_whileStreaming() {
        let kitchen = device(id: "k", name: "Kitchen", connectionState: failure)
        let den = device(id: "d", name: "Den", connectionState: .connected)
        let office = device(id: "o", name: "Office", connectionState: .connected)
        let one = presentation([kitchen, den], members: ["k", "d"])
        #expect(one.accessibilityValue == "speaker connection failed, streaming")
        #expect(one.toolTip == "Audiout: Kitchen failed. Den is streaming")
        let two = presentation([kitchen, den, office], members: ["k", "d"])
        #expect(two.toolTip == "Audiout: Kitchen failed. Den and Office are streaming")
    }

    // Keeping an empty "is streaming" sentence when only a per-app route plays turns it red.
    @Test func presentation_failure_whileOnlyARouteStreams() {
        let devices = [device(id: "k", name: "Kitchen", connectionState: failure)]
        let shown = presentation(devices, members: ["k"], routes: ["x": ["Music"]])
        #expect(shown.accessibilityValue == "speaker connection failed, streaming")
        #expect(shown.toolTip == "Audiout: Kitchen failed")
    }

    // Getting the needs/need agreement wrong turns it red.
    @Test func presentation_needsPassword_nothingPlaying() {
        let kitchen = device(id: "k", name: "Kitchen", connectionState: .awaitingPassword)
        let one = presentation([kitchen], members: ["k"])
        #expect(one.accessibilityValue == "Kitchen needs a password")
        #expect(one.toolTip == "Audiout: Kitchen needs a password")
        let den = device(id: "d", name: "Den", connectionState: .awaitingPassword)
        let two = presentation([kitchen, den], members: ["k", "d"])
        #expect(two.accessibilityValue == "Den and Kitchen need a password")
    }

    // Dropping "streaming" from the password wording while others play turns it red.
    @Test func presentation_needsPassword_whileStreaming() {
        let devices = [
            device(id: "k", name: "Kitchen", connectionState: .awaitingPassword),
            device(id: "d", name: "Den", connectionState: .connected),
        ]
        let shown = presentation(devices, members: ["k", "d"])
        #expect(shown.accessibilityValue == "Kitchen needs a password, streaming")
        #expect(shown.toolTip == "Audiout: Kitchen needs a password. Den is streaming")
    }

    // MARK: - Fades between looks (IconBlend)

    private typealias Blend = MenuBarStatus.IconBlend

    private func samples(_ from: Blend, _ to: Blend, reduceMotion: Bool = false) -> [Blend] {
        let end = Blend.duration(from: from, to: to, reduceMotion: reduceMotion)
        return stride(from: 0.0, through: end + 0.05, by: 0.01).map {
            Blend.between(from, to, elapsed: $0, reduceMotion: reduceMotion)
        }
    }

    // Lighting idle or "!"-alone rings, keeping the rings in place or the slash off under mute, or dropping the fill while streaming turns it red.
    @Test func blend_restingLooks() {
        #expect(Blend.resting(state: .idle, percent: 90, isMuted: false)
                == Blend(rings: [0, 0, 0], solidity: 0, slash: 0))
        #expect(Blend.resting(state: .streaming, percent: 50, isMuted: false)
                == Blend(rings: [1, 1, 0], solidity: 1, slash: 0))
        #expect(Blend.resting(state: .streaming, percent: 90, isMuted: true)
                == Blend(rings: [1, 1, 1], solidity: 1, slash: 1, ringsAway: 1))
        #expect(Blend.resting(state: .failure(whileStreaming: true), percent: 90, isMuted: true).slash == 0)
        #expect(Blend.resting(state: .failure(whileStreaming: false), percent: 90, isMuted: false).rings
                == [0, 0, 0])
    }

    // A fade that does not start at its first look or end at its second turns it red.
    @Test func blend_fadeStartsAndEndsAtTheLooks() {
        let from = Blend.resting(state: .idle, percent: 90, isMuted: false)
        let to = Blend.resting(state: .streaming, percent: 90, isMuted: false)
        #expect(Blend.between(from, to, elapsed: 0, reduceMotion: false) == from)
        let end = Blend.duration(from: from, to: to, reduceMotion: false)
        #expect(Blend.between(from, to, elapsed: end, reduceMotion: false) == to)
    }

    // Lighting the rings out of order, dimming them outward, or overshooting a ring turns it red.
    @Test func blend_ringsLightOutwardAndDimInward() {
        let quiet = Blend.resting(state: .streaming, percent: 0, isMuted: false)
        let loud = Blend.resting(state: .streaming, percent: 90, isMuted: false)
        for step in samples(quiet, loud) {
            #expect(step.rings[0] >= step.rings[1] && step.rings[1] >= step.rings[2])
            #expect(step.rings.allSatisfy { $0 >= 0 && $0 <= 1 })
        }
        for step in samples(loud, quiet) {
            #expect(step.rings[0] >= step.rings[1] && step.rings[1] >= step.rings[2])
            #expect(step.rings.allSatisfy { $0 >= 0 && $0 <= 1 })
        }
        let early = Blend.between(quiet, loud, elapsed: 0.06, reduceMotion: false)
        #expect(early.rings[0] > 0 && early.rings[1] == 0)
    }

    // Changing a fade's length, its stagger, or the rings' wait for the speaker fill turns it red.
    @Test func blend_durations() {
        let quiet = Blend.resting(state: .streaming, percent: 0, isMuted: false)
        let loud = Blend.resting(state: .streaming, percent: 90, isMuted: false)
        let idle = Blend.resting(state: .idle, percent: 90, isMuted: false)
        #expect(abs(Blend.duration(from: quiet, to: loud, reduceMotion: false) - 0.30) < 1e-9)
        #expect(abs(Blend.duration(from: loud, to: quiet, reduceMotion: false) - 0.24) < 1e-9)
        #expect(abs(Blend.duration(from: idle, to: loud, reduceMotion: false) - 0.42) < 1e-9)
        #expect(abs(Blend.duration(from: quiet, to: loud, reduceMotion: true) - 0.18) < 1e-9)
        #expect(Blend.duration(from: loud, to: loud, reduceMotion: false) == 0)
    }

    // Staggering the rings or filling the speaker gradually under Reduce Motion turns it red.
    @Test func blend_reduceMotionFadesTogetherAndSnapsTheFill() {
        let idle = Blend.resting(state: .idle, percent: 90, isMuted: false)
        let loud = Blend.resting(state: .streaming, percent: 90, isMuted: false)
        for step in samples(idle, loud, reduceMotion: true) {
            #expect(step.rings[0] == step.rings[1] && step.rings[1] == step.rings[2])
            #expect(step.solidity == 1)
        }
    }

    // Snapping the pulse on, or easing it in under Reduce Motion, turns it red.
    @Test func pulseWeight_easesInOverAThirdOfASecond() {
        #expect(MenuBarStatus.connectingPulseWeight(elapsed: 0, reduceMotion: false) == 0)
        let mid = MenuBarStatus.connectingPulseWeight(elapsed: 0.15, reduceMotion: false)
        #expect(mid > 0.8 && mid < 0.9)
        #expect(MenuBarStatus.connectingPulseWeight(elapsed: 0.3, reduceMotion: false) == 1)
        #expect(MenuBarStatus.connectingPulseWeight(elapsed: 0, reduceMotion: true) == 1)
    }

    // Blending the pulse in from the wrong end, or not at all, turns it red.
    @Test func connectingRings_moveFromTheShownRingsToThePulse() {
        let shown: [Double] = [1, 1, 0]
        #expect(MenuBarStatus.connectingRings(shown, elapsed: 0, weight: 0) == shown)
        let pulse = MenuBarStatus.connectingRings(shown, elapsed: 0, weight: 1)
        #expect(pulse == (0..<3).map { MenuBarStatus.connectingPulse(ring: $0, elapsed: 0) })
        let mid = MenuBarStatus.connectingRings(shown, elapsed: 0, weight: 0.5)
        #expect(mid[0] == 1 && abs(mid[1] - 0.5) < 1e-9 && mid[2] == 0)
    }

    // Drawing the slash before the rings have gone, bringing the rings back before the slash has, or animating either under Reduce Motion turns it red.
    @Test func blend_muteSlidesTheRingsAwayThenDrawsTheSlash() {
        let playing = Blend.resting(state: .streaming, percent: 90, isMuted: false)
        let muted = Blend.resting(state: .streaming, percent: 90, isMuted: true)
        let early = Blend.between(playing, muted, elapsed: 0.1, reduceMotion: false)
        #expect(early.ringsAway > 0 && early.slash == 0)
        #expect(abs(Blend.duration(from: playing, to: muted, reduceMotion: false) - 0.27) < 1e-9)
        let back = Blend.between(muted, playing, elapsed: 0.08, reduceMotion: false)
        #expect(back.slash < 1 && back.ringsAway == 1)
        #expect(abs(Blend.duration(from: muted, to: playing, reduceMotion: false) - 0.3) < 1e-9)
        #expect(Blend.between(playing, muted, elapsed: 0, reduceMotion: true) == muted)
    }

    // MARK: - The fade's bookkeeping (IconFader)

    private typealias Fader = MenuBarStatus.IconFader

    private func fader(_ state: MenuBarStatus.State, percent: Int = 90, isMuted: Bool = false) -> Fader {
        Fader(resting: Blend.resting(state: state, percent: percent, isMuted: isMuted))
    }

    // Snapping instead of fading, starting from the wrong look, or never settling turns it red.
    @Test func fader_fadesToTheNewLookAndSettles() {
        var f = fader(.idle)
        let start = f.shown
        let step1 = f.change(fromState: .idle, fromMuted: false, toState: .streaming, percent: 90,
                         isMuted: false, pulseShowing: start.rings, animated: true)
        #expect(step1)
        let step2 = f.tick(now: 10, reduceMotion: false)
        #expect(step2)
        #expect(f.shown == start)
        let step3 = f.tick(now: 11, reduceMotion: false)
        #expect(!step3)
        #expect(f.shown == Blend.resting(state: .streaming, percent: 90, isMuted: false))
        #expect(!f.isFading)
    }

    // Restarting a fade from where it began instead of from what is showing turns it red.
    @Test func fader_aChangeMidFadeStartsFromWhatIsShowing() {
        var f = fader(.streaming, percent: 0)
        f.change(fromState: .streaming, fromMuted: false, toState: .streaming, percent: 90,
                 isMuted: false, pulseShowing: [0, 0, 0], animated: true)
        f.tick(now: 0, reduceMotion: false)
        f.tick(now: 0.1, reduceMotion: false)
        let midway = f.shown
        let step4 = f.change(fromState: .streaming, fromMuted: false, toState: .streaming, percent: 0,
                         isMuted: false, pulseShowing: midway.rings, animated: true)
        #expect(step4)
        f.tick(now: 5, reduceMotion: false)
        #expect(f.shown == midway)
    }

    // Letting the rings snap from the pulse's frame, or freeze there when the look is unchanged, turns it red.
    @Test func fader_leavingConnectingFadesFromThePulseFrame() {
        var f = fader(.connecting)
        let pulse: [Double] = [1, 0.2, 0]
        let step5 = f.change(fromState: .connecting, fromMuted: false, toState: .idle, percent: 90,
                         isMuted: false, pulseShowing: pulse, animated: true)
        #expect(step5)
        f.tick(now: 0, reduceMotion: false)
        #expect(f.shown.rings == pulse)
        f.tick(now: 5, reduceMotion: false)
        #expect(f.shown == Blend.resting(state: .idle, percent: 90, isMuted: false))
    }

    // Continuing a running fade from where it began after the pulse stopped drawing turns it red.
    @Test func fader_leavingConnectingMidFadeContinuesFromThePulse() {
        var f = fader(.streaming)
        f.change(fromState: .streaming, fromMuted: false, toState: .connecting, percent: 90,
                 isMuted: false, pulseShowing: [1, 1, 1], animated: true)
        f.tick(now: 0, reduceMotion: false)
        f.tick(now: 0.05, reduceMotion: false)
        let pulse: [Double] = [0.4, 0.6, 0]
        let step6 = f.change(fromState: .connecting, fromMuted: false, toState: .idle, percent: 90,
                         isMuted: false, pulseShowing: pulse, animated: true)
        #expect(step6)
        f.tick(now: 3, reduceMotion: false)
        #expect(f.shown.rings == pulse)
    }

    // Restarting the rings from the pulse while it is still drawing turns it red.
    @Test func fader_stayingConnectingKeepsItsRings() {
        var f = fader(.connecting)
        let before = f.shown
        let step7 = f.change(fromState: .connecting, fromMuted: false, toState: .connecting, percent: 20,
                          isMuted: false, pulseShowing: [1, 1, 1], animated: true)
        #expect(!step7)
        #expect(f.shown == before)
    }

    // Fading in the Speaker style, which has nothing to fade, turns it red.
    @Test func fader_snapsWhenNotAnimated() {
        var f = fader(.idle)
        let step8 = f.change(fromState: .idle, fromMuted: false, toState: .streaming, percent: 90,
                          isMuted: false, pulseShowing: [0, 0, 0], animated: false)
        #expect(!step8)
        #expect(f.shown == Blend.resting(state: .streaming, percent: 90, isMuted: false))
        #expect(!f.isFading)
    }
}
