// SPDX-License-Identifier: GPL-2.0-or-later

import AppKit
import AudioutCore
import AudioutSharedUI

/// Saved scenes beside their configuration page, using the stock source list.
public final class ScenesSidebarViewController: NSViewController {
    public struct SceneRow: Equatable {
        let id: String
        let name: String
        let symbolName: String
        let memberCount: Int
    }

    /// A scene the sidebar offers to save in one click, shown while there are
    /// fewer than 2 scenes.
    struct Suggestion: Equatable {
        let title: String
        let symbolName: String
        let memberIDs: [String]

        /// "All connected" then "All in range", minus any whose set is empty or
        /// already a scene's, and minus "All connected" when it is the same set
        /// as "All in range". Empty when hidden or with 2 or more scenes.
        static func list(sceneMemberSets: [[String]], connectedIDs: [String],
                         availableIDs: [String], hidden: Bool) -> [Suggestion] {
            guard !hidden, sceneMemberSets.count < 2 else { return [] }
            let existing = sceneMemberSets.map(Set.init)
            let connected = Suggestion(title: "All connected", symbolName: "hifispeaker.2.fill", memberIDs: connectedIDs)
            let inRange = Suggestion(title: "All in range", symbolName: "antenna.radiowaves.left.and.right",
                                     memberIDs: availableIDs)
            let connectedRepeatsInRange = Set(connectedIDs) == Set(availableIDs)
            return [connected, inRange].filter { candidate in
                let set = Set(candidate.memberIDs)
                return !set.isEmpty && !existing.contains(set) && !(candidate == connected && connectedRepeatsInRange)
            }
        }
    }

    /// The scene Main Audio is playing, for the block at the sidebar's bottom.
    struct Playing: Equatable {
        struct Speaker: Equatable {
            let id: String
            let name: String
            let statusText: String
            let isReachable: Bool
        }

        let sceneName: String
        let summary: String
        let members: [Speaker]
        /// Reachable speakers outside the scene.
        let availableCount: Int
        /// Every other speaker outside the scene.
        let notConnectedCount: Int

        static func make(sceneName: String, memberIDs: [String], speakers: [Speaker]) -> Playing {
            let members = memberIDs.compactMap { id in speakers.first { $0.id == id } }
            let others = speakers.filter { !memberIDs.contains($0.id) }
            let reachable = members.filter(\.isReachable).count
            let noun = members.count == 1 ? "speaker" : "speakers"
            return Playing(
                sceneName: sceneName,
                summary: "\(reachable) of \(members.count) \(noun) available",
                members: members,
                availableCount: others.filter(\.isReachable).count,
                notConnectedCount: others.filter { !$0.isReachable }.count)
        }
    }

    private final class Node {
        enum Payload { case header, scene(SceneRow), placeholder, suggestedHeader, suggestion(Suggestion), footnote }
        var payload: Payload
        var children: [Node] = []
        init(_ payload: Payload) { self.payload = payload }
    }

