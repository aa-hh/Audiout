// SPDX-License-Identifier: GPL-2.0-or-later

import AppKit
import AudioutCore
import AudioutSharedUI

/// A survey set up in PostHog (`RemoteSurvey`), drawn on the expired-trial
/// card's ground, chrome, sizes and motion: one question per step, in the
/// order PostHog's branching gives, then the thank-you mark. The host
/// (`AppSurfaceController`) sends the events and any email; this view only
/// reports the answers, keyed by question index.
final class SurveyCardView: NSView {

    private typealias M = TrialSurveyCardView.Metrics

    static let emailPlaceholder = "name@example.com"
    static let emailHint = "We\u{2019}ll email you a link to confirm."
    static let ratingTileSpacingFive: CGFloat = 8
    static let ratingTileSpacingTen: CGFloat = 4

    // MARK: State

    var onSent: (([Int: RemoteSurvey.Answer]) -> Void)?
    var onDismissed: (([Int: RemoteSurvey.Answer]) -> Void)?
    var onDone: (() -> Void)?

    let survey: RemoteSurvey
    /// Adds `usageNote` under the first question.
    private let usageStatisticsOff: Bool
    static let usageNote = "Your answers are sent to Audiout with this Mac's random ID."
    private(set) var answers: [Int: RemoteSurvey.Answer] = [:]
    /// The question on screen; `nil` on the thank-you step.
    private(set) var index: Int? = 0
    /// Questions shown before the current one, for Back.
    private var history: [Int] = []
    /// Choice order per question, shuffled once per card when the survey asks.
    private let choiceOrders: [Int: [String]]
    private var sent = false
    private var progressFraction: CGFloat = 0
    private var advanceTimer: Timer?

    private let shadowHost = SurveyShadowHostView()
    private let card = SurveyCardChromeView()
    private let progressFill = SurveyColorBarView(color: { Tokens.Color.gold })
    private lazy var progressWidth = progressFill.widthAnchor.constraint(equalToConstant: 0)
    private let body = NSView()
    private lazy var bodyTop = body.topAnchor.constraint(
        equalTo: card.topAnchor, constant: M.cardEdgeWidth + M.progressHeight + M.insetTop)
    private var stepView: NSView?
    private var tiles: [SurveyTileButton] = []
    private var ratingTiles: [SurveyRatingTileButton] = []
    private var primaryButton: ProminentButton?
    private var textView: SurveyTextView?
    private var emailField: NSTextField?
    private var markView: SurveyThanksMarkView?

    private static var animates: Bool { !HeadlessRuntime.isActive }
    private static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    private static let contentWidth = M.cardWidth - 2 * (M.cardEdgeWidth + M.insetSide)

