// SPDX-License-Identifier: GPL-2.0-or-later

import AppKit
import Testing
@testable import AudioutSharedUI
@testable import AudioutWindowUI

@MainActor
@Suite final class ScenesSidebarViewControllerTests: IsolatedSuite {
    private func makeSidebar() -> ScenesSidebarViewController {
        let sidebar = ScenesSidebarViewController()
        sidebar.loadView()
        sidebar.view.frame = NSRect(x: 0, y: 0, width: 210, height: 400)
        return sidebar
    }

    private func rows() -> [ScenesSidebarViewController.SceneRow] {
        [.init(id: "k", name: "Kitchen", symbolName: "rectangle.3.group", memberCount: 2),
         .init(id: "a", name: "Attic", symbolName: "rectangle.3.group", memberCount: 1)]
    }

    // Removing name sorting or singular count formatting turns it red.
    @Test func rowsSortByNameAndCarryCounts() {
        let sidebar = makeSidebar()
        sidebar.reload(scenes: rows())
        #expect(sidebar.test_rowIDs == ["a", "k"])
        #expect(sidebar.test_rowCaption(id: "a") == "1 speaker")
        #expect(sidebar.test_rowCaption(id: "k") == "2 speakers")
    }

    // Removing the empty placeholder or retaining stale scene rows turns it red.
    @Test func emptyReloadShowsOnlyThePlaceholder() {
        let sidebar = makeSidebar()
        sidebar.reload(scenes: rows())
        sidebar.reload(scenes: [])
        #expect(sidebar.test_hasPlaceholderRow)
        #expect(sidebar.test_rowIDs.isEmpty)
        #expect(sidebar.test_filteredSelection(ofRows: IndexSet(integer: 1)).isEmpty)
    }

    // Dropping or duplicating the row selection callback turns it red.
    @Test func sceneSelectionReportsItsIDOnce() {
        let sidebar = makeSidebar()
        sidebar.reload(scenes: rows())
        var selected: [String] = []
        sidebar.onSelect = { selected.append($0) }
        sidebar.test_select(sceneID: "k")
        #expect(selected == ["k"])
        #expect(sidebar.selectedSceneID == "k")
    }

    // Allowing an empty selection or selecting the section header turns it red.
    @Test func selectionNeverClearsOrAdmitsTheHeader() {
        let sidebar = makeSidebar()
        sidebar.reload(scenes: rows())
        sidebar.test_select(sceneID: "a")
        #expect(sidebar.test_filteredSelection(ofRows: []) == IndexSet(integer: 1))
        #expect(!sidebar.test_filteredSelection(ofRows: IndexSet(integer: 0)).contains(0))
    }

    // Adding a menu action or offering a scene action on the header turns it red.
    @Test func theSceneMenuHasOnlyRenameAndDelete() {
        let sidebar = makeSidebar()
        sidebar.reload(scenes: rows())
        #expect(sidebar.test_contextMenuItems(for: "a") == ["Rename…", "Delete scene…"])
        #expect(sidebar.test_contextMenuItems(for: "no-scene").isEmpty)
    }

    // Disconnecting Command-N from the add callback turns it red.
    @Test func commandNCreatesAScene() {
        let sidebar = makeSidebar()
        var adds = 0
        sidebar.onAddScene = { adds += 1 }
        #expect(sidebar.test_performCmdN())
        #expect(adds == 1)
    }

    // Sending Command-Delete to a different scene or dropping it turns it red.
    @Test func commandDeleteRequestsTheSelectedScene() {
        let sidebar = makeSidebar()
        sidebar.reload(scenes: rows())
        sidebar.test_select(sceneID: "k")
        var deleted: [String] = []
        sidebar.onRequestDelete = { deleted.append($0) }
        sidebar.test_pressCommandDelete()
        #expect(deleted == ["k"])
    }

