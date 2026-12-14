// SPDX-License-Identifier: GPL-2.0-or-later

import Testing
import AppKit
import Foundation
@testable import AudioutCore
@testable import AudioutSharedUI
@testable import AudioutWindowUI

/// The group editor's membership rows: what a click lands on, and whether an
/// edit made there reaches the card overview.
@MainActor
struct GroupEditorClickTargetTests {
    private let isolation = TestIsolation(owner: "GroupEditorClickTargetTests")

    // Dropping absent IDs from candidates prevents removing missing members while retaining a nonempty scene.
    @Test func missingMemberRemovalKeepsFinalMemberAndVisibilitySeparate() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let backend = MockBackend(fleet: [])
        let groups = GroupController(backend: backend, store: GroupStore(directory: directory),
                                     routingStore: RoutingStore(directory: directory),
                                     settings: AppSettings(defaults: isolation.isolatedDefaults), loadPersisted: false)
        let bt = Device(id: "bt", name: "Bluetooth", kind: .bluetooth, isAvailable: false)
        let scene = Group(id: "g", name: "Scene", memberIDs: ["bt", "missing"], memberVolumes: [:])
        try groups.saveGroup(scene)
        let library = SpeakerLibraryController(loadPersisted: false)
        library.update(liveDevices: [bt], groups: [scene])
        library.setVisibility(.hideWhenNotInUse, for: "bt")
        let pane = GroupEditorViewController(groupController: groups)
        pane.speakerLibrary = library
        pane.loadViewIfNeeded()
        pane.show(groupID: "g", devices: [bt])
        #expect(pane.test_candidateDeviceIDs.contains("missing"))
        #expect(pane.test_presentationText(for: "bt") == "Not connected")
        #expect(pane.test_reassuranceText == "Changes are saved as you go.")
        pane.test_setMembership(false, for: "missing")
        #expect(groups.groups.first?.memberIDs == ["bt"])
        #expect(library.visibility(for: "bt") == .hideWhenNotInUse)
        pane.test_setMembership(true, for: "missing")
        pane.test_setMembership(false, for: "bt")
        #expect(groups.groups.first?.memberIDs == ["missing"])
        #expect(!pane.test_isMembershipRowEnabled(for: "missing"))
        #expect(pane.test_deleteButtonVisible)
        pane.test_setMembership(false, for: "missing")
        #expect(groups.groups.first?.memberIDs == ["missing"])
        #expect(groups.activeGroupID == nil)
    }

    // Turns red when the membership row reads availability from discovery alone, dimming a connected Cast member or captioning it unavailable.
    @Test func connectedCastMemberUsesSharedAvailabilityInDrawnNode() throws {
        let device = Device(id: "cast", name: "Cast", kind: .cast, isAvailable: false,
                            connectionState: .connected)
        let library = SpeakerLibraryController(loadPersisted: false)
        library.update(liveDevices: [device], groups: [])
        let row = MembershipRowView(device: device, checked: true, surface: .warmPane)
        row.applyPresentation(try #require(library.record(for: device.id)))
        #expect(!row.test_isDimmed)
        #expect(row.test_presentationText == "")
    }

    private func warmRow() -> MembershipRowView {
        let device = Device(id: "d1", name: "Speaker", kind: .sonos,
                            isAvailable: true, volume: 50)
        let row = MembershipRowView(device: device, checked: false, surface: .warmPane)
        row.frame = NSRect(x: 0, y: 0, width: 320, height: MembershipRowView.rowHeight)
        row.layoutSubtreeIfNeeded()
        return row
    }

    /// The rail node and the name are ONE click target (live report: the name
    /// toggled membership and the node looked dead). The invisible checkbox's
    /// own frame is narrower than the drawn disc, so a click aimed at the node
    /// used to land on the button or the row depending on a boundary the user
    /// cannot see. Every hit now resolves to the row, which runs the same
    /// `performToggle` the checkbox does.
    @Test func theNodeAndTheNameAreTheSameClickTarget() {
        let row = warmRow()
        let midY = row.bounds.midY
        let node = row.hitTest(NSPoint(x: PopoverColumnGrid.railGutterCenterX, y: midY))
        let name = row.hitTest(NSPoint(x: 200, y: midY))
        #expect(node === row, "a click on the rail node reaches the row")
        #expect(name === row, "so does a click on the name")
    }

    /// The stock sheet keeps AppKit's own hit-testing: its checkbox is visible
    /// and the row is not an affordance.
    @Test func theSystemSheetRowKeepsStockHitTesting() {
        let device = Device(id: "d1", name: "Speaker", kind: .sonos,
                            isAvailable: true, volume: 50)
        let row = MembershipRowView(device: device, checked: false, surface: .systemSheet)
        row.frame = NSRect(x: 0, y: 0, width: 320, height: MembershipRowView.rowHeight)
        row.layoutSubtreeIfNeeded()
        // Its checkbox sits at the leading edge and takes its own clicks.
        let hit = row.hitTest(NSPoint(x: 4, y: row.bounds.midY))
        #expect(hit is NSButton, "the stock row's visible checkbox is the click target")
    }

    // MARK: Scene page sections

    // Turns red when `SceneSpeakerSections.partition` sends an offline member to "Not connected" or reorders ids.
    @Test func partitionKeepsOfflineMembersInSceneAndSplitsOthersByAvailability() {
        let offline: Set<String> = ["m2", "n2"]
        let sections = SceneSpeakerSections.partition(
            ["n1", "m1", "n2", "m2", "n3"], members: ["m1", "m2"],
            isAvailable: { !offline.contains($0) })
        #expect(sections[.inScene] == ["m1", "m2"])
        #expect(sections[.available] == ["n1", "n3"])
        #expect(sections[.notConnected] == ["n2"])
    }

    // Turns red when `SceneSpeakerSections.visible` changes the 4-row limit or the toggle titles.
    @Test func sectionShowsFourRowsUntilExpanded() {
        let four = SceneSpeakerSections.visible(["a", "b", "c", "d"], expanded: false)
        #expect(four.items == ["a", "b", "c", "d"])
        #expect(four.toggleTitle == nil)
        let five = ["a", "b", "c", "d", "e"]
        let collapsed = SceneSpeakerSections.visible(five, expanded: false)
        #expect(collapsed.items == ["a", "b", "c", "d"])
        #expect(collapsed.toggleTitle == "See all 5")
        let expanded = SceneSpeakerSections.visible(five, expanded: true)
        #expect(expanded.items == five)
        #expect(expanded.toggleTitle == "Show fewer")
    }

    private func makeSectionEditor(devices: [Device], members: [String]) throws -> GroupEditorViewController {
        let directory = isolation.scratchDir.appendingPathComponent(UUID().uuidString)
        let groups = GroupController(backend: MockBackend(fleet: []), store: GroupStore(directory: directory),
                                     routingStore: RoutingStore(directory: directory),
                                     settings: AppSettings(defaults: isolation.isolatedDefaults), loadPersisted: false)
        let scene = Group(id: "g", name: "Scene", memberIDs: members, memberVolumes: [:])
        try groups.saveGroup(scene)
        let library = SpeakerLibraryController(loadPersisted: false)
        library.update(liveDevices: devices, groups: [scene])
        let pane = GroupEditorViewController(groupController: groups)
        pane.speakerLibrary = library
        pane.loadViewIfNeeded()
        pane.show(groupID: "g", devices: devices)
        return pane
    }

    private let member = Device(id: "m", name: "Member", kind: .sonos, isAvailable: true)

    // Turns red when the scene page stops capping "Available" at 4 rows or expanding it disturbs another section.
    @Test func availableSectionShowsFourRowsUntilSeeAll() throws {
        let available = (1...6).map { Device(id: "a\($0)", name: "Speaker \($0)", kind: .sonos, isAvailable: true) }
        let offline = Device(id: "u", name: "Offline", kind: .bluetooth, isAvailable: false)
        let pane = try makeSectionEditor(devices: [member] + available + [offline], members: ["m"])
        let order = pane.test_candidateDeviceIDs.filter { $0.hasPrefix("a") }
        #expect(order.count == 6)
        let inScene = pane.test_sectionRowIDs(.inScene)
        let notConnected = pane.test_sectionRowIDs(.notConnected)
        #expect(pane.test_sectionRowIDs(.available) == Array(order.prefix(4)))
        #expect(pane.test_sectionCountText(.available) == "6")
        #expect(pane.test_sectionToggleTitle(.available) == "See all 6")
        pane.test_toggleSection(.available)
        #expect(pane.test_sectionRowIDs(.available) == order)
        #expect(pane.test_sectionToggleTitle(.available) == "Show fewer")
        #expect(pane.test_sectionRowIDs(.inScene) == inScene)
        #expect(pane.test_sectionRowIDs(.notConnected) == notConnected)
        #expect(inScene == ["m"])
        #expect(notConnected == ["u"])
    }

    // Turns red when a membership toggle stops moving the row into the section its new membership belongs to.
    @Test func togglingMembershipMovesTheRowBetweenSections() throws {
        let headphones = Device(id: "x", name: "Headphones", kind: .bluetooth, isAvailable: false)
        let kitchen = Device(id: "a1", name: "Kitchen", kind: .sonos, isAvailable: true)
        let pane = try makeSectionEditor(devices: [member, headphones, kitchen], members: ["m", "x"])
        #expect(pane.test_sectionRowIDs(.available) == ["a1"])
        pane.test_setMembership(true, for: "a1")
        #expect(pane.test_sectionRowIDs(.inScene).contains("a1"))
        #expect(!pane.test_sectionRowIDs(.available).contains("a1"))
        pane.test_setMembership(false, for: "x")
        #expect(pane.test_sectionRowIDs(.notConnected) == ["x"])
        #expect(!pane.test_sectionRowIDs(.inScene).contains("x"))
    }

    // Removing the focus hand-back from `rebuildCandidates` turns it red: the moved row's checkbox loses focus to the window.
    @Test func tickingARowThatChangesSectionKeepsFocusOnItsCheckbox() throws {
        let kitchen = Device(id: "a1", name: "Kitchen", kind: .sonos, isAvailable: true)
        let pane = try makeSectionEditor(devices: [member, kitchen], members: ["m"])
        // Never ordered front, so nothing reaches the screen.
        let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 600),
                            styleMask: [.borderless], backing: .buffered, defer: true)
        host.contentView = pane.view
        host.contentView?.layoutSubtreeIfNeeded()
        defer { host.makeFirstResponder(nil) }
        let row = try #require(pane.test_membershipRow(for: "a1"))
        let checkbox = try #require(row.subviews.lazy.compactMap { $0 as? NSButton }.first)
        host.makeFirstResponder(checkbox)
        try #require(host.firstResponder === checkbox)
        pane.test_setMembership(true, for: "a1")
        #expect(pane.test_sectionRowIDs(.inScene).contains("a1"))
        #expect(host.firstResponder === checkbox)
    }

    // Removing the expand step from `rebuildCandidates`, or running it without keyboard focus, turns it red: the focused row lands unmounted past "See all", or a mouse untick expands the section.
    @Test func untickingAFocusedRowPastACollapsedSectionsLimitExpandsIt() throws {
        let available = (1...5).map { Device(id: "a\($0)", name: "Speaker \($0)", kind: .sonos, isAvailable: true) }
        let focused = Device(id: "f", name: "Zone 1", kind: .sonos, isAvailable: true)
        let clicked = Device(id: "g", name: "Zone 2", kind: .sonos, isAvailable: true)
        let pane = try makeSectionEditor(devices: [member] + available + [focused, clicked], members: ["m", "f", "g"])
        let order = pane.test_candidateDeviceIDs.filter { $0 != "m" }
        try #require((order.firstIndex(of: "f") ?? -1) >= SceneSpeakerSections.rowLimit
                     && (order.firstIndex(of: "g") ?? -1) >= SceneSpeakerSections.rowLimit)
        // Never ordered front, so nothing reaches the screen.
        let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 600),
                            styleMask: [.borderless], backing: .buffered, defer: true)
        host.contentView = pane.view
        host.contentView?.layoutSubtreeIfNeeded()
        defer { host.makeFirstResponder(nil) }
        #expect(pane.test_sectionToggleTitle(.available) == "See all 5")

        pane.test_setMembership(false, for: "g")
        #expect(pane.test_sectionToggleTitle(.available) == "See all 6")
        #expect(!pane.test_sectionRowIDs(.available).contains("g"))

        let row = try #require(pane.test_membershipRow(for: "f"))
        let checkbox = try #require(row.subviews.lazy.compactMap { $0 as? NSButton }.first)
        host.makeFirstResponder(checkbox)
        try #require(host.firstResponder === checkbox)
        pane.test_setMembership(false, for: "f")
        #expect(pane.test_sectionToggleTitle(.available) == "Show fewer")
        #expect(pane.test_sectionRowIDs(.available).contains("f"))
        #expect(host.firstResponder === checkbox)
    }

    // Restoring focus only inside the toggled row, instead of any row in `rebuildCandidates`, turns it red: Kitchen's checkbox loses focus when Office leaves its section.
    @Test func togglingAnotherRowKeepsFocusOnARemountedRow() throws {
        let kitchen = Device(id: "a1", name: "Kitchen", kind: .sonos, isAvailable: true)
        let office = Device(id: "a2", name: "Office", kind: .sonos, isAvailable: true)
        let pane = try makeSectionEditor(devices: [member, kitchen, office], members: ["m"])
        // Never ordered front, so nothing reaches the screen.
        let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 600),
                            styleMask: [.borderless], backing: .buffered, defer: true)
        host.contentView = pane.view
        host.contentView?.layoutSubtreeIfNeeded()
        defer { host.makeFirstResponder(nil) }
        let row = try #require(pane.test_membershipRow(for: "a1"))
        let checkbox = try #require(row.subviews.lazy.compactMap { $0 as? NSButton }.first)
        host.makeFirstResponder(checkbox)
        try #require(host.firstResponder === checkbox)
        pane.test_setMembership(true, for: "a2")
        #expect(pane.test_sectionRowIDs(.available) == ["a1"])
        #expect(host.firstResponder === checkbox)
    }

    // Turns red when `SceneSpeakerSectionView.apply` stops hiding a section that has no speakers.
    @Test func aSectionWithNoSpeakersIsHidden() throws {
        let kitchen = Device(id: "a1", name: "Kitchen", kind: .sonos, isAvailable: true)
        let pane = try makeSectionEditor(devices: [member, kitchen], members: ["m"])
        #expect(pane.test_sectionIsHidden(.notConnected))
        #expect(!pane.test_sectionIsHidden(.inScene))
        #expect(!pane.test_sectionIsHidden(.available))
    }

    // Turns red when "Not connected" rows keep their trailing status text, or an offline member loses it.
    @Test func notConnectedRowsDropTheStatusTextOfflineMembersKeep() throws {
        let headphones = Device(id: "x", name: "Headphones", kind: .bluetooth, isAvailable: false)
        let offline = Device(id: "u", name: "Offline", kind: .bluetooth, isAvailable: false)
        let pane = try makeSectionEditor(devices: [member, headphones, offline], members: ["m", "x"])
        #expect(pane.test_sectionRowIDs(.notConnected) == ["u"])
        let nonMemberRow = try #require(pane.test_membershipRow(for: "u") as? MembershipRowView)
        #expect(!nonMemberRow.test_statusCaptionVisible)
        #expect(pane.test_sectionRowIDs(.inScene).contains("x"))
        let memberRow = try #require(pane.test_membershipRow(for: "x") as? MembershipRowView)
        #expect(memberRow.test_statusCaptionVisible)
        #expect(pane.test_presentationText(for: "x") == "Not connected")
    }
}