    private let header = Node(.header)
    /// The "Suggested scenes" root, in the outline only while `suggestions` is non-empty.
    private let suggestedHeader = Node(.suggestedHeader)
    private var sceneNodes: [String: Node] = [:]
    private var rows: [SceneRow] = []
    private var suggestions: [Suggestion] = []
    private var playing: Playing?
    /// The playing block in the fixed bottom section; hidden while nothing plays.
    private let playingStack = NSStackView()
    private let outlineView = SidebarOutlineView()
    private let scrollView = NSScrollView()
    private lazy var addButton = SidebarViewController.makeAddSceneButton(target: self, action: #selector(addTapped(_:)))
    private var suppressSelectionCallback = false

    public var onSelect: ((String) -> Void)?
    public var onAddScene: (() -> Void)?
    public var onRequestRename: ((String) -> Void)?
    public var onRequestDelete: ((String) -> Void)?
    var onAddSuggested: ((Suggestion) -> Void)?
    var onHideSuggestions: (() -> Void)?

    static let footnoteText = "A scene plays to several speakers at once. Click one to save it. These go away after your second scene."
    private static let playingStatusID = NSUserInterfaceItemIdentifier("playingStatus")

    public override func loadView() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main"))
        column.resizingMask = .autoresizingMask
        outlineView.addTableColumn(column)
        outlineView.outlineTableColumn = column
        outlineView.headerView = nil
        outlineView.style = .sourceList
        outlineView.floatsGroupRows = false
        outlineView.rowSizeStyle = .medium
        outlineView.allowsExpansionToolTips = true
        outlineView.allowsMultipleSelection = false
        outlineView.dataSource = self
        outlineView.delegate = self
        outlineView.target = self
        outlineView.action = #selector(outlineClicked(_:))
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        outlineView.menu = menu
        outlineView.onCommandDelete = { [weak self] in
            guard let self, let id = self.selectedSceneID else { return false }
            self.onRequestDelete?(id)
            return true
        }
        outlineView.onReturn = { [weak self] in
            guard let self, let id = self.selectedSceneID else { return false }
            self.onRequestRename?(id)
            return true
        }
        scrollView.documentView = outlineView
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.autohidesScrollers = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        let addBar = NSView()
        addBar.translatesAutoresizingMaskIntoConstraints = false
        addBar.addSubview(addButton)
        // The fixed bottom section: a 1 pt shade, the stock separator, the
        // playing block and the add bar. The list scrolls above it and can
        // never move or squeeze it.
        let band = NSView()
        band.translatesAutoresizingMaskIntoConstraints = false
        band.wantsLayer = true
        band.layer?.backgroundColor = Tokens.Color.shadow.withAlphaComponent(Tokens.Color.insetShadeAlpha).cgColor
        let separator = NSBox()
        separator.translatesAutoresizingMaskIntoConstraints = false
        separator.boxType = .separator
        playingStack.translatesAutoresizingMaskIntoConstraints = false
        playingStack.orientation = .vertical
        playingStack.alignment = .leading
        playingStack.spacing = Tokens.Layout.titleSubtitleSpacing
        playingStack.edgeInsets = NSEdgeInsets(top: 8, left: 16, bottom: 8, right: 16)
        playingStack.isHidden = true
        let bottom = NSStackView(views: [band, separator, playingStack, addBar])
        bottom.translatesAutoresizingMaskIntoConstraints = false
        bottom.orientation = .vertical
        bottom.spacing = 0
        bottom.setHuggingPriority(.required, for: .vertical)
        bottom.setContentHuggingPriority(.required, for: .vertical)
        bottom.setContentCompressionResistancePriority(.required, for: .vertical)
        let container = SidebarContainerView()
        container.onCommandN = { [weak self] in self?.onAddScene?() }
        container.addSubview(scrollView)
        container.addSubview(bottom)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: container.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottom.topAnchor),
            bottom.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            bottom.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            bottom.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            band.heightAnchor.constraint(equalToConstant: 1),
            band.widthAnchor.constraint(equalTo: bottom.widthAnchor),
            separator.widthAnchor.constraint(equalTo: bottom.widthAnchor),
            playingStack.widthAnchor.constraint(equalTo: bottom.widthAnchor),
            addBar.widthAnchor.constraint(equalTo: bottom.widthAnchor),
            addBar.heightAnchor.constraint(equalToConstant: outlineView.rowHeight),
            addButton.leadingAnchor.constraint(equalTo: addBar.leadingAnchor, constant: 16),
            addButton.centerYAnchor.constraint(equalTo: addBar.centerYAnchor),
            addButton.heightAnchor.constraint(equalToConstant: 24),
        ])
        view = container
        header.children = [Node(.placeholder)]
        outlineView.reloadData()
        outlineView.expandItem(header)
    }

    /// The column width the footnote row's height was last measured at.
    private var footnoteMeasuredWidth: CGFloat?

    /// The outline caches row heights, and the footnote's wraps with the
    /// column width, so a new width re-measures that one row.
    public override func viewDidLayout() {
        super.viewDidLayout()
        let width = outlineView.tableColumns.first?.width ?? 0
        guard width != footnoteMeasuredWidth else { return }
        footnoteMeasuredWidth = width
        guard let footnote = suggestedHeader.children.last, case .footnote = footnote.payload else { return }
        let row = outlineView.row(forItem: footnote)
        if row >= 0 { outlineView.noteHeightOfRows(withIndexesChanged: IndexSet(integer: row)) }
    }

    public override func viewDidAppear() {
        super.viewDidAppear()
        guard let window = view.window else { return }
        window.recalculateKeyViewLoop()
        if window.firstResponder === window { window.makeFirstResponder(outlineView) }
    }

    public func reload(scenes: [SceneRow]) {
        loadViewIfNeeded()
        let sorted = scenes.sorted {
            let comparison = $0.name.localizedStandardCompare($1.name)
            return comparison == .orderedSame ? $0.id < $1.id : comparison == .orderedAscending
        }
        let selected = selectedSceneID
        let sameIDs = sorted.map(\.id) == rows.map(\.id)
        rows = sorted
        for row in rows {
            if let node = sceneNodes[row.id] { node.payload = .scene(row) }
            else { sceneNodes[row.id] = Node(.scene(row)) }
        }
        sceneNodes = sceneNodes.filter { entry in rows.contains { $0.id == entry.key } }
        if sameIDs {
            for index in 0..<outlineView.numberOfRows {
                guard let node = outlineView.item(atRow: index) as? Node,
                      case .scene(let row) = node.payload,
                      let cell = outlineView.view(atColumn: 0, row: index, makeIfNecessary: false) as? IconLabelCellView else { continue }
                configure(cell, row: row, fresh: false)
            }
        } else {
            header.children = rows.isEmpty ? [Node(.placeholder)] : rows.compactMap { sceneNodes[$0.id] }
            reloadOutline(keepingSelected: selected)
        }
    }

    /// Reload the whole outline without reporting a selection change, then
    /// reselect `selected` if it is still a scene.
    private func reloadOutline(keepingSelected selected: String?) {
        suppressSelectionCallback = true
        outlineView.reloadData()
        outlineView.expandItem(header)
        if !suggestions.isEmpty { outlineView.expandItem(suggestedHeader) }
        if let selected, sceneNodes[selected] != nil { select(sceneID: selected, notify: false) }
        suppressSelectionCallback = false
    }

    /// Replace the suggested block's rows. Equal values are skipped.
    func setSuggestions(_ list: [Suggestion]) {
        loadViewIfNeeded()
        guard list != suggestions else { return }
        suggestions = list
        suggestedHeader.children = list.map { Node(.suggestion($0)) } + [Node(.footnote)]
        reloadOutline(keepingSelected: selectedSceneID)
    }

    /// Show the playing block for `playing`, or hide it for nil. Equal values are skipped.
    func setPlaying(_ playing: Playing?) {
        loadViewIfNeeded()
        guard playing != self.playing else { return }
        self.playing = playing
        for view in playingStack.arrangedSubviews { view.removeFromSuperview() }
        guard let playing else {
            playingStack.isHidden = true
            return
        }
        let heading = NSStackView(views: [
            glyph("waveform", pointSize: 11, tint: Tokens.Color.goldText),
            label("Playing", font: Tokens.Font.captionEmphasized, color: Tokens.Color.labelCool),
        ])
        heading.spacing = 4
        let lines: [NSView] = [
            heading,
            label(playing.sceneName, font: Tokens.Font.body, color: Tokens.Color.label),
            label(playing.summary, font: Tokens.Font.captionDigits, color: Tokens.Color.labelCool),
        ]
        var memberLines: [NSView] = []
        // Capped like a scene page section, so a big scene cannot squeeze the
        // scene list above to nothing.
        for member in playing.members.prefix(SceneSpeakerSections.rowLimit) {
            let name = label(member.name, font: Tokens.Font.caption, color: Tokens.Color.label)
            name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let dot = glyph("circle.fill", pointSize: 6,
                            tint: member.isReachable ? Tokens.Color.speakersAccent : Tokens.Color.labelCool2)
            let line = NSStackView(views: [dot, name])
            // A speaker the Mac has no record of is named "Missing speaker"
            // with that same status, so a status repeating the name is left out.
            if member.statusText != member.name {
                let status = label(member.statusText, font: Tokens.Font.caption, color: Tokens.Color.labelCool)
                status.identifier = Self.playingStatusID
                status.setContentHuggingPriority(.required, for: .horizontal)
                // Below the name's, so a long status truncates before the name does.
                status.setContentCompressionResistancePriority(
                    name.contentCompressionResistancePriority(for: .horizontal) - 1, for: .horizontal)
                line.addArrangedSubview(status)
            }
            line.spacing = 6
            // Hugging below the line's own lets the name take the spare width,
            // so the status sits at the trailing edge.
            name.setContentHuggingPriority(line.huggingPriority(for: .horizontal) - 1, for: .horizontal)
            memberLines.append(line)
        }
        let unshown = playing.members.count - SceneSpeakerSections.rowLimit
        if unshown > 0 {
            memberLines.append(label("\(unshown) more", font: Tokens.Font.caption, color: Tokens.Color.labelCool))
        }
        var countLines: [NSView] = []
        if playing.availableCount > 0 {
            let n = playing.availableCount
            countLines.append(label(n == 1 ? "1 more speaker available" : "\(n) more speakers available",
                                    font: Tokens.Font.captionDigits, color: Tokens.Color.labelCool))
        }
        if playing.notConnectedCount > 0 {
            let n = playing.notConnectedCount
            countLines.append(label(n == 1 ? "1 speaker not connected" : "\(n) speakers not connected",
                                    font: Tokens.Font.captionDigits, color: Tokens.Color.labelCool))
        }
        if !countLines.isEmpty {
            let rule = NSBox()
            rule.boxType = .separator
            countLines.insert(rule, at: 0)
        }
        let inset = playingStack.edgeInsets.left + playingStack.edgeInsets.right
        for view in lines + memberLines + countLines {
            view.translatesAutoresizingMaskIntoConstraints = false
            playingStack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: playingStack.widthAnchor, constant: -inset).isActive = true
        }
        playingStack.isHidden = false
    }

    private func label(_ text: String, font: NSFont, color: NSColor) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = font
        label.textColor = color
        label.lineBreakMode = .byTruncatingTail
        label.redrawOnAccessibilityDisplayChange()
        return label
    }

    private func glyph(_ symbol: String, pointSize: CGFloat, tint: NSColor) -> NSImageView {
        let view = NSImageView()
        view.image = DeviceIcon.image(symbol, pointSize: pointSize)
        view.contentTintColor = tint
        view.setAccessibilityElement(false)
        view.setContentHuggingPriority(.required, for: .horizontal)
        view.redrawOnAccessibilityDisplayChange()
        return view
    }

    private func configure(_ cell: IconLabelCellView, row: SceneRow, fresh: Bool) {
        cell.imageView?.image = DeviceIcon.image(row.symbolName)
        cell.nameLabel.stringValue = row.name
        let caption = row.memberCount == 1 ? "1 speaker" : "\(row.memberCount) speakers"
        if fresh { cell.statusLabel.stringValue = caption } else { cell.statusLabel.roll(to: caption) }
        cell.statusLabel.isHidden = false
        cell.statusLabel.font = Tokens.Font.captionDigits
        cell.setDisclosureVisible(false)
        cell.setRestingInks(name: Tokens.Color.label, icon: Tokens.Color.label)
        cell.nameLabel.setAccessibilityLabel("\(row.name), \(caption)")
        let rowView = cell.superview as? NSTableRowView
        cell.applySelectionInks(selected: rowView?.isSelected == true, emphasized: rowView?.isEmphasized == true)
    }

    public var selectedSceneID: String? {
        guard let node = outlineView.item(atRow: outlineView.selectedRow) as? Node,
              case .scene(let row) = node.payload else { return nil }
        return row.id
    }

    public func select(sceneID: String, notify: Bool) {
        guard let node = sceneNodes[sceneID] else { return }
        let index = outlineView.row(forItem: node)
        guard index >= 0 else { return }
        let previous = suppressSelectionCallback
        suppressSelectionCallback = !notify
        outlineView.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        suppressSelectionCallback = previous
    }

    @objc private func addTapped(_ sender: Any?) { onAddScene?() }
    @objc private func outlineClicked(_ sender: Any?) {
        suggestionRowClicked(outlineView.clickedRow, clickCount: Self.currentClickCount)
    }
    private func suggestionRowClicked(_ row: Int, clickCount: Int) {
        guard row >= 0, let node = outlineView.item(atRow: row) as? Node,
              case .suggestion(let suggestion) = node.payload else { return }
        addSuggested(suggestion, clickCount: clickCount)
    }
    @objc private func addSuggestionTapped(_ sender: NSButton) {
        if let suggestion = (sender.superview as? SuggestionCellView)?.suggestion {
            addSuggested(suggestion, clickCount: Self.currentClickCount)
        }
    }
    /// AppKit sends the action on every click of a double-click, and the first
    /// click's save reloads the outline, so the second click would land on the
    /// next suggestion and save it too. Only a single click saves.
    private func addSuggested(_ suggestion: Suggestion, clickCount: Int) {
        guard clickCount <= 1 else { return }
        onAddSuggested?(suggestion)
    }
    /// The click count of the mouse event being handled; 1 for a key press or
    /// no event, because `clickCount` raises on a non-mouse event.
    private static var currentClickCount: Int {
        let mouseTypes: Set<NSEvent.EventType> = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                                                  .otherMouseDown, .otherMouseUp]
        guard let event = NSApp?.currentEvent, mouseTypes.contains(event.type) else { return 1 }
        return event.clickCount
    }
    @objc private func hideSuggestionsTapped(_ sender: Any?) { onHideSuggestions?() }
    @objc private func renameTapped(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { onRequestRename?(id) }
    }
    @objc private func deleteTapped(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { onRequestDelete?(id) }
    }

    private func contextMenu(for node: Node?) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        guard let node, case .scene(let row) = node.payload else { return menu }
        for (title, action) in [("Rename…", #selector(renameTapped(_:))), ("Delete scene…", #selector(deleteTapped(_:)))] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = row.id
            menu.addItem(item)
        }
        return menu
    }

    public var test_rowIDs: [String] { rows.map(\.id) }
    func test_rowCell(id: String) -> IconLabelCellView? {
        guard let node = sceneNodes[id] else { return nil }
        let row = outlineView.row(forItem: node)
        guard row >= 0 else { return nil }
        return outlineView.view(atColumn: 0, row: row, makeIfNecessary: true) as? IconLabelCellView
    }
    func test_rowCaption(id: String) -> String? { test_rowCell(id: id)?.statusLabel.stringValue }
    func test_setCountReduceMotionOverride(_ value: Bool?, for id: String) {
        test_rowCell(id: id)?.statusLabel.test_reduceMotionOverride = value
    }
    func test_countIsRolling(for id: String) -> Bool { test_rowCell(id: id)?.statusLabel.test_isRolling ?? false }
    func test_settleCount(for id: String) { test_rowCell(id: id)?.statusLabel.test_settleNow() }
    func test_rowView(id: String) -> NSTableRowView? {
        guard let node = sceneNodes[id] else { return nil }
        let row = outlineView.row(forItem: node)
        guard row >= 0 else { return nil }
        return outlineView.rowView(atRow: row, makeIfNecessary: true)
    }
    public func test_select(sceneID: String) { select(sceneID: sceneID, notify: true) }
    func test_contextMenuItems(for id: String) -> [String] { contextMenu(for: sceneNodes[id]).items.map(\.title) }
    @discardableResult
    func test_clickContextMenuItem(_ title: String, for id: String) -> Bool {
        let menu = contextMenu(for: sceneNodes[id])
        guard let index = menu.items.firstIndex(where: { $0.title == title }) else { return false }
        menu.performActionForItem(at: index)
        return true
    }
    func test_tapAdd() { addButton.performClick(nil) }
    @discardableResult
    func test_performCmdN() -> Bool {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: 0, context: nil, characters: "n", charactersIgnoringModifiers: "n",
            isARepeat: false, keyCode: 45) else { return false }
        return view.performKeyEquivalent(with: event)
    }
    func test_pressCommandDelete() {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: 0, context: nil, characters: "\u{8}", charactersIgnoringModifiers: "\u{8}",
            isARepeat: false, keyCode: 51) else { return }
        outlineView.keyDown(with: event)
    }
    func test_pressReturn() {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36) else { return }
        outlineView.keyDown(with: event)
    }
    var test_suggestionTitles: [String] {
        (0..<outlineView.numberOfRows).compactMap { index in
            guard let node = outlineView.item(atRow: index) as? Node, case .suggestion(let suggestion) = node.payload else { return nil }
            return suggestion.title
        }
    }
    private func test_suggestionRow(title: String) -> Int? {
        (0..<outlineView.numberOfRows).first { index in
            guard let node = outlineView.item(atRow: index) as? Node, case .suggestion(let suggestion) = node.payload else { return false }
            return suggestion.title == title
        }
    }
    /// The outline's own action with the suggestion's row as the clicked row
    /// (`clickedRow` is read-only, so the row is handed in).
    func test_clickSuggestion(title: String, clickCount: Int = 1) {
        guard let row = test_suggestionRow(title: title), outlineView.action == #selector(outlineClicked(_:)) else { return }
        suggestionRowClicked(row, clickCount: clickCount)
    }
    func test_clickSuggestionAdd(title: String) {
        guard let row = test_suggestionRow(title: title) else { return }
        (outlineView.view(atColumn: 0, row: row, makeIfNecessary: true) as? SuggestionCellView)?.addButton.performClick(nil)
    }
    func test_clickHideSuggestions() {
        let row = outlineView.row(forItem: suggestedHeader)
        guard row >= 0 else { return }
        _ = outlineView.view(atColumn: 0, row: row, makeIfNecessary: true)
        func hideButton(in view: NSView) -> TextLinkButton? {
            (view as? TextLinkButton) ?? view.subviews.lazy.compactMap(hideButton).first
        }
        outlineView.rowView(atRow: row, makeIfNecessary: true).flatMap(hideButton)?.performClick(nil)
    }
    /// The footnote row's height in the outline, and the height its text needs
    /// at the column's current width; nil while there is no footnote row.
    var test_footnoteHeights: (actual: CGFloat, needed: CGFloat)? {
        guard let footnote = suggestedHeader.children.last, case .footnote = footnote.payload else { return nil }
        let row = outlineView.row(forItem: footnote)
        guard row >= 0 else { return nil }
        return (outlineView.rect(ofRow: row).height - outlineView.intercellSpacing.height,
                outlineView(outlineView, heightOfRowByItem: footnote))
    }
    var test_playingIsHidden: Bool { playingStack.isHidden }
    /// For each member line's status text, the gap from its right edge to the
    /// playing block's inset right edge, after layout.
    var test_playingStatusTrailingGaps: [CGFloat] {
        view.layoutSubtreeIfNeeded()
        let edge = playingStack.bounds.width - playingStack.edgeInsets.right
        return playingStack.arrangedSubviews.compactMap { line -> CGFloat? in
            guard let status = (line as? NSStackView)?.arrangedSubviews.first(where: { $0.identifier == Self.playingStatusID })
            else { return nil }
            return edge - line.convert(status.alignmentRect(forFrame: status.frame), to: playingStack).maxX
        }
    }
    /// Every visible label in the playing block, top to bottom.
    private var test_playingFields: [NSTextField] {
        func fields(_ view: NSView) -> [NSTextField] {
            if view.isHidden { return [] }
            if let field = view as? NSTextField { return [field] }
            if let stack = view as? NSStackView { return stack.arrangedSubviews.flatMap(fields) }
            return []
        }
        return fields(playingStack)
    }
    /// Every visible string in the playing block, top to bottom.
    var test_playingTexts: [String] { test_playingFields.map(\.stringValue) }
    /// For each visible label in the playing block, the width its text needs
    /// and the width it was laid out at, after layout.
    var test_playingLabelWidths: [(text: String, needed: CGFloat, actual: CGFloat)] {
        view.layoutSubtreeIfNeeded()
        return test_playingFields.map {
            ($0.stringValue, $0.intrinsicContentSize.width, $0.alignmentRect(forFrame: $0.frame).width)
        }
    }
    public var test_hasPlaceholderRow: Bool { header.children.contains { if case .placeholder = $0.payload { return true }; return false } }
    func test_filteredSelection(ofRows rows: IndexSet) -> IndexSet {
        outlineView(outlineView, selectionIndexesForProposedSelection: rows)
    }
}