    // Dropping Return's rename callback or sending the first row instead turns it red.
    @Test func returnRequestsRenameForTheSelectedScene() {
        let sidebar = makeSidebar()
        sidebar.reload(scenes: rows())
        sidebar.test_select(sceneID: "k")
        var renamed: [String] = []
        sidebar.onRequestRename = { renamed.append($0) }
        sidebar.test_pressReturn()
        #expect(renamed == ["k"])
    }

    // Leaving the name, glyph or caption on resting ink under the selection pill turns it red.
    @Test func selectedRowInksFollowThePill() throws {
        let sidebar = makeSidebar()
        sidebar.reload(scenes: rows())
        sidebar.test_select(sceneID: "a")
        let cell = try #require(sidebar.test_rowCell(id: "a"))
        let row = try #require(sidebar.test_rowView(id: "a"))
        let inks = { [cell.nameLabel.textColor, cell.imageView?.contentTintColor, cell.statusLabel.textColor] }
        row.isEmphasized = true
        #expect(inks() == Array(repeating: NSColor.alternateSelectedControlTextColor, count: 3))
        row.isEmphasized = false
        #expect(inks() == Array(repeating: Tokens.Color.label, count: 3))
    }

    // Adding a group identity glow to a native sidebar row turns it red.
    @Test func sceneRowsHaveNoIdentityGlow() throws {
        let sidebar = makeSidebar()
        sidebar.reload(scenes: rows())
        let cell = try #require(sidebar.test_rowCell(id: "a"))
        #expect(!cell.subviews.contains { $0 is GroupIdentityGlowView })
    }

    // Rebuilding unchanged row IDs prevents their count animation and turns it red.
    @Test func aCountChangeKeepsTheExistingCell() throws {
        let sidebar = makeSidebar()
        sidebar.reload(scenes: rows())
        let cell = try #require(sidebar.test_rowCell(id: "a"))
        var changed = rows()
        changed[1] = .init(id: "a", name: "Attic", symbolName: "rectangle.3.group", memberCount: 3)
        sidebar.reload(scenes: changed)
        #expect(sidebar.test_rowCell(id: "a") === cell)
        #expect(sidebar.test_rowCaption(id: "a") == "3 speakers")
    }

    // MARK: Suggested scenes and the playing block

    private typealias Suggestion = ScenesSidebarViewController.Suggestion
    private typealias Playing = ScenesSidebarViewController.Playing

    private func suggestions(scenes: [[String]] = [], connected: [String] = ["a"],
                             available: [String] = ["a", "b"], hidden: Bool = false) -> [Suggestion] {
        Suggestion.list(sceneMemberSets: scenes, connectedIDs: connected, availableIDs: available, hidden: hidden)
    }

    private func playing(memberIDs: [String] = ["b", "a"]) -> Playing {
        Playing.make(sceneName: "Kitchen", memberIDs: memberIDs, speakers: [
            .init(id: "a", name: "A", statusText: "Connected", isReachable: true),
            .init(id: "b", name: "B", statusText: "Not connected", isReachable: false),
            .init(id: "c", name: "C", statusText: "Ready", isReachable: true),
            .init(id: "d", name: "D", statusText: "Unavailable", isReachable: false),
            .init(id: "e", name: "E", statusText: "Ready", isReachable: true),
        ])
    }

    // Changing the 2-scene cutoff or ignoring the hidden flag turns it red.
    @Test func suggestionsShowBelowTwoScenesUnlessHidden() {
        #expect(suggestions().map(\.title) == ["All connected", "All in range"])
        #expect(suggestions(scenes: [["x"]]).map(\.title) == ["All connected", "All in range"])
        #expect(suggestions(scenes: [["x"], ["y"]]).isEmpty)
        #expect(suggestions(hidden: true).isEmpty)
        #expect(suggestions().first == Suggestion(title: "All connected", symbolName: "hifispeaker.2.fill", memberIDs: ["a"]))
    }

