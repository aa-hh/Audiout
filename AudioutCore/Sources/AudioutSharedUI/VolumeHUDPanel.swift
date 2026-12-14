// SPDX-License-Identifier: GPL-2.0-or-later

import AppKit
import AudioutCore

/// The volume readout shown when Audiout consumes a hardware volume/mute key.
///
/// WHY IT EXISTS: while the Mac's default output cannot take a volume write
/// (our aggregate, or plain HDMI), `VolumeKeyInterceptor` swallows the key so
/// macOS never draws its own crossed-out HUD — which also means the press
/// produces no visible feedback at all. This replaces the system HUD for
/// exactly that state: same job, driven by the value we actually moved.
///
/// A transient, non-interactive panel — it never takes focus, never takes a
/// click, and holds for 1.5 s after the last press before fading out. Repeat
/// presses update it in place and re-arm the hold, so walking the volume up
/// reads as one continuous readout rather than a stutter of panels.
///
/// The pure content decision lives in ``Content`` — the same
/// decision/rendering split as `MenuBarStatus`/`StatusItemIcon`, so what the
/// HUD says is unit-testable without a window server.
@MainActor
public final class VolumeHUDPanel: NSPanel {

    /// What the HUD shows for a given volume/mute pair. Pure and
    /// AppKit-free-in-spirit (plain values only) so it can be asserted
    /// directly.
    public struct Content: Equatable {
        /// The glyph leading the track.
        public let symbolName: String
        /// The level number, shown whether or not the output is muted.
        public let text: String
        /// Muted: the number and the fill dim.
        public let isDimmed: Bool
        /// The VoiceOver announcement — worded in full sentences, unlike
        /// `text`, since it is spoken rather than read off a HUD.
        public let spokenDescription: String
    }

    /// Muted keeps the level on screen, dimmed: it is what unmuting returns
    /// to. The slash is what macOS's own volume HUD shows when muted.
    public static func content(volumePercent: Int, isMuted: Bool) -> Content {
        Content(symbolName: isMuted ? "speaker.slash.fill" : "speaker.fill",
                text: "\(volumePercent)%",
                isDimmed: isMuted,
                spokenDescription: isMuted ? "Volume muted" : "Volume \(volumePercent)%")
    }

    /// The track's fill, in steps (`0...VolumeStep.coarseDetents`). Muted
    /// keeps the level — the fill dims instead of draining, so it shows
    /// what unmuting returns to. The percent is scaled to the step count
    /// and quantised to the nearest QUARTER step rather than filled
    /// proportionally: `VolumeStep.next` snaps to a detent grid in INTEGER
    /// space (`round(i × 6.25)`), which is not an exact multiple of
    /// `100 / coarseDetents` — a raw proportional fill would visibly miss a
    /// whole step on the first press. Quarter-quantising lands every coarse
    /// detent on a mark and every `⇧⌥` fine detent on an exact quarter.
    public static func filledSegments(volumePercent: Int, isMuted: Bool) -> Double {
        let clamped = Double(min(max(volumePercent, 0), 100))
        let raw = clamped / 100 * VolumeStep.coarseDetents
        let quarterQuantised = (raw * 4).rounded() / 4
        return min(max(quarterQuantised, 0), VolumeStep.coarseDetents)
    }

    private static let panelSize = NSSize(width: 290, height: 62)
    private static let cornerRadius: CGFloat = 20
    /// How long the HUD holds after the last press, and how long it takes to
    /// fade out afterwards — matched to the system HUD's own feel.
    private static let holdDuration: TimeInterval = 1.5
    private static let fadeDuration: TimeInterval = 0.25
    /// Inset from the screen's visible corner.
    private static let screenInset: CGFloat = 16

    private let titleLabel = NSTextField(labelWithString: "Main Out")
    private let numberLabel = NSTextField(labelWithString: "")
    private let leadingGlyph = NSImageView()
    private let trailingGlyph = NSImageView()
    private let track = VolumeTrackView()
    private var dismissTimer: Timer?
    private var appliedSymbolName: String?
    private var shown = false

    /// `nil` = read the live `accessibilityDisplayShouldReduceMotion`. Tests
    /// drive both sides of the fade with this (SharedUI's Reduce Motion seam
    /// rule).
    public var test_reduceMotionOverride: Bool?

    /// The level number currently shown.
    public var test_text: String { numberLabel.stringValue }

    /// The colour the level number is drawn in.
    public var test_textColor: NSColor? { numberLabel.textColor }