extension ScenesSidebarViewController: NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
    public func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        item == nil ? (suggestions.isEmpty ? 1 : 2) : (item as? Node)?.children.count ?? 0
    }
    public func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        item == nil ? (index == 0 ? header : suggestedHeader) : (item as! Node).children[index]
    }
    public func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? Node) === header || (item as? Node) === suggestedHeader
    }
    public func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool {
        (item as? Node) === header || (item as? Node) === suggestedHeader
    }
    public func outlineView(_ outlineView: NSOutlineView, shouldCollapseItem item: Any) -> Bool { false }
    public func outlineView(_ outlineView: NSOutlineView, shouldShowOutlineCellForItem item: Any) -> Bool { false }
    public func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        guard let node = item as? Node else { return outlineView.rowHeight }
        switch node.payload {
        case .header: return SidebarViewController.headerHeight
        case .scene: return outlineView.rowHeight + 12
        case .placeholder: return outlineView.rowHeight
        case .suggestedHeader: return SidebarViewController.headerHeight + 12
        case .suggestion: return outlineView.rowHeight + 12
        case .footnote:
            // Measured narrower than the cell can be, never wider, so the text is never clipped.
            let width = (outlineView.tableColumns.first?.width ?? 0)
                - outlineView.indentationPerLevel * CGFloat(outlineView.level(forItem: node))
            let label = FootnoteCellView.makeLabel()
            label.preferredMaxLayoutWidth = max(width, 1)
            return label.fittingSize.height + 2 * FootnoteCellView.verticalInset
        }
    }
    public func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        guard let node = item as? Node, case .scene = node.payload else { return nil }
        return SidebarRowView()
    }
    public func outlineView(_ outlineView: NSOutlineView, didAdd rowView: NSTableRowView, forRow row: Int) {
        (rowView as? SidebarRowView)?.reink()
    }
    public func outlineView(_ outlineView: NSOutlineView, selectionIndexesForProposedSelection indexes: IndexSet) -> IndexSet {
        var kept = IndexSet()
        for index in indexes {
            if let node = outlineView.item(atRow: index) as? Node, case .scene = node.payload { kept.insert(index) }
        }
        return kept.isEmpty && !rows.isEmpty ? outlineView.selectedRowIndexes : kept
    }
    public func outlineViewSelectionDidChange(_ notification: Notification) {
        if !suppressSelectionCallback, let id = selectedSceneID { onSelect?(id) }
    }
    public func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? Node else { return nil }
        switch node.payload {
        case .header:
            let cell = SidebarHeaderCellView(identifier: NSUserInterfaceItemIdentifier("scenesHeader"), font: Tokens.Font.captionEmphasized)
            cell.label.stringValue = "Scenes"
            return cell
        case .placeholder:
            let cell = SidebarHeaderCellView(identifier: NSUserInterfaceItemIdentifier("scenesPlaceholder"), font: Tokens.Font.caption)
            cell.label.stringValue = "No scenes yet"
            cell.label.setAccessibilityElement(true)
            cell.label.setAccessibilityRole(.staticText)
            return cell
        case .scene(let row):
            let cell = (outlineView.makeView(withIdentifier: NSUserInterfaceItemIdentifier("scene"), owner: self) as? IconLabelCellView)
                ?? IconLabelCellView.make(identifier: NSUserInterfaceItemIdentifier("scene"), isSpeakerRow: true)
            configure(cell, row: row, fresh: true)
            return cell
        case .suggestedHeader:
            let cell = SidebarHeaderCellView(identifier: NSUserInterfaceItemIdentifier("suggestedHeader"), font: Tokens.Font.captionEmphasized)
            cell.label.stringValue = "Suggested scenes"
            let hide = TextLinkButton(title: "Hide", size: .caption, target: self, action: #selector(hideSuggestionsTapped(_:)))
            hide.translatesAutoresizingMaskIntoConstraints = false
            hide.setContentHuggingPriority(.required, for: .horizontal)
            cell.addSubview(hide)
            cell.constraints.first { $0.firstItem === cell.label && $0.firstAttribute == .trailing }?.isActive = false
            NSLayoutConstraint.activate([
                cell.label.trailingAnchor.constraint(lessThanOrEqualTo: hide.leadingAnchor, constant: -4),
                hide.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -8),
                hide.lastBaselineAnchor.constraint(equalTo: cell.label.lastBaselineAnchor),
            ])
            return cell
        case .suggestion(let suggestion):
            return SuggestionCellView(suggestion: suggestion, target: self, action: #selector(addSuggestionTapped(_:)))
        case .footnote:
            return FootnoteCellView()
        }
    }
    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        let row = outlineView.clickedRow
        let node = row >= 0 ? outlineView.item(atRow: row) as? Node : nil
        let built = contextMenu(for: node)
        for item in built.items { built.removeItem(item); menu.addItem(item) }
    }
}