    // Dropping any of the three drop rules turns it red.
    @Test func suggestionsDropEmptyDuplicateAndRepeatedSets() {
        #expect(suggestions(connected: []).map(\.title) == ["All in range"])
        #expect(suggestions(scenes: [["b", "a"]]).map(\.title) == ["All connected"])
        #expect(suggestions(connected: ["b", "a"]).map(\.title) == ["All in range"])
    }

    // Counting members in the not-connected line, or dropping the singular, turns it red.
    @Test func playingSummarizesMembersAndCountsTheRest() {
        let value = playing()
        #expect(value.summary == "1 of 2 speakers available")
        #expect(value.members.map(\.name) == ["B", "A"])
        #expect(value.availableCount == 2)
        #expect(value.notConnectedCount == 1)
        #expect(playing(memberIDs: ["b"]).summary == "0 of 1 speaker available")
    }

    // Disconnecting the row click or the "+" from the add callback, or firing it twice, turns it red.
    @Test func suggestionRowsAndTheirAddButtonsReportTheSuggestionOnce() {
        let sidebar = makeSidebar()
        let list = suggestions()
        sidebar.setSuggestions(list)
        #expect(sidebar.test_suggestionTitles == ["All connected", "All in range"])
        var added: [Suggestion] = []
        sidebar.onAddSuggested = { added.append($0) }
        sidebar.test_clickSuggestion(title: "All in range")
        sidebar.test_clickSuggestionAdd(title: "All connected")
        #expect(added == [list[1], list[0]])
    }

    // Removing the click-count check from `addSuggested`, so the second click of a double-click saves again, turns it red.
    @Test func theSecondClickOfADoubleClickSavesNothing() {
        let sidebar = makeSidebar()
        sidebar.setSuggestions(suggestions())
        var added: [String] = []
        sidebar.onAddSuggested = { added.append($0.title) }
        sidebar.test_clickSuggestion(title: "All connected", clickCount: 1)
        sidebar.test_clickSuggestion(title: "All in range", clickCount: 2)
        #expect(added == ["All connected"])
    }

    // Removing the footnote re-measure from `viewDidLayout` turns it red: the row keeps the height measured at the outline's default width.
    @Test func theFootnoteRowFollowsTheSidebarWidth() throws {
        let sidebar = ScenesSidebarViewController()
        sidebar.loadView()
        sidebar.setSuggestions(suggestions())
        let before = try #require(sidebar.test_footnoteHeights)
        sidebar.view.frame = NSRect(x: 0, y: 0, width: 210, height: 400)
        sidebar.view.layoutSubtreeIfNeeded()
        let after = try #require(sidebar.test_footnoteHeights)
        #expect(after.needed != before.actual, "the new width must change the wrap, or this test proves nothing")
        #expect(abs(after.actual - after.needed) < 1)
    }

    // Disconnecting "Hide" from its callback turns it red.
    @Test func hideReportsOnce() {
        let sidebar = makeSidebar()
        sidebar.setSuggestions(suggestions())
        var hides = 0
        sidebar.onHideSuggestions = { hides += 1 }
        sidebar.test_clickHideSuggestions()
        #expect(hides == 1)
    }

    // Reloading the outline without reselecting the scene, or reporting that reselection, turns it red.
    @Test func aSelectedSceneSurvivesNewSuggestions() {
        let sidebar = makeSidebar()
        sidebar.reload(scenes: rows())
        var selected: [String] = []
        sidebar.onSelect = { selected.append($0) }
        sidebar.test_select(sceneID: "k")
        sidebar.setSuggestions(suggestions())
        #expect(sidebar.selectedSceneID == "k")
        #expect(selected == ["k"])
    }

    // Giving the member name a hugging priority at or above its line's, so the status follows the name instead of the trailing edge, turns it red.
    @Test func memberStatusSitsAtTheTrailingEdge() {
        let sidebar = makeSidebar()
        sidebar.setPlaying(playing())
        let gaps = sidebar.test_playingStatusTrailingGaps
        #expect(gaps.count == 2)
        #expect(gaps.allSatisfy { abs($0) < 1 }, "gaps \(gaps)")
    }