    /// The colour the track's fill is drawn in.
    public var test_fillColor: NSColor { track.fillColor }

    /// The leading glyph's symbol name, or `nil` when it holds no image
    /// (`NSImage` only reports its own `symbolName` above our deployment
    /// floor, so the applied name is remembered alongside it).
    public var test_symbolName: String? { leadingGlyph.image == nil ? nil : appliedSymbolName }

    /// The step count the track is drawing. Reads the drawn value, not a
    /// separate target, so a `show` that stops updating the drawing fails.
    public var test_filledSegments: Double { Double(track.displayedSegments) }

    /// Each mark's weight (0 = not drawn), as the track draws them: read
    /// from the drawn fill position, never a separate target.
    public var test_markWeights: [CGFloat] {
        VolumeTrackView.markWeights(filled: track.displayedSegments, isMuted: track.isMuted)
    }

    /// Whether the HUD is currently up. Model state, not `isVisible`, so it
    /// stays true under `HeadlessRuntime` — where no window is ever ordered on
    /// screen.
    public var test_isShown: Bool { shown }

    /// The announcement string the last `show(...)` COMPUTED — not proof that
    /// anything reached VoiceOver. It is set beside the `NSAccessibility.post`
    /// rather than by it, so deleting that call leaves this, and the test that
    /// reads it, green while the HUD goes silent. Observing the post itself
    /// would mean a seam existing only for the test, which a one-line platform
    /// call does not earn.
    public private(set) var test_lastAnnouncement: String?

    /// Test-only: runs the private dismiss path directly, without waiting on
    /// the real hold timer — simulates a fade-out already in flight.
    public func test_simulateDismiss() { dismiss() }