/// One suggested scene: its icon, title and speaker count, and a "+" that
/// saves it, as a click on the row does.
private final class SuggestionCellView: NSTableCellView {
    let suggestion: ScenesSidebarViewController.Suggestion
    let addButton: NSButton

    init(suggestion: ScenesSidebarViewController.Suggestion, target: AnyObject, action: Selector) {
        self.suggestion = suggestion
        let plus = DeviceIcon.image("plus") ?? NSImage()
        addButton = NSButton(image: plus, target: target, action: action)
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier("suggestion")

        let icon = NSImageView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.image = DeviceIcon.image(suggestion.symbolName)
        icon.contentTintColor = Tokens.Color.label
        icon.redrawOnAccessibilityDisplayChange()
        imageView = icon

        let title = NSTextField(labelWithString: suggestion.title)
        title.font = Tokens.Font.body
        title.textColor = Tokens.Color.label
        title.lineBreakMode = .byTruncatingTail
        title.redrawOnAccessibilityDisplayChange()
        let count = suggestion.memberIDs.count
        let caption = NSTextField(labelWithString: count == 1 ? "1 speaker" : "\(count) speakers")
        caption.font = Tokens.Font.captionDigits
        caption.textColor = Tokens.Color.labelCool
        caption.lineBreakMode = .byTruncatingTail
        caption.setAccessibilityElement(false)
        caption.redrawOnAccessibilityDisplayChange()
        title.setAccessibilityLabel("\(suggestion.title), \(caption.stringValue)")
        let labels = NSStackView(views: [title, caption])
        labels.translatesAutoresizingMaskIntoConstraints = false
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = Tokens.Layout.titleSubtitleSpacing

        addButton.translatesAutoresizingMaskIntoConstraints = false
        addButton.isBordered = false
        addButton.imagePosition = .imageOnly
        addButton.setAccessibilityLabel("Add scene, \(suggestion.title)")
        addButton.setContentHuggingPriority(.required, for: .horizontal)

        addSubview(icon)
        addSubview(labels)
        addSubview(addButton)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: SurfaceLayout.sidebarIconSize),
            icon.heightAnchor.constraint(equalToConstant: SurfaceLayout.sidebarIconSize),
            labels.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: SurfaceLayout.sidebarIconToLabelGap),
            labels.trailingAnchor.constraint(lessThanOrEqualTo: addButton.leadingAnchor, constant: -6),
            labels.centerYAnchor.constraint(equalTo: centerYAnchor),
            addButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            addButton.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// The wrapping note under the suggested scenes.
private final class FootnoteCellView: NSTableCellView {
    static let verticalInset: CGFloat = 4

    static func makeLabel() -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: ScenesSidebarViewController.footnoteText)
        label.font = Tokens.Font.caption
        label.textColor = Tokens.Color.labelCool
        label.isSelectable = false
        return label
    }

    init() {
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier("suggestionFootnote")
        let label = Self.makeLabel()
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.redrawOnAccessibilityDisplayChange()
        addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor, constant: Self.verticalInset),
            label.leadingAnchor.constraint(equalTo: leadingAnchor),
            label.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