    // Giving the member status a horizontal compression resistance at or above the name's turns it red: "Kitchen" truncates while the status keeps its width.
    @Test func aLongStatusTruncatesBeforeTheName() throws {
        let sidebar = makeSidebar()
        sidebar.setPlaying(Playing.make(sceneName: "Den", memberIDs: ["k"], speakers: [
            .init(id: "k", name: "Kitchen", statusText: "Needs a code every time", isReachable: true),
        ]))
        let name = try #require(sidebar.test_playingLabelWidths.first { $0.text == "Kitchen" })
        #expect(name.needed <= name.actual, "Kitchen needs \(name.needed), got \(name.actual)")
        let gaps = sidebar.test_playingStatusTrailingGaps
        #expect(gaps.count == 1)
        #expect(gaps.allSatisfy { abs($0) < 1 }, "gaps \(gaps)")
    }

    // Lengthening the summary or count copy past the sidebar's 178 pt text width turns it red: the line truncates.
    @Test func theSummaryAndCountLinesFitTheSidebarAtTwelve() {
        let sidebar = makeSidebar()
        let ids = (1...36).map { "s\($0)" }
        sidebar.setPlaying(Playing.make(sceneName: "Party", memberIDs: Array(ids.prefix(12)), speakers: ids.enumerated().map {
            .init(id: $1, name: $1.uppercased(), statusText: "Connected", isReachable: $0 < 24)
        }))
        let widths = sidebar.test_playingLabelWidths
        for text in ["12 of 12 speakers available", "12 more speakers available", "12 speakers not connected"] {
            let line = widths.first { $0.text == text }
            #expect(line != nil, "\(text) is not shown")
            if let line { #expect(line.needed <= line.actual, "\(text) needs \(line.needed), got \(line.actual)") }
        }
    }

    // Dropping the 4-line cap from `setPlaying`, or the "N more" line after it, turns it red.
    @Test func aBigSceneShowsFourMemberLinesAndCountsTheRest() {
        let sidebar = makeSidebar()
        let ids = (1...6).map { "s\($0)" }
        sidebar.setPlaying(Playing.make(sceneName: "Party", memberIDs: ids, speakers: ids.map {
            .init(id: $0, name: $0.uppercased(), statusText: "Connected", isReachable: true)
        }))
        #expect(sidebar.test_playingTexts == [
            "Playing", "Party", "6 of 6 speakers available",
            "S1", "Connected", "S2", "Connected", "S3", "Connected", "S4", "Connected",
            "2 more",
        ])
    }

    // Removing the name check from the member line in `setPlaying`, so "Missing speaker" shows twice, turns it red.
    @Test func aStatusThatRepeatsTheNameIsLeftOut() {
        let sidebar = makeSidebar()
        sidebar.setPlaying(Playing.make(sceneName: "Den", memberIDs: ["a", "gone"], speakers: [
            .init(id: "a", name: "A", statusText: "Connected", isReachable: true),
            .init(id: "gone", name: "Missing speaker", statusText: "Missing speaker", isReachable: false),
        ]))
        #expect(sidebar.test_playingTexts == [
            "Playing", "Den", "1 of 2 speakers available",
            "A", "Connected", "Missing speaker",
        ])
    }

    // Leaving the block visible for nil, or dropping a line, turns it red.
    @Test func thePlayingBlockShowsOnlyWhileSomethingPlays() {
        let sidebar = makeSidebar()
        #expect(sidebar.test_playingIsHidden)
        sidebar.setPlaying(playing())
        #expect(!sidebar.test_playingIsHidden)
        #expect(sidebar.test_playingTexts == [
            "Playing", "Kitchen", "1 of 2 speakers available",
            "B", "Not connected", "A", "Connected",
            "2 more speakers available", "1 speaker not connected",
        ])
        sidebar.setPlaying(nil)
        #expect(sidebar.test_playingIsHidden)
    }
}
