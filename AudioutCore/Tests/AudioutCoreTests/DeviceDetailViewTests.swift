// SPDX-License-Identifier: GPL-2.0-or-later

import Testing
import AppKit
@testable import AudioutCore
@testable import AudioutPopoverUI
@testable import AudioutSharedUI
@testable import AudioutWindowUI

/// Unit coverage for `DeviceDetailViewController` — the read-only device
/// detail pane (design revamp, `../../Sources/AudioutWindowUI/AGENTS.md`).
/// This view is CONFIGURATION-ONLY: it only ever renders a `Device` snapshot
/// plus its saved-group memberships, and never activates a group or moves
/// audio. Wiring it into the "Groups" window's sidebar selection is covered
/// separately in `MixerWindowControllerTests`; these cases construct the
/// controller directly and drive it through its `test_*` hooks, since a
/// headless run can't synthesize the real hover/click gestures.
// `@MainActor` is load-bearing, not decoration: this suite builds and drives
// AppKit views, and every `NSView`-family API is main-actor-only. XCTest ran
// each test method on the main thread, so the annotation was never needed;
// swift-testing schedules non-isolated `@Test` bodies on the cooperative
// pool, where the same calls trip AppKit's "modifications to layout engine
// from a background thread" exception and take the whole process down
// (observed in `AppRowViewTests` during this migration). Do not remove it.
@MainActor
@Suite struct DeviceDetailViewTests {

