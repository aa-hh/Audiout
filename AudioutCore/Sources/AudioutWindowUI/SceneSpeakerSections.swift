// SPDX-License-Identifier: GPL-2.0-or-later

import AppKit
import AudioutCore
import AudioutSharedUI

/// Which of the scene page's three speaker sections each speaker belongs to,
/// and how many rows a section shows before "See all".
enum SceneSpeakerSections {

    enum Kind: CaseIterable {
        case inScene
        case available
        case notConnected

        var title: String {
            switch self {
            case .inScene: return "In this scene"
            case .available: return "Available"
            case .notConnected: return "Not connected"
            }
        }
    }

    /// A collapsed section shows this many rows.
    static let rowLimit = 4

    /// A member stays in `inScene` whatever its availability, so an offline
    /// member is still removable there. A non-member goes by availability.
    /// Input order is kept inside each kind.
    static func partition(_ ids: [String], members: Set<String>,
                          isAvailable: (String) -> Bool) -> [Kind: [String]] {
        var result: [Kind: [String]] = [:]
        for id in ids {
            let kind: Kind = members.contains(id) ? .inScene
                : isAvailable(id) ? .available : .notConnected
            result[kind, default: []].append(id)
        }
        return result
    }

    /// The items a section shows and its toggle title: no toggle at or under
    /// the limit, "See all N" while collapsed, "Show fewer" while expanded.
    static func visible<Item>(_ items: [Item], expanded: Bool) -> (items: [Item], toggleTitle: String?) {
        guard items.count > rowLimit else { return (items, nil) }
        return expanded ? (items, "Show fewer") : (Array(items.prefix(rowLimit)), "See all \(items.count)")
    }
}

/// One headed section of the scene page: a heading with a count, a card of
/// membership rows, and a gold "See all" / "Show fewer" toggle row.
final class SceneSpeakerSectionView: NSView {

    /// Fired when the toggle is clicked; the host flips this section's flag.
    var onToggleExpanded: (() -> Void)?

    private let heading = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")
    private let card: GroupedSectionView
    private let stack = WellRepaintingStackView()
    private let toggleRow = NSView()
    private let toggleButton = TextActionButton(title: "")

    init(card: GroupedSectionView = GroupedSectionView()) {
        self.card = card
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        heading.translatesAutoresizingMaskIntoConstraints = false
        heading.textColor = Tokens.Color.label2
        heading.setAccessibilityHeading()

        countLabel.translatesAutoresizingMaskIntoConstraints = false
        countLabel.font = Tokens.Font.captionDigits
        countLabel.textColor = Tokens.Color.labelCool
        // The heading's accessibility label already speaks the count.
        countLabel.setAccessibilityElement(false)

        card.translatesAutoresizingMaskIntoConstraints = false
        card.radiusOverride = Tokens.Layout.Radius.row
        card.contentLeadingInset = GroupsPaneLayout.contentLeadingInset

        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.detachesHiddenViews = true
        stack.membershipWell = card

        toggleRow.translatesAutoresizingMaskIntoConstraints = false
        toggleButton.translatesAutoresizingMaskIntoConstraints = false
        toggleButton.target = self
        toggleButton.action = #selector(toggleClicked(_:))
        toggleRow.addSubview(toggleButton)
        stack.addArrangedSubview(toggleRow)

        // The card goes in FIRST so it sits behind every row; it never hit-tests.
        for v in [card, heading, countLabel, stack] { addSubview(v) }

        NSLayoutConstraint.activate([
            heading.topAnchor.constraint(equalTo: topAnchor),
            heading.leadingAnchor.constraint(equalTo: leadingAnchor,
                                             constant: GroupsPaneLayout.railFreeContentLeadingInset),
            countLabel.leadingAnchor.constraint(equalTo: heading.trailingAnchor, constant: 6),
            countLabel.firstBaselineAnchor.constraint(equalTo: heading.firstBaselineAnchor),
            countLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),

            // The card extends `verticalPadding` above the first row, so the
            // VISIBLE gap from the heading to the card's top border is
            // `labelToSectionGap`.
            stack.topAnchor.constraint(
                equalTo: heading.bottomAnchor,
                constant: GroupsPaneLayout.labelToSectionGap + GroupedSectionView.verticalPadding),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor,
                                            constant: -GroupsPaneLayout.contentTrailingInset),

            card.leadingAnchor.constraint(equalTo: leadingAnchor),
            card.trailingAnchor.constraint(equalTo: trailingAnchor),
            card.topAnchor.constraint(equalTo: stack.topAnchor, constant: -GroupedSectionView.verticalPadding),
            card.bottomAnchor.constraint(equalTo: stack.bottomAnchor, constant: GroupedSectionView.verticalPadding),
            // The section ends at the card's bottom border.
            card.bottomAnchor.constraint(equalTo: bottomAnchor),

            toggleRow.heightAnchor.constraint(equalToConstant: MembershipRowView.rowHeight),
            toggleRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            toggleButton.leadingAnchor.constraint(equalTo: toggleRow.leadingAnchor,
                                                  constant: GroupsPaneLayout.contentLeadingInset),
            toggleButton.centerYAnchor.constraint(equalTo: toggleRow.centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Mount the rows `kind` shows at its row limit, count all of them, and
    /// hide the section when it has none.
    func apply(kind: SceneSpeakerSections.Kind, rows: [MembershipRowView], expanded: Bool) {
        let shown = SceneSpeakerSections.visible(rows, expanded: expanded)
        heading.stringValue = kind.title
        countLabel.stringValue = "\(rows.count)"
        heading.setAccessibilityLabel("\(kind.title), \(rows.count)")

        // Rows already mounted in order stay put, so a refresh keeps the views
        // the pointer and keyboard focus are attached to.
        let mounted = stack.arrangedSubviews.filter { $0 !== toggleRow }
        if !mounted.elementsEqual(shown.items, by: { $0 === $1 }) {
            for v in mounted { stack.removeArrangedSubview(v); v.removeFromSuperview() }
            for (index, row) in shown.items.enumerated() {
                stack.insertArrangedSubview(row, at: index)
                // Rows FILL the card, so a row's trailing status text lands at
                // the card's inset edge rather than after the widest name.
                row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
        }

        toggleButton.actionTitle = shown.toggleTitle ?? ""
        toggleRow.isHidden = shown.toggleTitle == nil
        card.rows = (shown.items as [NSView]) + (shown.toggleTitle == nil ? [] : [toggleRow])
        isHidden = rows.isEmpty
    }

    @objc private func toggleClicked(_ sender: NSButton) {
        onToggleExpanded?()
    }

    // MARK: Test-support hooks

    var test_card: GroupedSectionView { card }
    var test_cardIsBehindStack: Bool {
        guard let cardIndex = subviews.firstIndex(of: card),
              let stackIndex = subviews.firstIndex(of: stack) else { return false }
        return cardIndex < stackIndex
    }
    var test_mountedRowIDs: [String] {
        stack.arrangedSubviews.compactMap { ($0 as? MembershipRowView)?.deviceID }
    }
    var test_countText: String { countLabel.stringValue }
    var test_toggleTitle: String? { toggleRow.isHidden ? nil : toggleButton.actionTitle }
    func test_clickToggle() { toggleButton.performClick(nil) }
}