    init(survey: RemoteSurvey, usageStatisticsOff: Bool = false) {
        self.survey = survey
        self.usageStatisticsOff = usageStatisticsOff
        var orders: [Int: [String]] = [:]
        for (i, question) in survey.questions.enumerated() {
            switch question.kind {
            case .singleChoice(let choices, let shuffle), .multipleChoice(let choices, let shuffle):
                orders[i] = shuffle ? choices.shuffled() : choices
            default:
                break
            }
        }
        self.choiceOrders = orders
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true

        let track = SurveyColorBarView(color: { Tokens.Color.hairline })
        for view in [shadowHost, card, track, progressFill, body] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        addSubview(shadowHost)
        shadowHost.addSubview(card)
        card.addSubview(track)
        card.addSubview(progressFill)
        card.addSubview(body)
        NSLayoutConstraint.activate([
            shadowHost.centerXAnchor.constraint(equalTo: centerXAnchor),
            shadowHost.centerYAnchor.constraint(equalTo: centerYAnchor),
            shadowHost.widthAnchor.constraint(equalToConstant: M.cardWidth),
            card.leadingAnchor.constraint(equalTo: shadowHost.leadingAnchor),
            card.trailingAnchor.constraint(equalTo: shadowHost.trailingAnchor),
            card.topAnchor.constraint(equalTo: shadowHost.topAnchor),
            card.bottomAnchor.constraint(equalTo: shadowHost.bottomAnchor),
            track.topAnchor.constraint(equalTo: card.topAnchor, constant: M.cardEdgeWidth),
            track.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            track.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            track.heightAnchor.constraint(equalToConstant: M.progressHeight),
            progressFill.topAnchor.constraint(equalTo: track.topAnchor),
            progressFill.leadingAnchor.constraint(equalTo: track.leadingAnchor),
            progressFill.heightAnchor.constraint(equalToConstant: M.progressHeight),
            progressWidth,
            bodyTop,
            body.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: M.cardEdgeWidth + M.insetSide),
            body.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -(M.cardEdgeWidth + M.insetSide)),
            body.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -(M.cardEdgeWidth + M.insetBottom)),
        ])

        card.setAccessibilityElement(true)
        card.setAccessibilityRole(.group)

        NotificationCenter.default.addObserver(
            self, selector: #selector(restampColors),
            name: Tokens.accentStyleDidChangeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(restampColors),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)

        show(0, animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        advanceTimer?.invalidate()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    // MARK: Ground

    override var acceptsFirstResponder: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        Tokens.Color.cardScrim.setFill()
        bounds.fill(using: .sourceOver)
    }

    /// The dimmed ground takes clicks and scrolls so nothing beneath reacts.
    override func mouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}

    @objc private func restampColors() {
        func mark(_ view: NSView) {
            view.needsDisplay = true
            view.subviews.forEach(mark)
        }
        mark(self)
        markView?.restampColors()
    }

    // MARK: Appear

    /// Fade the ground in and lift the card from 96 % scale; instant under
    /// Reduce Motion or headless. Takes the keyboard for the number keys.
    func appear() {
        // The host pins this view by constraints just before calling, so only
        // the superview's pass gives `shadowHost` the bounds the scale centres on.
        (superview ?? self).layoutSubtreeIfNeeded()
        window?.makeFirstResponder(textView ?? emailField ?? self)
        guard Self.animates, !Self.reduceMotion, let hostLayer = shadowHost.layer, let rootLayer = layer else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = M.appearDuration
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        rootLayer.add(fade, forKey: "surveyAppearFade")
        let center = CGPoint(x: hostLayer.bounds.midX, y: hostLayer.bounds.midY)
        var start = CATransform3DMakeTranslation(center.x, center.y, 0)
        start = CATransform3DScale(start, M.appearStartScale, M.appearStartScale, 1)
        start = CATransform3DTranslate(start, -center.x, -center.y, 0)
        let lift = CABasicAnimation(keyPath: "transform")
        lift.fromValue = start
        lift.toValue = CATransform3DIdentity
        lift.duration = M.appearDuration
        lift.timingFunction = CAMediaTimingFunction(name: .easeOut)
        hostLayer.add(lift, forKey: "surveyAppearLift")
    }

    // MARK: Leaving

    /// Not now, Escape, or the host ending the card: before the thank-you
    /// step that is a dismissal with the answers so far; on it, Done.
    func dismiss() {
        advanceTimer?.invalidate()
        advanceTimer = nil
        if index == nil {
            onDone?()
        } else {
            onDismissed?(answers)
        }
    }

    /// The shell's cancel handler. Always handled while the card is up.
    func handleEscape() -> Bool {
        dismiss()
        return true
    }

    // MARK: Keys

    /// 1–9 pick a choice tile; a rating row takes its own numbers (1–5, or
    /// 0–9 on a 0–10 row); Return presses an enabled primary button.
    override func keyDown(with event: NSEvent) {
        let chars = event.charactersIgnoringModifiers ?? ""
        if chars.count == 1, let digit = Int(chars) {
            if let tile = ratingTiles.first(where: { $0.value == digit }) {
                tile.performClick(nil)
                return
            }
            if ratingTiles.isEmpty, digit >= 1, digit <= min(tiles.count, 9) {
                tiles[digit - 1].performClick(nil)
                return
            }
        }
        if chars == "\r" {
            if index == nil { doneClicked(); return }
            if let primaryButton, primaryButton.isEnabled { primaryClicked(); return }
        }
        super.keyDown(with: event)
    }

    // MARK: Steps

    private func setAnswer(_ answer: RemoteSurvey.Answer?) {
        guard let index else { return }
        answers[index] = answer
    }

    /// Leave the current question for the one branching names, or end.
    private func advance() {
        guard let index else { return }
        history.append(index)
        if let next = survey.nextIndex(after: index, answer: answers[index]) {
            show(next, animated: true)
        } else {
            finish()
        }
    }

    private func finish() {
        guard !sent else { return }
        sent = true
        onSent?(answers)
        show(nil, animated: true)
    }

    private func show(_ next: Int?, animated: Bool) {
        advanceTimer?.invalidate()
        advanceTimer = nil
        index = next
        tiles = []
        ratingTiles = []
        primaryButton = nil
        textView = nil
        emailField = nil
        markView = nil

        let content: NSView
        if let next {
            content = questionStep(next)
        } else {
            content = thanksStep()
        }
        bodyTop.constant = M.cardEdgeWidth + M.progressHeight + (next == nil ? M.thanksInsetTop : M.insetTop)

        stepView?.removeFromSuperview()
        content.translatesAutoresizingMaskIntoConstraints = false
        content.wantsLayer = true
        body.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: body.topAnchor),
            content.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: body.bottomAnchor),
        ])
        stepView = content
        let fraction = next.map { CGFloat($0 + 1) / CGFloat(survey.questions.count) } ?? 1
        setProgress(fraction, animated: animated)
        layoutSubtreeIfNeeded()
        if animated { slideIn(content) }
        window?.makeFirstResponder(textView ?? emailField ?? self)
        markView?.play()
    }

    private func setProgress(_ fraction: CGFloat, animated: Bool) {
        progressFraction = fraction
        let width = M.cardWidth * fraction
        guard animated, Self.animates, !Self.reduceMotion else {
            progressWidth.constant = width
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = M.progressDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            progressWidth.animator().constant = width
        }
    }

    /// The next step slides in from the right and fades up; a plain fade
    /// under Reduce Motion; nothing headless.
    private func slideIn(_ view: NSView) {
        guard Self.animates, let layer = view.layer else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        let group = CAAnimationGroup()
        if Self.reduceMotion {
            group.animations = [fade]
        } else {
            let slide = CABasicAnimation(keyPath: "transform")
            slide.fromValue = CATransform3DMakeTranslation(M.stepSlideDistance, 0, 0)
            slide.toValue = CATransform3DIdentity
            group.animations = [fade, slide]
        }
        group.duration = M.stepSlideDuration
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(group, forKey: "surveyStepIn")
    }

    // MARK: Step views

    private func questionGroup(_ question: String, subline: String?, note: String? = nil) -> NSStackView {
        let title = NSTextField(wrappingLabelWithString: question)
        title.font = Tokens.Font.display
        title.textColor = Tokens.Color.label
        title.isSelectable = false
        title.preferredMaxLayoutWidth = Self.contentWidth
        var views: [NSView] = [title]
        if let subline, !subline.isEmpty {
            let sub = NSTextField(wrappingLabelWithString: subline)
            sub.font = Tokens.Font.body
            sub.textColor = Tokens.Color.label2
            sub.isSelectable = false
            sub.preferredMaxLayoutWidth = Self.contentWidth
            views.append(sub)
        }
        if let note {
            let noteLabel = NSTextField(wrappingLabelWithString: note)
            noteLabel.font = Tokens.Font.caption
            noteLabel.textColor = Tokens.Color.label2
            noteLabel.isSelectable = false
            noteLabel.preferredMaxLayoutWidth = Self.contentWidth
            views.append(noteLabel)
        }
        card.setAccessibilityTitleUIElement(title)
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = M.questionSpacing
        return stack
    }

    private func column(_ views: [NSView], spacing: CGFloat = M.spacing) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        for view in views where !(view is NSTextField) {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return stack
    }

    /// One field and its hint line under it.
    private func fieldGroup(_ field: NSView, hint: String) -> NSStackView {
        let hintLabel = NSTextField(labelWithString: hint)
        hintLabel.font = Tokens.Font.caption
        hintLabel.textColor = Tokens.Color.label2
        let group = NSStackView(views: [field, hintLabel])
        group.orientation = .vertical
        group.alignment = .leading
        group.spacing = M.fieldHintSpacing
        field.widthAnchor.constraint(equalTo: group.widthAnchor).isActive = true
        return group
    }

    /// Back after the first step on the left; Skip on an optional question,
    /// Not now otherwise, and the primary button (if any) on the right.
    private func footer(_ index: Int, primary: Bool) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = M.footerSpacing
        if !history.isEmpty {
            stack.addView(TextLinkButton(title: "Back", target: self, action: #selector(backClicked)), in: .leading)
        }
        let link = survey.questions[index].optional
            ? TextLinkButton(title: "Skip", target: self, action: #selector(skipClicked))
            : TextLinkButton(title: "Not now", target: self, action: #selector(notNowClicked))
        stack.addView(link, in: .trailing)
        if primary {
            // Only single-choice and rating answers steer branching, and those
            // steps have no primary, so the answer held now decides it.
            let isLast = survey.nextIndex(after: index, answer: answers[index]) == nil
            let button = ProminentButton(title: isLast ? "Send" : "Continue", target: self,
                                         action: #selector(primaryClicked))
            primaryButton = button
            stack.addView(button, in: .trailing)
        }
        return stack
    }

    private func questionStep(_ index: Int) -> NSView {
        let question = survey.questions[index]
        let header = questionGroup(question.text, subline: question.subline,
                                   note: index == 0 && usageStatisticsOff ? Self.usageNote : nil)
        let answer: NSView
        let hasPrimary: Bool
        switch question.kind {
        case .singleChoice:
            answer = choiceTiles(index)
            hasPrimary = false
        case .multipleChoice:
            answer = choiceTiles(index)
            hasPrimary = true
        case .rating(let scale, let lower, let upper):
            answer = ratingRow(scale: scale, lower: lower, upper: upper)
            hasPrimary = false
        case .open:
            answer = textArea(label: question.text)
            hasPrimary = true
        case .email:
            answer = emailEntry(label: question.text)
            hasPrimary = true
        }
        let foot = footer(index, primary: hasPrimary)
        let step = column([header, answer, foot])
        updatePrimaryEnabled()
        return step
    }

    private func choiceTiles(_ index: Int) -> NSView {
        let views = (choiceOrders[index] ?? []).enumerated().map { i, choice in
            let tile = SurveyTileButton(title: choice, symbolName: survey.symbols[choice],
                                        keyHint: i < 9 ? "\(i + 1)" : "")
            tile.target = self
            tile.action = #selector(tileClicked(_:))
            return tile
        }
        tiles = views
        return column(views, spacing: M.tileSpacing)
    }

    /// One row of equal-width number tiles, the bound labels under its ends.
    private func ratingRow(scale: Int, lower: String, upper: String) -> NSView {
        let values = scale == 10 ? Array(0...10) : Array(1...scale)
        let views = values.map { value in
            let tile = SurveyRatingTileButton(value: value, scale: scale)
            tile.target = self
            tile.action = #selector(ratingClicked(_:))
            return tile
        }
        ratingTiles = views
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.distribution = .fillEqually
        row.spacing = scale == 10 ? Self.ratingTileSpacingTen : Self.ratingTileSpacingFive
        var parts: [NSView] = [row]
        if !lower.isEmpty || !upper.isEmpty {
            let labels = NSStackView()
            labels.orientation = .horizontal
            for (text, gravity) in [(lower, NSStackView.Gravity.leading), (upper, .trailing)] where !text.isEmpty {
                let label = NSTextField(labelWithString: text)
                label.font = Tokens.Font.caption
                label.textColor = Tokens.Color.label2
                labels.addView(label, in: gravity)
            }
            parts.append(labels)
        }
        return column(parts, spacing: M.fieldHintSpacing)
    }

    /// The expired-trial card's text area: a few lines, scrolling past that.
    private func textArea(label: String) -> NSView {
        let field = NSScrollView(frame: NSRect(x: 0, y: 0, width: Self.contentWidth, height: M.textAreaHeight))
        field.borderType = .bezelBorder
        field.hasVerticalScroller = true
        field.hasHorizontalScroller = false
        field.autohidesScrollers = true
        let area = SurveyTextView(frame: NSRect(origin: .zero, size: field.contentSize))
        area.minSize = NSSize(width: 0, height: field.contentSize.height)
        area.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        area.isVerticallyResizable = true
        area.isHorizontallyResizable = false
        area.autoresizingMask = [.width]
        area.textContainer?.widthTracksTextView = true
        area.textContainerInset = NSSize(width: M.textAreaInset, height: M.textAreaInset)
        area.isRichText = false
        area.allowsUndo = true
        area.drawsBackground = true
        area.backgroundColor = .textBackgroundColor
        area.font = Tokens.Font.body
        area.textColor = Tokens.Color.label
        area.insertionPointColor = Tokens.Color.label
        area.setAccessibilityLabel(label)
        area.delegate = self
        area.onSend = { [weak self] in
            guard let self, let primaryButton, primaryButton.isEnabled else { return }
            primaryClicked()
        }
        field.documentView = area
        field.heightAnchor.constraint(equalToConstant: M.textAreaHeight).isActive = true
        textView = area
        return fieldGroup(field, hint: TrialSurveyCardView.textHint)
    }

    /// A stock single-line field; the primary button waits for a plausible address.
    private func emailEntry(label: String) -> NSView {
        let field = NSTextField(string: "")
        field.placeholderString = Self.emailPlaceholder
        field.font = Tokens.Font.body
        field.setAccessibilityLabel(label)
        field.delegate = self
        emailField = field
        return fieldGroup(field, hint: Self.emailHint)
    }

    private func thanksStep() -> NSView {
        let mark = SurveyThanksMarkView()
        markView = mark
        let title = NSTextField(labelWithString: survey.thanksTitle ?? TrialSurveyCardView.thanksTitle)
        title.font = Tokens.Font.display
        title.textColor = Tokens.Color.label
        let line = NSTextField(wrappingLabelWithString: survey.thanksBody ?? TrialSurveyCardView.thanksBody)
        line.font = Tokens.Font.body
        line.textColor = Tokens.Color.label2
        line.alignment = .center
        line.isSelectable = false
        line.preferredMaxLayoutWidth = Self.contentWidth
        let done = ProminentButton(title: "Done", target: self, action: #selector(doneClicked))
        card.setAccessibilityTitleUIElement(title)
        let stack = NSStackView(views: [mark, title, line, done])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = M.thanksSpacing
        stack.setCustomSpacing(M.thanksSpacing * 2 + M.thanksButtonExtraGap, after: line)
        return stack
    }

    // MARK: Actions

    /// The typed text of the open or email step, trimmed.
    private var typedText: String? {
        if let textView { return textView.string.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let emailField { return emailField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
        return nil
    }

    private func updatePrimaryEnabled() {
        guard let index, let primaryButton else { return }
        let question = survey.questions[index]
        switch question.kind {
        case .multipleChoice:
            primaryButton.isEnabled = tiles.contains(where: \.isChosen)
        case .open:
            primaryButton.isEnabled = question.optional || !(typedText ?? "").isEmpty
        case .email:
            primaryButton.isEnabled = RemoteSurvey.isPlausibleEmail(typedText ?? "")
        default:
            primaryButton.isEnabled = true
        }
    }

    @objc private func tileClicked(_ sender: SurveyTileButton) {
        guard advanceTimer == nil, let index, let picked = tiles.firstIndex(of: sender) else { return }
        if case .multipleChoice = survey.questions[index].kind {
            sender.isChosen.toggle()
            let chosen = tiles.filter(\.isChosen).map(\.title)
            setAnswer(chosen.isEmpty ? nil : .choices(chosen))
            updatePrimaryEnabled()
            return
        }
        for (i, tile) in tiles.enumerated() { tile.isChosen = i == picked }
        setAnswer(.choice(sender.title))
        scheduleAdvance()
    }

    @objc private func ratingClicked(_ sender: SurveyRatingTileButton) {
        guard advanceTimer == nil else { return }
        for tile in ratingTiles { tile.isChosen = tile === sender }
        setAnswer(.rating(sender.value))
        scheduleAdvance()
    }

    /// A one-tap answer shows as chosen for `advanceDelay`, then moves on.
    private func scheduleAdvance() {
        guard Self.animates else {
            advance()
            return
        }
        advanceTimer = Timer.scheduledTimer(withTimeInterval: M.advanceDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.advanceTimer = nil
                self?.advance()
            }
        }
    }

    /// Continue or Send: records the typed answer, then moves on.
    @objc private func primaryClicked() {
        guard let primaryButton, primaryButton.isEnabled else { return }
        if let typed = typedText {
            setAnswer(typed.isEmpty ? nil : .text(String(typed.prefix(M.textLimit))))
        }
        advance()
    }

    /// Return to the question shown before this one, clearing the answers of
    /// both.
    @objc private func backClicked() {
        guard let previous = history.popLast() else { return }
        setAnswer(nil)
        answers[previous] = nil
        show(previous, animated: true)
    }

    @objc private func notNowClicked() { dismiss() }

    @objc private func skipClicked() {
        setAnswer(nil)
        advance()
    }

    @objc private func doneClicked() { onDone?() }

    // MARK: Test hooks

    var test_index: Int? { index }
    var test_tileTitles: [String] { tiles.map(\.title) }
    var test_chosenTitles: [String] { tiles.filter(\.isChosen).map(\.title) }
    var test_ratingValues: [Int] { ratingTiles.map(\.value) }
    /// Picks the `index`th choice tile, or rating tile on a rating step.
    func test_pick(_ index: Int) {
        if ratingTiles.isEmpty { tiles[index].performClick(nil) } else { ratingTiles[index].performClick(nil) }
    }
    func test_pressKey(_ characters: String) {
        guard let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil,
            characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: 0) else { return }
        keyDown(with: event)
    }
    var test_primaryTitle: String? { primaryButton?.title }
    var test_primaryEnabled: Bool { primaryButton?.isEnabled ?? false }
    func test_primary() { primaryClicked() }
    func test_back() { backClicked() }
    func test_notNow() { notNowClicked() }
    func test_skip() { skipClicked() }
    var test_textView: NSTextView? { textView }
    var test_emailField: NSTextField? { emailField }
    /// Types into the email field as the user would, re-checking the button.
    func test_typeEmail(_ text: String) {
        emailField?.stringValue = text
        updatePrimaryEnabled()
    }
    func test_done() { doneClicked() }
    var test_progressFraction: CGFloat { progressFraction }
}

extension SurveyCardView: NSTextViewDelegate {
    /// Caps the answer at `textLimit` while typing; a paste that would pass
    /// it goes in cut to fit.
    func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString: String?) -> Bool {
        guard let replacement = replacementString else { return true }
        let room = M.textLimit - ((textView.string as NSString).length - range.length)
        if (replacement as NSString).length <= room { return true }
        var used = 0
        let fit = String(replacement.prefix { used += $0.utf16.count; return used <= room })
        if !fit.isEmpty { textView.insertText(fit, replacementRange: range) }
        return false
    }

    func textDidChange(_ notification: Notification) { updatePrimaryEnabled() }
}

extension SurveyCardView: NSTextFieldDelegate {
    func controlTextDidChange(_ obj: Notification) { updatePrimaryEnabled() }

    /// Return presses an enabled primary button; Escape goes up the responder
    /// chain to the shell's cancel handler, as the text area's does.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)):
            primaryClicked()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            control.nextResponder?.tryToPerform(#selector(NSResponder.cancelOperation(_:)), with: nil)
            return true
        default:
            return false
        }
    }
}

// MARK: - Rating tile

/// One number on a rating row: the answer tile's fill, edge, corner, hover
/// and chosen look, with the number centred. A button, so focus, Space and
/// VoiceOver come from AppKit.
final class SurveyRatingTileButton: NSButton {
    private typealias M = TrialSurveyCardView.Metrics

    let value: Int
    var isChosen = false {
        didSet {
            needsDisplay = true
            setAccessibilitySelected(isChosen)
        }
    }
    private var isHovered = false {
        didSet { needsDisplay = true }
    }
    private var hoverArea: NSTrackingArea?

    init(value: Int, scale: Int) {
        self.value = value
        super.init(frame: .zero)
        title = "\(value)"
        isBordered = false
        setButtonType(.momentaryChange)
        setAccessibilityLabel("\(value) out of \(scale)")
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: M.tileHeight).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: M.tileHeight) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: M.tileRadius, yRadius: M.tileRadius).fill()
    }

    override func draw(_ dirtyRect: NSRect) {
        let edgeWidth = isChosen ? M.tileChosenEdgeWidth : M.tileEdgeWidth
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: edgeWidth / 2, dy: edgeWidth / 2),
                                 xRadius: M.tileRadius, yRadius: M.tileRadius)
        Tokens.Color.raised.setFill()
        shape.fill()
        if isChosen || isHovered {
            Tokens.Color.engagedChrome.withAlphaComponent(isChosen ? M.chosenWashAlpha : M.hoverWashAlpha).setFill()
            shape.fill()
        }
        (isChosen ? Tokens.Color.gold : Tokens.Color.containerEdge).setStroke()
        shape.lineWidth = edgeWidth
        shape.stroke()

        let number = NSAttributedString(string: title, attributes: [
            .font: Tokens.Font.body,
            .foregroundColor: isChosen ? Tokens.Color.gold : Tokens.Color.label,
        ])
        let size = number.size()
        number.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2))
    }
}