    public init() {
        super.init(
            contentRect: NSRect(origin: .zero, size: Self.panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false)

        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        ignoresMouseEvents = true
        // A menu-bar app restores no windows (AudioutApp's AGENTS.md rule),
        // and a transient HUD least of all.
        isRestorable = false
        hidesOnDeactivate = false
        // The one owner is the app delegate's own property; AppKit must not
        // release this out from under it on close.
        isReleasedWhenClosed = false
        backgroundColor = .clear
        isOpaque = false
        // No window shadow: on a borderless clear window AppKit traces the
        // shadow from the glass's alpha and draws it as a hard 1 px dark rim
        // around the panel.
        hasShadow = false

        let bounds = NSRect(origin: .zero, size: Self.panelSize)
        let content = NSView(frame: bounds)
        content.autoresizingMask = [.width, .height]
        if #available(macOS 26, *) {
            // System glass follows the light/dark appearance and handles
            // Reduce Transparency itself, so no fallback cover goes on it.
            let glass = NSGlassEffectView(frame: bounds)
            glass.style = .regular
            glass.cornerRadius = Self.cornerRadius
            glass.contentView = content
            contentView = glass
        } else {
            let effectView = NSVisualEffectView(frame: bounds)
            effectView.material = .hudWindow
            effectView.state = .active
            effectView.wantsLayer = true
            effectView.layer?.cornerRadius = Self.cornerRadius
            effectView.layer?.masksToBounds = true
            // Opaque stand-in while Reduce Transparency is on. Installed BEFORE
            // the content — the cover composites above the blur and below the
            // content (its documented contract).
            ReduceTransparencyFallbackView.install(in: effectView)
            effectView.addSubview(content)
            contentView = effectView
        }

        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = .labelColor
        numberLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        numberLabel.alignment = .right
        trailingGlyph.image = Self.glyph("speaker.wave.3.fill")
        for glyph in [leadingGlyph, trailingGlyph] {
            glyph.contentTintColor = .secondaryLabelColor
            glyph.setContentHuggingPriority(.required, for: .horizontal)
            glyph.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        for view in [titleLabel, numberLabel, leadingGlyph, trailingGlyph, track] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            titleLabel.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            numberLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            numberLabel.firstBaselineAnchor.constraint(equalTo: titleLabel.firstBaselineAnchor),
            numberLabel.leadingAnchor.constraint(greaterThanOrEqualTo: titleLabel.trailingAnchor, constant: 8),

            leadingGlyph.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 13),
            leadingGlyph.centerYAnchor.constraint(equalTo: track.topAnchor,
                                                  constant: VolumeTrackView.trackHeight / 2),
            trailingGlyph.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            trailingGlyph.centerYAnchor.constraint(equalTo: leadingGlyph.centerYAnchor),

            // Owner's layout (Figma "Volume HUD", 2026-12-13): the track sits at
            // x 30–240, a fixed 210 pt, not stretched between the glyphs. The
            // glyph insets (13, 16) put the drawn symbols at x 16 and ending
            // at x 271: their image views are wider than the symbols.
            track.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 30),
            track.widthAnchor.constraint(equalToConstant: 210),
            track.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 10),
            track.heightAnchor.constraint(equalToConstant: VolumeTrackView.totalHeight),
        ])
    }

    private static func glyph(_ name: String) -> NSImage? {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .regular))
        image?.isTemplate = true
        return image
    }

    /// Show (or update) the HUD for the given Main Out level, positioned at
    /// the top-right of `screen` — the macOS 26+ system HUD region, and the
    /// corner the user is already glancing at for the menu-bar glyph.
    ///
    /// Appears instantly with no animation, exactly as the system HUD does; a
    /// call while it is already up updates the content in place, springs the
    /// fill to the new level (a jump under Reduce Motion), and re-arms the
    /// hold.
    public func show(volumePercent: Int, isMuted: Bool, on screen: NSScreen?) {
        let content = Self.content(volumePercent: volumePercent, isMuted: isMuted)
        leadingGlyph.image = Self.glyph(content.symbolName)
        appliedSymbolName = content.symbolName
        numberLabel.stringValue = content.text
        // Muted stays readable: secondary, not tertiary (owner's call).
        numberLabel.textColor = content.isDimmed ? .secondaryLabelColor : .labelColor
        track.isMuted = isMuted
        let target = CGFloat(Self.filledSegments(volumePercent: volumePercent, isMuted: isMuted))
        // Spring only when the HUD is already up: first appearance is instant,
        // like the system HUD, and Reduce Motion always jumps. The animator
        // starts from the value currently drawn, so a held key retargets
        // mid-flight instead of restarting or queuing; velocity starts at zero.
        if shown && !reduceMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = VolumeTrackView.fillSpring().settlingDuration
                self.track.animator().displayedSegments = target
            }
        } else {
            track.displayedSegments = target
        }

        if let visibleFrame = (screen ?? NSScreen.main)?.visibleFrame {
            setFrameOrigin(NSPoint(
                x: visibleFrame.maxX - Self.panelSize.width - Self.screenInset,
                y: visibleFrame.maxY - Self.panelSize.height - Self.screenInset))
        }

        dismissTimer?.invalidate()
        alphaValue = 1
        shown = true
        // NEVER put a real window on screen under `swift test` or a headless
        // harness — the same gate `ControlPanelWindowController.show` uses.
        // Everything else still runs, so headless assertions stay as strong.
        if !HeadlessRuntime.isActive {
            orderFront(nil)
        }
        dismissTimer = Timer.scheduledTimer(
            withTimeInterval: Self.holdDuration, repeats: false
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismiss() }
        }

        // VoiceOver announcement (same idiom as `PopoverController
        // .postAnnouncement`). Not gated on `HeadlessRuntime.isActive` — this
        // is not on-screen presentation, it reaches no assistive technology
        // under test, and neither existing announcement site gates it either.
        test_lastAnnouncement = content.spokenDescription
        NSAccessibility.post(
            element: self,
            notification: .announcementRequested,
            userInfo: [
                .announcement: content.spokenDescription,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ])
    }

    private var reduceMotion: Bool {
        test_reduceMotionOverride ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private func dismiss() {
        dismissTimer?.invalidate()
        dismissTimer = nil
        shown = false
        guard !reduceMotion else {
            finishDismiss()
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            // A newer `show()` may have already re-shown the panel by the
            // time this runs — never start (or land) a fade meant for a dismiss
            // that no longer applies.
            guard !self.shown else { return }
            context.duration = Self.fadeDuration
            self.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated { self?.finishDismiss() }
        }
    }

    /// The actual "go away" — shared by the Reduce Motion path (synchronous)
    /// and the fade's completion (async, up to `fadeDuration` later). Guarded
    /// on `shown`: a keypress mid-fade calls `show()`, which sets `shown =
    /// true` again, and this stale fade's completion must then be a no-op —
    /// otherwise it orders the just-reshown panel back out from under it.
    private func finishDismiss() {
        guard !shown else { return }
        orderOut(nil)
        alphaValue = 1
    }
}

/// The level track: a 5 pt capsule filled from the left in the label colour,
/// with up to 17 small marks under it (one per step) that show only near the
/// fill end and fade with distance from it. Custom-drawn: `NSSlider` cannot be
/// made non-interactive without disabling it (which greys it), and has no
/// marks that follow the fill.
private final class VolumeTrackView: NSView {