    // Rendering remembered records as live devices would expose invented Equalizer and AirPlay capability controls.
    @Test func rememberedDetailKeepsSceneRelationsAndSharedVisibility() throws {
        let controller = makeController()
        let bt = makeDevice(id: "bt", name: "Saved speaker", kind: .bluetooth)
        let group = Group(id: "g", name: "Scene", memberIDs: ["bt"], memberVolumes: [:])
        try controller.saveGroup(group)
        let library = SpeakerLibraryController(loadPersisted: false)
        library.update(liveDevices: [bt], groups: [group])
        library.update(liveDevices: [], groups: [group])
        let detail = DeviceDetailViewController(groupController: controller,
            settings: AppSettings(defaults: isolation.isolatedDefaults))
        detail.speakerLibrary = library
        detail.cantBeFoundIDs = ["bt"]
        detail.loadViewIfNeeded()
        detail.show(record: try #require(library.record(for: "bt")))
        #expect(detail.test_subtitleText == "Bluetooth Speaker \u{00B7} Can\u{2019}t be found")
        #expect(detail.test_groupRowTitles == ["Scene"])
        #expect(!detail.test_eqSectionShown)
        var eqWrites = 0
        detail.onSetEQ = { _, _, _ in eqWrites += 1 }
        detail.test_eqEditor.test_dragBass(to: 3)
        detail.test_fireResetClick()
        #expect(eqWrites == 0)
        #expect(!detail.test_resetShown)
        detail.test_changeVisibility(.always)
        #expect(library.visibility(for: "bt") == .always)
        #expect(detail.test_visibilityTitle == "Always")
        #expect(controller.activeGroupID == nil)
        let local = makeDevice(id: "mac", kind: .localMac)
        library.update(liveDevices: [local], groups: [group])
        detail.show(record: try #require(library.record(for: "mac")))
        #expect(!detail.test_visibilityEnabled)
    }

    /// A library pane holding a ready Sonos, an away Bluetooth speaker, a
    /// remembered speaker the Mac can't find (in one scene) and This Mac.
    private func makeLibraryPane() throws -> (DeviceDetailViewController, SpeakerLibraryController) {
        let controller = makeController()
        let group = Group(id: "g", name: "Scene", memberIDs: ["study"], memberVolumes: [:])
        try controller.saveGroup(group)
        let ready = makeDevice(id: "move", name: "Move 2", kind: .sonos)
        let away = makeDevice(id: "bedroom", name: "Bedroom", kind: .bluetooth, isAvailable: false)
        let study = makeDevice(id: "study", name: "Study")
        let mac = makeDevice(id: "mac", name: "MacBook", kind: .localMac)
        let library = SpeakerLibraryController(loadPersisted: false)
        library.update(liveDevices: [ready, away, study, mac], groups: [group])
        library.update(liveDevices: [ready, away, mac], groups: [group])
        let detail = DeviceDetailViewController(groupController: controller,
            settings: AppSettings(defaults: isolation.isolatedDefaults))
        detail.speakerLibrary = library
        detail.loadViewIfNeeded()
        return (detail, library)
    }

    // Dropping the can't-be-found branch of the caption, or its glyph, or showing "Can't be found" for a speaker outside the host's list, turns it red.
    @Test func theCaptionReadsKindAndStatusThisMacOrCantBeFound() throws {
        let (detail, library) = try makeLibraryPane()
        detail.show(record: try #require(library.record(for: "move")))
        #expect(detail.test_subtitleText == "Sonos \u{00B7} \(SpeakerPresentationStatus.available.text)")
        #expect(!detail.test_subtitleGlyphShown)
        detail.show(record: try #require(library.record(for: "bedroom")))
        #expect(detail.test_subtitleText == "Bluetooth Speaker \u{00B7} Not connected")
        detail.show(record: try #require(library.record(for: "study")))
        #expect(detail.test_subtitleText == "AirPlay Speaker \u{00B7} Unavailable")
        #expect(!detail.test_subtitleGlyphShown)
        detail.cantBeFoundIDs = ["study"]
        detail.show(record: try #require(library.record(for: "study")))
        #expect(detail.test_subtitleText == "AirPlay Speaker \u{00B7} Can\u{2019}t be found")
        #expect(detail.test_subtitleGlyphShown)
        detail.show(record: try #require(library.record(for: "mac")))
        #expect(detail.test_subtitleText == "This Mac")
        #expect(!detail.test_subtitleGlyphShown)
    }

    // Showing the editor for a speaker the Mac can't find, skipping its stored tone, losing Forget, or offering Forget before the host's list holds the speaker turns it red.
    @Test func aSpeakerThatCantBeFoundShowsItsStoredToneAndForget() throws {
        let (detail, library) = try makeLibraryPane()
        var reads: [String] = []
        detail.storedDeviceEQ = { id in
            reads.append(id)
            return DeviceEQ(bassDB: 2)
        }
        var forgotten: [String] = []
        detail.onForget = { forgotten.append($0) }
        detail.show(record: try #require(library.record(for: "study")))
        #expect(!detail.test_eqSectionShown)
        #expect(detail.test_eqHeadingSpokenValue == "Bass 2 dB")
        #expect(detail.test_keptNoteText == "Changes will be applied when the speaker next connects.")
        #expect(!detail.test_forgetButtonShown, "the list has not named it yet")
        detail.test_clickForget()
        #expect(forgotten.isEmpty)

        reads.removeAll()
        detail.cantBeFoundIDs = ["study"]
        detail.show(record: try #require(library.record(for: "study")))
        #expect(!detail.test_eqSectionShown)
        #expect(detail.test_eqHeadingSpokenValue == "Bass 2 dB")
        #expect(detail.test_eqMarkIsEngaged)
        #expect(!detail.test_resetShown)
        #expect(detail.test_keptNoteText == "Changes will be applied when the speaker next connects.")
        #expect(detail.test_forgetButtonShown)
        #expect(detail.test_forgetButtonTitle == "Forget \u{201C}Study\u{201D}\u{2026}")
        #expect(reads == ["study"], "read once per show")
        detail.test_clickForget()
        #expect(forgotten == ["study"])

        detail.storedDeviceEQ = { _ in nil }
        detail.show(record: try #require(library.record(for: "study")))
        #expect(detail.test_eqHeadingSpokenValue == "Flat")
        #expect(!detail.test_eqMarkIsEngaged)
        #expect(detail.test_keptNoteText == nil, "a flat stored tone has nothing to keep")

        reads.removeAll()
        detail.storedDeviceEQ = { id in reads.append(id); return nil }
        detail.show(record: try #require(library.record(for: "move")))
        #expect(!detail.test_forgetButtonShown)
        #expect(reads.isEmpty, "a speaker the backend knows reads its tone from the snapshot")
    }

    // Keeping the stored-tone cache across a live period, by removing the cache clear in `shownEQ`, turns it red.
    @Test func aSpeakerLostAgainReadsItsStoredToneAfresh() throws {
        let (detail, library) = try makeLibraryPane()
        var stored: DeviceEQ? = nil
        var reads: [String] = []
        detail.storedDeviceEQ = { id in
            reads.append(id)
            return stored
        }
        let group = Group(id: "g", name: "Scene", memberIDs: ["study"], memberVolumes: [:])
        let move = makeDevice(id: "move", name: "Move 2", kind: .sonos)
        let bedroom = makeDevice(id: "bedroom", name: "Bedroom", kind: .bluetooth, isAvailable: false)
        let study = makeDevice(id: "study", name: "Study")
        let mac = makeDevice(id: "mac", name: "MacBook", kind: .localMac)
        detail.show(record: try #require(library.record(for: "study")))
        #expect(detail.test_eqHeadingSpokenValue == "Flat")
        #expect(detail.test_keptNoteText == nil)
        #expect(reads == ["study"])

        library.update(liveDevices: [move, bedroom, study, mac], groups: [group])
        detail.refresh(record: try #require(library.record(for: "study")))
        #expect(reads == ["study"])

        stored = DeviceEQ(bassDB: 6)
        library.update(liveDevices: [move, bedroom, mac], groups: [group])
        detail.refresh(record: try #require(library.record(for: "study")))
        #expect(detail.test_eqHeadingSpokenValue == "Bass 6 dB")
        #expect(detail.test_keptNoteText == "Changes will be applied when the speaker next connects.")
        #expect(reads == ["study", "study"])

        detail.refresh(record: try #require(library.record(for: "study")))
        #expect(reads == ["study", "study"])
    }

    // Pinning the caption to one value, or offering the row on This Mac, turns it red.
    @Test func showInMixerCaptionFollowsTheValueAndLeavesThisMac() throws {
        let (detail, library) = try makeLibraryPane()
        detail.show(record: try #require(library.record(for: "move")))
        #expect(detail.test_showInMixerCaption == "Shown while your Mac can reach it.")
        detail.test_changeVisibility(.always)
        #expect(detail.test_showInMixerCaption == "Shown even when your Mac can\u{2019}t reach it.")
        detail.test_changeVisibility(.hideWhenNotInUse)
        #expect(detail.test_showInMixerCaption == "Shown only while it\u{2019}s in use.")
        detail.show(record: try #require(library.record(for: "mac")))
        #expect(!detail.test_showInMixerRowShown)
    }

    // Hiding the editor for an away speaker, or changing its note, turns it red.
    @Test func anAwaySpeakerKeepsItsEditorAndItsNote() {
        let detail = DeviceDetailViewController(groupController: makeController(),
                                            settings: AppSettings(defaults: isolation.isolatedDefaults))
        detail.show(device: makeDevice(id: "bedroom", name: "Living Room HomePod Pair", isAvailable: false))
        _ = detail.view
        detail.view.setFrameSize(NSSize(width: SurfaceLayout.contentPaneWidth,
                                        height: AppSurfaceController.minimumContentSize.height))
        detail.view.layoutSubtreeIfNeeded()
        #expect(detail.test_eqSectionShown)
        #expect(detail.test_eqEditor.test_bypassNoteText
                == "Changes will be applied when the speaker next connects.")
        var writes = 0
        detail.onSetEQ = { _, _, _ in writes += 1 }
        detail.test_eqEditor.test_dragBass(to: 2)
        #expect(writes == 1, "an away speaker's tone is stored for when it is back")
    }

    // Reordering the summary's parts or dropping the singular band word turns it red.
    @Test func theSummaryNamesWhatIsShaped() {
        var bands = Array(repeating: 0.0, count: DeviceEQ.bandCount)
        bands[0] = 2
        #expect(EqualizerMarkView.summary(DeviceEQ(bandGainsDB: bands)) == "1 band set")
        bands[4] = -1.5
        #expect(EqualizerMarkView.summary(DeviceEQ(bandGainsDB: bands)) == "2 bands set")
        #expect(EqualizerMarkView.summary(DeviceEQ(trebleDB: -2, balance: -0.3))
                == "Treble \u{2212}2 dB, Balance L 30%")
    }

    // Hiding the icon for a flat tone, inking it for a flat one, or dropping the spoken summary turns it red.
    @Test func theHeadingIconIsAlwaysShownAndInkedOnlyForAShapedTone() {
        let detail = makeLoadedPane(device: makeDevice(id: "office"))
        #expect(detail.test_eqMarkShown)
        #expect(!detail.test_eqMarkIsEngaged)
        #expect(detail.test_eqMarkShapedSymbolName == RowAccessorySymbol.equalizerRest)
        #expect(detail.test_eqHeadingSpokenValue == "Flat")
        #expect(!detail.test_resetShown)

        var shaped = makeDevice(id: "office")
        shaped.eq = DeviceEQ(bassDB: 3, loudness: true)
        detail.refresh(device: shaped)
        #expect(detail.test_eqMarkShown)
        #expect(detail.test_eqMarkIsEngaged)
        #expect(detail.test_eqMarkShapedSymbolName == RowAccessorySymbol.equalizerEngaged)
        #expect(detail.test_eqMarkLastFlipEffect == .none, "a snapshot never animates the icon")
        #expect(detail.test_eqMarkLastAnnouncement == nil, "a snapshot never speaks")
        #expect(detail.test_eqHeadingSpokenValue == "Bass 3 dB, Loudness on")
        #expect(detail.test_resetShown)

        detail.onSetEQ = { _, _, _ in }
        detail.test_fireResetClick()
        #expect(detail.test_eqMarkShown)
        #expect(!detail.test_eqMarkIsEngaged)
        #expect(detail.test_eqMarkShapedSymbolName == RowAccessorySymbol.equalizerRest)
        #expect(detail.test_eqHeadingSpokenValue == "Flat")
        #expect(!detail.test_resetShown)

        detail.show(device: makeDevice(id: "local", name: "This Mac", kind: .localMac))
        #expect(!detail.test_eqMarkShown)
    }

    // Animating a scrub's second crossing, skipping the grow going shaped, growing under Reduce Motion, or dropping the announcement turns it red.
    @Test func onlyTheUsersGestureAnimatesTheHeadingIconOncePerGesture() {
        let detail = makeLoadedPane(device: makeDevice(id: "office"))
        detail.onSetEQ = { _, _, _ in }
        detail.test_eqMarkReduceMotionOverride = false
        let editor = detail.test_eqEditor
        editor.test_pointerGestureOverride = false
        editor.test_committedGestureOverride = false

        editor.test_dragBass(to: 3)
        #expect(detail.test_eqMarkLastFlipEffect == .crossFadeAndScale)
        #expect(detail.test_eqMarkLastAnnouncement == "Equalizer shaped")

        editor.test_dragBass(to: 0)
        #expect(detail.test_eqMarkLastFlipEffect == .none, "one effect per gesture")
        editor.test_dragBass(to: 3)
        #expect(detail.test_eqMarkLastFlipEffect == .none, "one effect per gesture")

        editor.test_committedGestureOverride = true
        editor.test_dragBass(to: 3)
        editor.test_committedGestureOverride = false
        editor.test_dragBass(to: 0)
        #expect(detail.test_eqMarkLastFlipEffect == .crossFadeOnly)
        #expect(detail.test_eqMarkLastAnnouncement == "Equalizer flat")

        // Commit at 0 to end that gesture before the Reduce Motion step.
        editor.test_committedGestureOverride = true
        editor.test_dragBass(to: 0)
        detail.test_eqMarkReduceMotionOverride = true
        editor.test_dragBass(to: 3)
        #expect(detail.test_eqMarkLastFlipEffect == .crossFadeOnly, "no grow under Reduce Motion")

        detail.test_fireResetClick()
        #expect(detail.test_eqMarkLastFlipEffect == .crossFadeOnly)
        #expect(detail.test_eqMarkLastAnnouncement == "Equalizer flat")
    }

    // Moving `refreshEQTitleRow(userCaused: true)` back after `onSetEQ` in either EQ delegate method turns it red.
    @Test func aCommittedFlipAnimatesAndSpeaksWhenTheAppRepaintsThePageAtOnce() {
        let base = makeDevice(id: "office")
        let detail = makeLoadedPane(device: base)
        detail.test_eqMarkReduceMotionOverride = false
        // The real app repaints this page inside a committed `onSetEQ`. The
        // icon's last-effect hook resets on every refresh, so it is read as
        // the repaint arrives, before the repaint's own refresh clears it.
        var effectsAtRepaint: [EqualizerMarkView.FlipEffect] = []
        detail.onSetEQ = { [unowned detail] eq, _, committed in
            guard committed else { return }
            effectsAtRepaint.append(detail.test_eqMarkLastFlipEffect)
            var echoed = base
            echoed.eq = eq
            detail.refresh(device: echoed)
        }
        let editor = detail.test_eqEditor
        editor.test_pointerGestureOverride = false
        editor.test_committedGestureOverride = true

        editor.test_dragBass(to: 3)
        #expect(detail.test_eqMarkIsEngaged)
        #expect(detail.test_eqMarkLastAnnouncement == "Equalizer shaped")

        detail.test_fireResetClick()
        #expect(!detail.test_eqMarkIsEngaged)
        #expect(detail.test_eqMarkLastAnnouncement == "Equalizer flat")
        #expect(effectsAtRepaint == [.crossFadeAndScale, .crossFadeOnly])
    }

    private let isolation = TestIsolation(owner: "DeviceDetailViewTests")

    private func tempDirectory() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DeviceDetailViewTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A `GroupController` with an empty, non-persisted `MockBackend` — this
    /// view only ever reads `groupController.groups` (for membership text),
    /// never the backend, so an un-started, fleet-less backend is enough.
    private func makeController() -> GroupController {
        let backend = MockBackend(fleet: [], staggerDiscovery: false, emitsLevels: false, simulatesDropouts: false)
        return GroupController(backend: backend, store: GroupStore(directory: tempDirectory()),
                               routingStore: RoutingStore(directory: isolation.scratchDir),
                               settings: AppSettings(defaults: isolation.isolatedDefaults), loadPersisted: false)
    }

    private func makeDevice(
        id: String = "d1", name: String = "Office", kind: Device.Kind = .generic,
        isAvailable: Bool = true, supportsAirPlay2: Bool = true, volume: Int = 50,
        connectionState: ConnectionState = .off
    ) -> Device {
        Device(id: id, name: name, kind: kind, isAvailable: isAvailable,
              supportsAirPlay2: supportsAirPlay2, volume: volume,
              connectionState: connectionState)
    }

    // MARK: show(device:) basics

    @Test func showSetsShownDeviceID() {
        let detail = DeviceDetailViewController(groupController: makeController(),
                                            settings: AppSettings(defaults: isolation.isolatedDefaults))
        detail.show(device: makeDevice(id: "sonos-move"))
        #expect(detail.test_shownDeviceID == "sonos-move")
    }

    @Test func shownDeviceIDIsNilBeforeFirstShow() {
        let detail = DeviceDetailViewController(groupController: makeController(),
                                            settings: AppSettings(defaults: isolation.isolatedDefaults))
        #expect(detail.test_shownDeviceID == nil)
    }

    // A refresh that keeps the first snapshot's caption turns it red.
    @Test func refreshUpdatesFieldsForTheSameDevice() {
        let detail = DeviceDetailViewController(groupController: makeController(),
                                            settings: AppSettings(defaults: isolation.isolatedDefaults))
        detail.show(device: makeDevice(isAvailable: true))
        #expect(detail.test_subtitleText == "AirPlay Speaker \u{00B7} \(SpeakerPresentationStatus.available.text)")

        detail.refresh(device: makeDevice(isAvailable: false))
        #expect(detail.test_subtitleText == "AirPlay Speaker \u{00B7} Unavailable")
        #expect(detail.test_shownDeviceID == "d1")
    }

    // MARK: The outlined list — the Password row

    // Showing the row without `hasStoredPassword`, or "Forget" not firing `onForgetPassword` with the id, turns it red.
    @Test func passwordRowShowsOnlyWithAStoredPasswordAndForgetReportsTheID() {
        let detail = DeviceDetailViewController(groupController: makeController(),
                                            settings: AppSettings(defaults: isolation.isolatedDefaults))
        detail.show(device: makeDevice())
        #expect(detail.test_passwordCaption == nil)

        var device = makeDevice()
        device.hasStoredPassword = true
        detail.show(device: device)
        #expect(detail.test_passwordCaption == "Saved")

        var forgotten: [String] = []
        detail.onForgetPassword = { forgotten.append($0) }
        detail.test_tapForgetPassword()
        #expect(forgotten == ["d1"])
    }

    // Turns red if `refreshUI` stops titling the row "Pairing" for a code receiver, or keeps that title for a password one.
    @Test func passwordRowReadsPairingForACodeReceiver() {
        let detail = DeviceDetailViewController(groupController: makeController(),
                                            settings: AppSettings(defaults: isolation.isolatedDefaults))
        var code = makeDevice()
        code.airPlayAccess = .onScreenCode
        code.hasStoredPassword = true
        detail.show(device: code)
        #expect(detail.test_passwordCaption == "Saved")
        #expect(detail.test_passwordRowTitle == "Pairing")

        var password = makeDevice()
        password.airPlayAccess = .password
        password.hasStoredPassword = true
        detail.show(device: password)
        #expect(detail.test_passwordRowTitle == "Password")
    }

    // MARK: The caption — kind

    // Swapping two words in `kindText(for:)` turns it red.
    @Test func kindTextForEveryKind() {
        let detail = DeviceDetailViewController(groupController: makeController(),
                                            settings: AppSettings(defaults: isolation.isolatedDefaults))
        let expectations: [(Device.Kind, String)] = [
            (.homePod, "HomePod"),
            (.appleTV, "Apple TV"),
            (.airportExpress, "AirPort Express"),
            (.sonos, "Sonos"),
            (.generic, "AirPlay Speaker"),
            (.bluetooth, "Bluetooth Speaker"),
            (.cast, "Cast Speaker"),
        ]
        for (kind, expected) in expectations {
            detail.show(device: makeDevice(kind: kind))
            #expect(detail.test_subtitleText.hasPrefix(expected + " \u{00B7} "), "kind: \(kind)")
        }
        detail.show(device: makeDevice(kind: .localMac))
        #expect(detail.test_subtitleText == "This Mac")
    }

    // MARK: "Control speaker volume" (Bluetooth only)

    private func detailWithVolumeStore() -> (DeviceDetailViewController, BTHardwareVolumeStore) {
        let store = BTHardwareVolumeStore(directory: tempDirectory())
        let detail = DeviceDetailViewController(groupController: makeController(),
                                            settings: AppSettings(defaults: isolation.isolatedDefaults))
        detail.btHardwareVolumeStore = store
        // The checkbox's target/action is wired in `loadView`; a click before
        // the view exists would silently no-op.
        _ = detail.view
        return (detail, store)
    }

    /// The row is Bluetooth-only: an AirPlay speaker has no hardware volume
    /// this app can drive, so offering the toggle there promises something
    /// that cannot happen.
    @Test func speakerVolumeRowIsBluetoothOnly() {
        let (detail, _) = detailWithVolumeStore()
        detail.show(device: makeDevice(kind: .bluetooth))
        #expect(detail.test_speakerVolumeRowShown)
        detail.show(device: makeDevice(kind: .sonos))
        #expect(detail.test_speakerVolumeRowShown == false)
    }

    /// Default ON, and a click writes through: a checkbox that renders from
    /// nothing, or flips only on screen, is a setting that silently resets.
    @Test func speakerVolumeCheckboxRendersAndWritesTheStore() {
        let (detail, store) = detailWithVolumeStore()
        detail.show(device: makeDevice(id: "bt-1", kind: .bluetooth))
        #expect(detail.test_speakerVolumeEnabled)

        detail.test_clickSpeakerVolumeCheckbox()
        #expect(store.isEnabled(uid: "bt-1") == false)

        detail.show(device: makeDevice(id: "bt-1", kind: .bluetooth))
        #expect(detail.test_speakerVolumeEnabled == false)
    }

    // MARK: "In groups" membership text

    @Test func groupMembershipTextIsNoneWhenDeviceIsInNoGroup() {
        let detail = DeviceDetailViewController(groupController: makeController(),
                                            settings: AppSettings(defaults: isolation.isolatedDefaults))
        detail.show(device: makeDevice(id: "office"))
        #expect(detail.test_groupMembershipText == "None")
    }

    @Test func groupMembershipTextListsEverySavedGroupContainingTheDevice() throws {
        let controller = makeController()
        try controller.saveGroup(Group(id: "g1", name: "Kitchen", memberIDs: ["office", "appletv-lr"],
                                       memberVolumes: ["office": 50, "appletv-lr": 60]))
        try controller.saveGroup(Group(id: "g2", name: "Whole House", memberIDs: ["office"],
                                       memberVolumes: ["office": 50]))
        try controller.saveGroup(Group(id: "g3", name: "Bedroom", memberIDs: ["appletv-lr"],
                                       memberVolumes: ["appletv-lr": 60]))

        let detail = DeviceDetailViewController(groupController: controller,
                                            settings: AppSettings(defaults: isolation.isolatedDefaults))
        detail.show(device: makeDevice(id: "office"))
        #expect(detail.test_groupMembershipText == "Kitchen, Whole House",
                       "only groups this device is a member of, in groupController.groups order")
    }

    @Test func groupMembershipTextUpdatesOnRefreshAfterAMembershipChange() throws {
        let controller = makeController()
        // Seed with a DIFFERENT member so "office" starts as a non-member while
        // the group stays non-empty (an empty group is now rejected).
        try controller.saveGroup(Group(id: "g1", name: "Kitchen", memberIDs: ["living-room"],
                                       memberVolumes: ["living-room": 50]))
        let detail = DeviceDetailViewController(groupController: controller,
                                            settings: AppSettings(defaults: isolation.isolatedDefaults))
        detail.show(device: makeDevice(id: "office"))
        #expect(detail.test_groupMembershipText == "None")

        var group = try #require(controller.groups.first { $0.id == "g1" })
        group.memberIDs = ["office"]
        group.memberVolumes["office"] = 50
        try controller.saveGroup(group)

        detail.refresh(device: makeDevice(id: "office"))
        #expect(detail.test_groupMembershipText == "Kitchen")
    }

    // MARK: The "Groups" membership section — rows, order, empty state

    @Test func groupRowsListEverySavedGroupContainingTheDeviceInSidebarOrder() throws {
        let controller = makeController()
        try controller.saveGroup(Group(id: "g1", name: "Kitchen", memberIDs: ["office", "appletv-lr"],
                                       memberVolumes: ["office": 50, "appletv-lr": 60]))
        try controller.saveGroup(Group(id: "g2", name: "Whole House", memberIDs: ["office"],
                                       memberVolumes: ["office": 50]))
        try controller.saveGroup(Group(id: "g3", name: "Bedroom", memberIDs: ["appletv-lr"],
                                       memberVolumes: ["appletv-lr": 60]))

        let detail = DeviceDetailViewController(groupController: controller,
                                            settings: AppSettings(defaults: isolation.isolatedDefaults))
        _ = detail.view
        detail.show(device: makeDevice(id: "office"))

        #expect(detail.test_groupRowTitles == ["Kitchen", "Whole House"],
                Comment(rawValue: "one row per group this device is in, in groupController.groups order — " +
                "the same order SidebarViewController.reload maps to its Groups section"))
    }

    @Test func groupRowsShowTheEmptyStateRowWhenTheDeviceIsInNoGroup() {
        let detail = DeviceDetailViewController(groupController: makeController(),
                                            settings: AppSettings(defaults: isolation.isolatedDefaults))
        _ = detail.view
        detail.show(device: makeDevice(id: "office"))
        #expect(detail.test_groupRowTitles == ["Not in any scene"],
                "the section stays visible and says so, rather than disappearing")
    }

    @Test func groupRowsRebuildWhenMembershipChanges() throws {
        let controller = makeController()
        try controller.saveGroup(Group(id: "g1", name: "Kitchen", memberIDs: ["living-room"],
                                       memberVolumes: ["living-room": 50]))
        let detail = DeviceDetailViewController(groupController: controller,
                                            settings: AppSettings(defaults: isolation.isolatedDefaults))
        _ = detail.view
        detail.show(device: makeDevice(id: "office"))
        #expect(detail.test_groupRowTitles == ["Not in any scene"])

        var group = try #require(controller.groups.first { $0.id == "g1" })
        group.memberIDs = ["office"]
        group.memberVolumes["office"] = 50
        try controller.saveGroup(group)

        detail.refresh(device: makeDevice(id: "office"))
        #expect(detail.test_groupRowTitles == ["Kitchen"],
                "a rebuild replaces the rows — it never stacks a second set behind the first")
    }

    /// `refreshUI()` runs on every backend event for the app's whole lifetime.
    /// A volume/connection-only change touches nothing a membership row draws,
    /// so it must not throw away and rebuild the rows (and the clicks and
    /// focus riding on them); a group rename still must.
    @Test func groupRowsSkipARebuildWhenNothingTheyRenderChanged() throws {
        let controller = makeController()
        try controller.saveGroup(Group(id: "g1", name: "Kitchen", memberIDs: ["office"],
                                       memberVolumes: ["office": 50]))
        let detail = DeviceDetailViewController(groupController: controller,
                                            settings: AppSettings(defaults: isolation.isolatedDefaults))
        _ = detail.view
        detail.show(device: makeDevice(id: "office"))
        #expect(detail.test_groupRowTitles == ["Kitchen"])
        let baseline = detail.test_groupRowsRebuildCount
        #expect(baseline > 0, "the first show built the rows once")

        detail.refresh(device: makeDevice(id: "office", volume: 80, connectionState: .connected))
        #expect(detail.test_groupRowsRebuildCount == baseline,
                "no membership row shows a volume or a connection state")

        var group = try #require(controller.groups.first { $0.id == "g1" })
        group.name = "Kitchen Speakers"
        try controller.saveGroup(group)
        detail.refresh(device: makeDevice(id: "office"))
        #expect(detail.test_groupRowsRebuildCount == baseline + 1,
                "a rename IS on a membership row, so it rebuilds exactly once")
        #expect(detail.test_groupRowTitles == ["Kitchen Speakers"])
    }

    @Test func selectingAGroupRowReportsThatGroupsID() throws {
        let controller = makeController()
        try controller.saveGroup(Group(id: "g1", name: "Kitchen", memberIDs: ["office"],
                                       memberVolumes: ["office": 50]))
        try controller.saveGroup(Group(id: "g2", name: "Whole House", memberIDs: ["office"],
                                       memberVolumes: ["office": 50]))

        let detail = DeviceDetailViewController(groupController: controller,
                                            settings: AppSettings(defaults: isolation.isolatedDefaults))
        _ = detail.view
        detail.show(device: makeDevice(id: "office"))

        var reported: [String] = []
        detail.onSelectGroup = { reported.append($0) }

        #expect(detail.test_sceneLinkTitles == ["Kitchen", "Whole House"])
        detail.test_selectGroupRow(at: 1)
        #expect(reported == ["g2"], "the row's id, not its position in groupController.groups")

        detail.test_selectGroupRow(at: 0)
        #expect(reported == ["g2", "g1"])
    }

    @Test func theEmptyStateRowIsNotClickable() {
        let detail = DeviceDetailViewController(groupController: makeController(),
                                            settings: AppSettings(defaults: isolation.isolatedDefaults))
        _ = detail.view
        detail.show(device: makeDevice(id: "office"))

        var reported: [String] = []
        detail.onSelectGroup = { reported.append($0) }
        detail.test_selectGroupRow(at: 0)
        detail.test_selectGroupRow(at: 7)

        #expect(reported.isEmpty, "there is nothing to open")
    }

    @Test func theEqualizerCardInsetsTheEditorByCardContentInsetNotVerticalPadding() throws {
        let detail = try laidOutPaneWithOneGroup()

        let card = detail.test_eqSectionFrame
        let editor = detail.test_eqEditorFrame

        // The pane's own view is NOT flipped, so the card's top edge is a
        // LARGER y than the editor's. Half-point tolerance: auto layout snaps
        // frames onto a rounding grid whose pitch varies BETWEEN RUNS of the
        // same binary (`AudioutWindowUI/AGENTS.md`).
        #expect(abs(card.maxY - editor.maxY - GroupsPaneLayout.cardContentInset) < 0.5,
                "the card's top breathes cardContentInset above the editor's first row, not the tighter verticalPadding used by bare row lists")
        #expect(abs(editor.minY - card.minY - GroupsPaneLayout.cardContentInset) < 0.5,
                "…and the same inset below it")
    }

    @Test func aGroupRowsNameStretchesToTheChevronAndTruncatesRatherThanRunningUnderIt() throws {
        let controller = makeController()
        // ~55 characters — far past any realistic column width, so the row has
        // to give way somewhere — and a short one right after it.
        try controller.saveGroup(Group(id: "g1",
                                       name: "Whole House Downstairs Speakers and the Back Patio Pair",
                                       memberIDs: ["office"], memberVolumes: ["office": 50]))
        try controller.saveGroup(Group(id: "g2", name: "Den",
                                       memberIDs: ["office"], memberVolumes: ["office": 50]))
        let detail = DeviceDetailViewController(groupController: controller,
                                            settings: AppSettings(defaults: isolation.isolatedDefaults))
        detail.show(device: makeDevice(id: "office"))
        _ = detail.view
        detail.view.setFrameSize(AppSurfaceController.minimumContentSize)
        detail.view.layoutSubtreeIfNeeded()

        let buttons = detail.test_groupRowButtonFrames
        let chevrons = detail.test_groupRowChevronFrames
        let titles = detail.test_groupRowTitleRects
        #expect(buttons.count == 2)
        #expect(chevrons.count == 2)
        #expect(titles.count == 2)

        let gap = DeviceDetailViewController.test_groupRowChevronGap
        for (row, name) in [(0, "long"), (1, "short")] {
            // `NSButtonCell` fires only when the mouse-UP lands inside the
            // button's OWN frame, so the glyph has to sit INSIDE the button or
            // every click on it is dead however the hit test is routed.
            let glyphMiddle = NSPoint(x: chevrons[row].midX, y: chevrons[row].midY)
            #expect(buttons[row].contains(glyphMiddle),
                    Comment(rawValue: "the \(name) row's chevron sits inside its button, so a click " +
                    "on the glyph opens the group"))
            // Half-point tolerance for the per-run rounding grid, the same
            // reason the slot-order assertions carry one. Never an absolute
            // width.
            #expect(titles[row].maxX <= chevrons[row].minX - gap + 0.5,
                    Comment(rawValue: "the \(name) row's title stops a gap short of the chevron " +
                    "rather than drawing under it"))
        }
    }

    // Laying the scene links side by side again, or letting one run past the list's box or under the "Scenes" title, turns it red.
    @Test func sixSceneLinksStackOnePerLineInsideTheList() throws {
        let controller = makeController()
        for n in 1...6 {
            try controller.saveGroup(Group(id: "g\(n)", name: "Scene \(n)",
                                           memberIDs: ["office"], memberVolumes: ["office": 50]))
        }
        let detail = DeviceDetailViewController(groupController: controller,
                                            settings: AppSettings(defaults: isolation.isolatedDefaults))
        detail.show(device: makeDevice(id: "office"))
        _ = detail.view
        detail.view.setFrameSize(AppSurfaceController.minimumContentSize)
        detail.view.layoutSubtreeIfNeeded()

        let frames = detail.test_groupRowButtonFrames
        #expect(frames.count == 6)
        let list = detail.test_listSectionFrame.insetBy(dx: -0.5, dy: -0.5)
        let title = detail.test_scenesTitleFrame
        for frame in frames {
            #expect(list.contains(frame), "every link sits inside the list's box")
            #expect(frame.minX >= title.maxX, "no link runs under the \"Scenes\" title")
        }
        let sorted = frames.sorted { $0.minY < $1.minY }
        for (upper, lower) in zip(sorted, sorted.dropFirst()) {
            #expect(upper.maxY <= lower.minY + 0.5, "the links stack one per line, never overlapping")
        }
    }

    /// A speaker pane in one saved group, mounted and laid out at the screen's
    /// real content size — the shared setup for the slot-order assertions.
    private func laidOutPaneWithOneGroup() throws -> DeviceDetailViewController {
        let controller = makeController()
        try controller.saveGroup(Group(id: "g1", name: "Kitchen", memberIDs: ["office"],
                                       memberVolumes: ["office": 50]))
        let detail = DeviceDetailViewController(groupController: controller,
                                            settings: AppSettings(defaults: isolation.isolatedDefaults))
        detail.show(device: makeDevice(id: "office"))
        _ = detail.view
        detail.view.setFrameSize(AppSurfaceController.minimumContentSize)
        detail.view.layoutSubtreeIfNeeded()
        return detail
    }

    // MARK: Icon resolution — no injected controller

    @Test func iconSymbolNameFallsBackToKindDefaultWithNoInjectedController() {
        let detail = DeviceDetailViewController(groupController: makeController(),
                                            settings: AppSettings(defaults: isolation.isolatedDefaults))
        detail.show(device: makeDevice(kind: .homePod))
        #expect(detail.test_iconSymbolName == Device.Kind.homePod.symbolName)
    }

    // MARK: Icon resolution — injected controller with/without an override

    @Test func iconSymbolNameUsesKindDefaultWhenControllerHasNoOverride() {
        let iconController = DeviceIconController(store: DeviceIconStore(directory: tempDirectory()), loadPersisted: false)
        let detail = DeviceDetailViewController(groupController: makeController(),
                                            settings: AppSettings(defaults: isolation.isolatedDefaults))
        detail.deviceIconController = iconController

        detail.show(device: makeDevice(kind: .sonos))
        #expect(detail.test_iconSymbolName == Device.Kind.sonos.symbolName)
    }

    @Test func iconSymbolNameUsesOverrideWhenControllerHasOneSet() {
        let iconController = DeviceIconController(store: DeviceIconStore(directory: tempDirectory()), loadPersisted: false)
        let device = makeDevice(kind: .sonos)
        iconController.setSymbolName("airpods", for: device.id)

        let detail = DeviceDetailViewController(groupController: makeController(),
                                            settings: AppSettings(defaults: isolation.isolatedDefaults))
        detail.deviceIconController = iconController
        detail.show(device: device)

        #expect(detail.test_iconSymbolName == "airpods")
    }

    @Test func iconSymbolNameFallsBackToDefaultForAStaleOverride() {
        // The controller only ever persists a valid name (`setSymbolName` is a
        // no-op for an invalid one — DeviceIconResolverTests), so a "stale"
        // override is simulated by writing the store's raw file directly, the
        // same way a symbol removed on a future OS would surface.
        let directory = tempDirectory()
        let store = DeviceIconStore(directory: directory)
        try? store.save(["d1": "definitely.not.a.symbol.zzz"])
        let iconController = DeviceIconController(store: store, loadPersisted: true)

        let detail = DeviceDetailViewController(groupController: makeController(),
                                            settings: AppSettings(defaults: isolation.isolatedDefaults))
        detail.deviceIconController = iconController
        detail.show(device: makeDevice(id: "d1", kind: .appleTV))

        #expect(detail.test_iconSymbolName == Device.Kind.appleTV.symbolName,
                       "a stale override still falls back to the kind default, never a blank glyph")
    }

    // MARK: Icon picker flow — instant-apply through DeviceIconController

    @Test func clickEditIconBuildsAPickerConfiguredWithCurrentOverrideAndKindDefault() {
        let iconController = DeviceIconController(store: DeviceIconStore(directory: tempDirectory()), loadPersisted: false)
        let device = makeDevice(kind: .homePod)
        iconController.setSymbolName("airpods", for: device.id)

        let detail = DeviceDetailViewController(groupController: makeController(),
                                            settings: AppSettings(defaults: isolation.isolatedDefaults))
        detail.deviceIconController = iconController
        detail.show(device: device)

        let picker = detail.test_clickEditIcon()
        #expect(picker != nil)
        #expect(detail.test_picker === picker, "the most recently built picker is retained for further driving")
    }

    @Test func pickingACuratedIconPersistsThroughControllerAndUpdatesTheWell() {
        let iconController = DeviceIconController(store: DeviceIconStore(directory: tempDirectory()), loadPersisted: false)
        let device = makeDevice(kind: .homePod)

        let detail = DeviceDetailViewController(groupController: makeController(),
                                            settings: AppSettings(defaults: isolation.isolatedDefaults))
        detail.deviceIconController = iconController
        detail.show(device: device)
        #expect(detail.test_iconSymbolName == Device.Kind.homePod.symbolName)

        let picker = detail.test_clickEditIcon()
        picker.test_pickCurated("airpods")

        #expect(detail.test_iconSymbolName == "airpods", "instant-apply — no separate Save step")
        #expect(iconController.overrides[device.id] == "airpods")
    }

    @Test func useDefaultResetsTheOverride() {
        let iconController = DeviceIconController(store: DeviceIconStore(directory: tempDirectory()), loadPersisted: false)
        let device = makeDevice(kind: .homePod)
        iconController.setSymbolName("airpods", for: device.id)

        let detail = DeviceDetailViewController(groupController: makeController(),
                                            settings: AppSettings(defaults: isolation.isolatedDefaults))
        detail.deviceIconController = iconController
        detail.show(device: device)
        #expect(detail.test_iconSymbolName == "airpods")

        let picker = detail.test_clickEditIcon()
        picker.test_useDefault()

        #expect(detail.test_iconSymbolName == Device.Kind.homePod.symbolName)
        #expect(iconController.overrides[device.id] == nil)
    }

    @Test func pickingAnIconWithNoInjectedControllerIsANoOp() {
        let device = makeDevice(kind: .sonos)
        let detail = DeviceDetailViewController(groupController: makeController(),
                                            settings: AppSettings(defaults: isolation.isolatedDefaults))
        // No `deviceIconController` assigned — nil-tolerant per `../../AGENTS.md`.
        detail.show(device: device)

        let picker = detail.test_clickEditIcon()
        picker.test_pickCurated("airpods")

        #expect(detail.test_iconSymbolName == Device.Kind.sonos.symbolName,
                       "nothing to write through — the glyph stays at the kind default")
    }

    // MARK: The Equalizer section

    /// Loads the view (the Equalizer's delegate and the "Groups" title's two
    /// alternative top constraints are wired in `loadView`) and shows `device`.
    private func makeLoadedPane(device: Device) -> DeviceDetailViewController {
        let detail = DeviceDetailViewController(groupController: makeController(),
                                            settings: AppSettings(defaults: isolation.isolatedDefaults))
        _ = detail.view
        detail.show(device: device)
        return detail
    }

    @Test func equalizerSectionIsHiddenOnThisMac() {
        let detail = makeLoadedPane(device: makeDevice(id: "local", name: "This Mac", kind: .localMac))
        #expect(!detail.test_eqSectionShown,
                "the Mac is where the audio comes FROM — there is no send to tune")
    }

    @Test func equalizerSectionIsShownOnASpeaker() {
        let detail = makeLoadedPane(device: makeDevice())
        #expect(detail.test_eqSectionShown)
        #expect(detail.test_slotTitles == ["Equalizer"])
    }

    // MARK: The Equalizer section's title

    @Test func eqSectionTitleShowsOnASpeaker() {
        let detail = makeLoadedPane(device: makeDevice())
        #expect(detail.test_eqSectionTitleText == "Equalizer")
    }

    @Test func eqSectionTitleIsNilOnThisMac() {
        let detail = makeLoadedPane(device: makeDevice(id: "local", name: "This Mac", kind: .localMac))
        #expect(detail.test_eqSectionTitleText == nil,
                "hides together with the Equalizer section it titles")
    }

    @Test func eqSectionTitleSitsBetweenTheHeaderAndTheEqualizerCard() {
        let detail = makeLoadedPane(device: makeDevice())
        // The pane's own `view` is NOT flipped, so "below" reads as a SMALLER
        // y here; the half point is the run's rounding grid, nothing else.
        #expect(detail.test_eqSectionTitleFrame.maxY <= detail.test_headerSectionFrame.minY + 0.5,
                "the title sits below the identity band")
        #expect(detail.test_eqSectionFrame.maxY <= detail.test_eqSectionTitleFrame.minY + 0.5,
                "the Equalizer card's own content sits below its title")
    }

    /// A speaker carries two boxes: the Equalizer's `.well` and the outlined
    /// list's `.card`. This Mac keeps the list alone.
    // Adding a third box, or dropping the list's card, turns it red.
    @Test func aSpeakerHasExactlyTheWellAndTheListCard() {
        let detail = makeLoadedPane(device: makeDevice())
        #expect(detail.test_cardFrames.count == 2)

        detail.show(device: makeDevice(id: "local", name: "This Mac", kind: .localMac))
        #expect(detail.test_cardFrames.count == 1, "This Mac has no instrument, so only the list")
        #expect(detail.test_slotTitles.isEmpty)
    }

    /// The Main Audio page carries the same instrument in the same recess.
    /// Left as a `.card` it drew a 1 pt outline around nothing in light,
    /// where `raised` resolves to the pane's own ground.
    @Test func theMainAudioPagesEqualizerIsRecessedToo() {
        let page = MainOutDetailViewController(
            settings: AppSettings(defaults: isolation.isolatedDefaults))
        page.loadViewIfNeeded()
        #expect(page.test_eqSectionIsRecessed)
    }

    // Dropping the Main Audio heading's icon state or its spoken summary turns it red.
    @Test func theMainAudioHeadingIsInkedAndSpokenLikeTheSpeakerPages() {
        let page = MainOutDetailViewController(
            settings: AppSettings(defaults: isolation.isolatedDefaults))
        page.loadViewIfNeeded()
        #expect(!page.test_eqMarkIsEngaged)
        #expect(page.test_eqMarkShapedSymbolName == RowAccessorySymbol.equalizerRest)
        #expect(page.test_eqHeadingSpokenValue == "Flat")
        page.show(eq: DeviceEQ(bassDB: 3, loudness: true))
        #expect(page.test_eqMarkIsEngaged)
        #expect(page.test_eqMarkShapedSymbolName == RowAccessorySymbol.equalizerEngaged)
        #expect(page.test_eqMarkLastFlipEffect == .none, "a snapshot never animates the icon")
        #expect(page.test_eqHeadingSpokenValue == "Bass 3 dB, Loudness on")
        page.show(eq: .flat)
        #expect(!page.test_eqMarkIsEngaged)
        #expect(page.test_eqHeadingSpokenValue == "Flat")
    }

    /// Proves `settings:` actually threads from the host's `init` down to the
    /// editor it builds, rather than each falling back to its own default
    /// `AppSettings()` (which would read `.standard`): a store that already
    /// has the Advanced fold expanded produces a pane whose editor opens
    /// expanded, and an untouched store produces one that opens collapsed.
    @Test func eqAdvancedExpandedThreadsFromInjectedSettings() {
        AppSettings(defaults: isolation.isolatedDefaults).eqAdvancedExpanded = true
        let expandedPane = DeviceDetailViewController(groupController: makeController(),
                                                       settings: AppSettings(defaults: isolation.isolatedDefaults))
        #expect(expandedPane.test_eqEditor.test_advancedExpanded == true)

        let freshStore = TestIsolation(owner: "DeviceDetailViewTests-fresh")
        let freshPane = DeviceDetailViewController(groupController: makeController(),
                                                    settings: AppSettings(defaults: freshStore.isolatedDefaults))
        #expect(freshPane.test_eqEditor.test_advancedExpanded == false)
    }

    @Test func bypassSentencesComeFromTheSnapshot() {
        var device = makeDevice()
        device.eqBypassReason = .streamBudget
        let detail = makeLoadedPane(device: device)
        #expect(detail.test_eqEditor.test_bypassNoteText
                == "Not applied. Too many speakers are streaming at once for this one to get its own EQ.")

        device.eqBypassReason = .perAppRouting
        detail.refresh(device: device)
        #expect(detail.test_eqEditor.test_bypassNoteText
                == "Not applied. An app playing straight to this speaker skips EQ; switch it to \u{201C}Follows main output\u{201D} to use it.")
    }

    @Test func aScrubAppliesAndAMouseUpCommits() {
        let detail = makeLoadedPane(device: makeDevice(id: "office"))
        var reported: [(DeviceEQ, String, Bool)] = []
        detail.onSetEQ = { eq, id, committed in reported.append((eq, id, committed)) }

        detail.test_eqEditor.test_committedGestureOverride = false
        detail.test_eqEditor.test_dragBass(to: 5)
        #expect(reported.last?.0.bassDB == 5)
        #expect(reported.last?.1 == "office")
        #expect(reported.last?.2 == false)

        detail.test_eqEditor.test_committedGestureOverride = true
        detail.test_eqEditor.test_dragBass(to: 5)
        #expect(reported.last?.2 == true)
    }

    @Test func resetCommitsFlatInOneAction() {
        let detail = makeLoadedPane(device: makeDevice(id: "office"))
        detail.test_eqEditor.test_committedGestureOverride = true
        detail.test_eqEditor.test_dragBass(to: 5)

        var reported: [(DeviceEQ, String, Bool)] = []
        detail.onSetEQ = { eq, id, committed in reported.append((eq, id, committed)) }
        detail.test_fireResetClick()

        #expect(reported.count == 1, "Reset is ONE action, not one per stage")
        #expect(reported.last?.0 == .flat)
        #expect(reported.last?.2 == true)
    }

    /// Reset now sits on the "Equalizer" title line, trailing-aligned to the
    /// same content edge the editor itself trails to — not inside the editor.
    @Test func resetSitsOnTheEqualizerTitleLine() {
        let detail = makeShownThenLoadedPane(device: makeDevice())
        let reset = detail.test_eqResetButtonFrame
        let titleAlign = detail.test_eqSectionTitleAlignmentFrame
        #expect(abs(reset.midY - titleAlign.midY) <= 0.5)
        #expect(abs(reset.maxX - detail.test_eqEditorFrame.maxX) <= 0.5)
    }

    /// This Mac has no send to tune, so the Reset button hides with the slot.
    @Test func resetIsHiddenOnThisMac() {
        let detail = makeLoadedPane(device: makeDevice(id: "local", name: "This Mac", kind: .localMac))
        #expect(detail.test_resetShown == false)
    }

    @Test func curveTracksTheEditor() {
        let detail = makeLoadedPane(device: makeDevice())
        #expect(detail.test_eqEditor.test_curve.test_plan.state == .flat)

        detail.test_eqEditor.test_committedGestureOverride = true
        detail.test_eqEditor.test_dragBass(to: 6)
        #expect(detail.test_eqEditor.test_curve.test_plan.state == .shaped,
                "the picture and the controls read the same model")
    }

    // MARK: First load — shown BEFORE mounted (the live order)

    /// Mirrors what `MixerWindowController.showDetail` really does: it calls
    /// `show(device:)` and swaps the pane in AFTERWARDS, so the first
    /// `refreshUI()` runs while the hint's two alternative top pins are still
    /// nil. `makeLoadedPane` forces the view first and can never catch that.
    /// No window is involved — the pane is laid out at the Groups screen's
    /// content size directly, so nothing can appear on screen.
    private func makeShownThenLoadedPane(device: Device) -> DeviceDetailViewController {
        let detail = DeviceDetailViewController(groupController: makeController(),
                                            settings: AppSettings(defaults: isolation.isolatedDefaults))
        detail.show(device: device)
        _ = detail.view
        // The fixed frame's floor; only the width matters here.
        detail.view.setFrameSize(AppSurfaceController.minimumContentSize)
        detail.view.layoutSubtreeIfNeeded()
        return detail
    }

    /// The scroll document's laid-out height — what collapses when the list
    /// has no top pin, since the list ties the column's bottom.
    private func documentHeight(_ detail: DeviceDetailViewController) -> CGFloat {
        let scroll = detail.view.subviews.compactMap { $0 as? NSScrollView }.first
        return scroll?.documentView?.frame.height ?? 0
    }

    // Leaving the list without a top pin, or pinning it under the header instead of the Equalizer well, on a speaker shown before its pane loads turns it red.
    @Test func aSpeakerPaneShownBeforeItIsMountedPutsTheListUnderTheEqualizer() {
        let detail = makeShownThenLoadedPane(device: makeDevice())

        #expect(detail.test_eqSectionShown)
        // The pane's own view is NOT flipped, so "below" is a SMALLER y.
        #expect(detail.test_listSectionFrame.maxY <= detail.test_eqSectionFrame.minY + 0.5,
                "the list sits under the Equalizer well, what precedes it on a speaker")

        let slots = detail.test_headerSectionFrame.height + detail.test_eqSectionFrame.height
            + detail.test_listSectionFrame.height
        #expect(documentHeight(detail) > slots,
                "the document holds the whole stack — a collapsed one is shorter than its own slots")
    }

    // Leaving the list without a top pin when the pane is shown before it loads turns it red.
    @Test func aThisMacPaneShownBeforeItIsMountedPutsTheListDirectlyUnderTheHeader() {
        let detail = makeShownThenLoadedPane(
            device: makeDevice(id: "local", name: "This Mac", kind: .localMac))

        #expect(!detail.test_eqSectionShown)
        #expect(detail.test_listSectionFrame.maxY <= detail.test_headerSectionFrame.minY + 0.5,
                "with the Equalizer gone, the list closes up under the identity band")

        let slots = detail.test_headerSectionFrame.height + detail.test_listSectionFrame.height
        #expect(documentHeight(detail) > slots)
    }

    // MARK: The in-flight scrub cache

    @Test func aScrubSurvivesASnapshotAndTheCommitHandsTheTruthBack() {
        let detail = makeLoadedPane(device: makeDevice(id: "office"))

        // Mid-drag: a snapshot carrying the OLD value must not rewind the slider.
        detail.test_eqEditor.test_committedGestureOverride = false
        detail.test_eqEditor.test_dragBass(to: 5)
        detail.refresh(device: makeDevice(id: "office"))
        #expect(detail.test_eqEditor.currentEQ.bassDB == 5,
                "a snapshot arriving mid-gesture can't yank the slider out from under the pointer")

        // Committed: the entry is now AWAITING ITS OWN ECHO. A STALE snapshot
        // already queued from before the commit — even flat — must not replay
        // the drag backward; only a snapshot matching the committed value
        // releases the cache.
        detail.test_eqEditor.test_committedGestureOverride = true
        detail.test_eqEditor.test_dragBass(to: 5)
        var flat = makeDevice(id: "office")
        flat.eq = .flat
        detail.refresh(device: flat)
        #expect(detail.test_eqEditor.currentEQ.bassDB == 5,
                "a stale snapshot queued before the commit must not replay the drag on the knob")

        // The committed value's OWN echo arrives: it renders (unsurprising —
        // it already matched) AND releases the cache in the same beat.
        var echoed = makeDevice(id: "office")
        echoed.eq = DeviceEQ(bassDB: 5)
        detail.refresh(device: echoed)
        #expect(detail.test_eqEditor.currentEQ.bassDB == 5)

        // Proof the cache is actually gone: a LATER flat snapshot now renders
        // flat, where a still-cached entry would have kept showing 5 forever.
        detail.refresh(device: flat)
        #expect(detail.test_eqEditor.currentEQ.bassDB == 0,
                Comment(rawValue: "kept past the echo the cache lies forever — the pane would show a shaped " +
                "curve for the rest of the session while the audio stayed flat"))
    }

    @Test func resetAlsoHandsTheTruthBackToTheSnapshot() {
        let detail = makeLoadedPane(device: makeDevice(id: "office"))
        detail.test_eqEditor.test_committedGestureOverride = true
        detail.test_eqEditor.test_dragBass(to: 5)
        detail.test_fireResetClick()

        // Reset's own committed value is flat — a matching flat echo is what
        // releases the cache, same rule as any other committed gesture.
        var flat = makeDevice(id: "office")
        flat.eq = .flat
        detail.refresh(device: flat)
        #expect(detail.test_eqEditor.currentEQ.bassDB == 0)

        var shaped = makeDevice(id: "office")
        shaped.eq = DeviceEQ(bassDB: 3)
        detail.refresh(device: shaped)
        #expect(detail.test_eqEditor.currentEQ.bassDB == 3,
                "Reset released its cache on the matching echo — a later snapshot is free to render again")
    }

    // MARK: The facts are copyable (P3-3)

    /// A name you cannot copy is a name you have to retype. Still a label,
    /// never editable.
    // Making the name label unselectable turns it red.
    @Test func theDeviceNameIsSelectable() throws {
        let detail = makeLoadedPane(device: makeDevice(id: "office", name: "Office"))
        let matches = detail.view.descendantTextFields().filter { $0.stringValue == "Office" }
        #expect(!matches.isEmpty)
        for field in matches {
            #expect(field.isSelectable)
            #expect(!field.isEditable, "…and still a label, not an editable field")
        }
    }

    @Test func detailPaneScrolls() {
        let detail = makeLoadedPane(device: makeDevice())
        #expect(detail.test_hasScrollView,
                "the Equalizer's Advanced fold exceeds the screen's budget, and the window can't grow (roadmap 039)")
    }

    // MARK: Hover scrim headless test hook

    @Test func setOverlayVisibleDoesNotCrashHeadless() {
        let detail = DeviceDetailViewController(groupController: makeController(),
                                            settings: AppSettings(defaults: isolation.isolatedDefaults))
        detail.show(device: makeDevice())
        detail.test_setOverlayVisible(true)
        detail.test_setOverlayVisible(false)
        // No assertion beyond "didn't crash" — the scrim's layer state isn't
        // exposed, and this is exercised visually by the live snapshot tool.
    }
}

private extension NSView {
    /// Every `NSTextField` in this view's subtree, for asserting on labels
    /// the pane builds internally and exposes no seam for.
    func descendantTextFields() -> [NSTextField] {
        var result: [NSTextField] = []
        if let field = self as? NSTextField { result.append(field) }
        for sub in subviews { result.append(contentsOf: sub.descendantTextFields()) }
        return result
    }
}