    static let trackHeight: CGFloat = 5
    private static let markGap: CGFloat = 1
    private static let markWidth: CGFloat = 1.5
    private static let markHeight: CGFloat = 4
    static let totalHeight = trackHeight + markGap + markHeight

    /// The level drawn right now, in steps. Always set from
    /// `VolumeHUDPanel.filledSegments(volumePercent:isMuted:)`, never a raw
    /// percentage, so one press moves exactly one mark; while the fill
    /// springs the panel drives it through `animator()`, and the marks follow
    /// because they are weighted from this value.
    @objc dynamic var displayedSegments: CGFloat = 0 {
        didSet { needsDisplay = true }
    }
    var isMuted = false {
        didSet { needsDisplay = true }
    }

    var fillColor: NSColor { isMuted ? .tertiaryLabelColor : .labelColor }

    /// Critically damped (damping = 2 × √(stiffness × mass)), so no overshoot.
    static func fillSpring() -> CASpringAnimation {
        let spring = CASpringAnimation()
        spring.mass = 1
        spring.stiffness = 2500
        spring.damping = 100
        spring.duration = spring.settlingDuration
        return spring
    }

    override class func defaultAnimation(forKey key: NSAnimatablePropertyKey) -> Any? {
        key == "displayedSegments" ? fillSpring() : super.defaultAnimation(forKey: key)
    }

    /// Weight of each mark 0…16 from its distance in steps to the fill end:
    /// 1 at 0, 0.5 at 1, 0.25 at 2, 0.10 at 3, 0 from 3.5, linear between.
    /// Muted draws no marks.
    static func markWeights(filled: CGFloat, isMuted: Bool) -> [CGFloat] {
        let steps = Int(VolumeStep.coarseDetents)
        guard !isMuted else { return Array(repeating: 0, count: steps + 1) }
        let points: [(CGFloat, CGFloat)] = [(0, 1), (1, 0.5), (2, 0.25), (3, 0.10), (3.5, 0)]
        return (0...steps).map { i in
            let d = abs(CGFloat(i) - filled)
            guard let upper = points.firstIndex(where: { $0.0 >= d }) else { return 0 }
            guard upper > 0 else { return points[0].1 }
            let (d0, w0) = points[upper - 1], (d1, w1) = points[upper]
            return w0 + (w1 - w0) * (d - d0) / (d1 - d0)
        }
    }

    /// Non-interactive: a HUD readout takes no click.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Colours are resolved on every pass, never cached at construction:
    /// caching a `Tokens` value would freeze it across an appearance or
    /// accent change. No change observer is added because `VolumeHUDPanel`
    /// pushes a fresh value on every `show(...)` and the HUD's whole visible
    /// life is under 1.75 s from that push.
    override func draw(_ dirtyRect: NSRect) {
        let steps = CGFloat(VolumeStep.coarseDetents)
        guard bounds.width > 0, steps > 0, let context = NSGraphicsContext.current?.cgContext else { return }
        let width = bounds.width
        let trackRect = NSRect(x: 0, y: bounds.height - Self.trackHeight,
                               width: width, height: Self.trackHeight)
        let radius = Self.trackHeight / 2
        let trackPath = NSBezierPath(roundedRect: trackRect, xRadius: radius, yRadius: radius)
        Tokens.Color.hudTrackEmpty.setFill()
        trackPath.fill()

        let fillWidth = width * min(max(displayedSegments / steps, 0), 1)
        if fillWidth > 0 {
            context.saveGState()
            trackPath.addClip()
            fillColor.setFill()
            NSRect(x: 0, y: trackRect.minY, width: fillWidth, height: trackRect.height).fill()
            context.restoreGState()
        }

        let markTop = trackRect.minY - Self.markGap
        NSColor.secondaryLabelColor.setFill()
        for (i, weight) in Self.markWeights(filled: displayedSegments, isMuted: isMuted).enumerated() where weight > 0 {
            let centre = width * CGFloat(i) / steps
            let x = min(max(centre - Self.markWidth / 2, 0), width - Self.markWidth)
            let rect = NSRect(x: x, y: markTop - Self.markHeight, width: Self.markWidth, height: Self.markHeight)
            context.saveGState()
            context.setAlpha(weight)
            NSBezierPath(roundedRect: rect, xRadius: Self.markWidth / 2, yRadius: Self.markWidth / 2).fill()
            context.restoreGState()
        }
    }
}
