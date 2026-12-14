// SPDX-License-Identifier: GPL-2.0-or-later

import AppKit
import AudioutCore

/// Builds the menu-bar status item's `NSImage` from the pure
/// `MenuBarStatus` decision. Extracted out of `AudioutApp.StatusItemController`
/// so the image is unit-testable — `AudioutApp` is the bare executable target,
/// which the test target cannot import.
///
/// **Menu-bar status items must ALWAYS be template images.** That is the
/// macOS platform convention: the system then guarantees legibility against
/// any wallpaper, vibrancy, and menu-bar appearance, light or dark. An earlier
/// version of this rendering layered an
/// `NSImage.SymbolConfiguration(paletteColors: [.controlAccentColor])` plus
/// `isTemplate = false` onto the streaming state — on an accent-matched
/// wallpaper (e.g. blue accent, blue desktop) that made the streaming icon
/// nearly unreadable, the exact failure template rendering exists to prevent.
/// Do not reintroduce a palette/accent path here. The `.audiout` style is a
/// 22 × 18 pt drawing in black at some alpha or clear: a hi-fi speaker (a
/// redraw of the `hifispeaker` symbol, from the Figma design) with three
/// upright rings to its right. Each ring is solid on the speaker's side and
/// fades towards its far side. The rings light from the inside out with
/// volume while anything plays (all dim when idle); the speaker is an outline when nothing plays and solid while
/// streaming; connecting pulses the rings outward.
/// The
/// `.speaker` style is the stock SF Symbol for the state
/// (`MenuBarStatus.symbolName`) with its waves filled to the volume.
public enum StatusItemIcon {

    /// Builds the status button's image. The image carries no accessibility
    /// description: the button speaks for itself. `pulseElapsed` is the time
    /// since the connecting pulse began; 0 is the pulse's first frame.
    /// `blend` is how far each ring, the speaker's fill and the slash are
    /// turned on part-way through a fade; nil draws the state at rest.
    /// `pulseWeight` eases the connecting pulse in over the rings `blend`
    /// shows: 0 draws only `blend`'s rings, 1 only the pulse.
    public static func make(style: MenuBarIconStyle,
                            state: MenuBarStatus.State,
                            masterVolumePercent: Int,
                            isMuted: Bool,
                            increaseContrast: Bool,
                            pulseElapsed: TimeInterval = 0,
                            blend: MenuBarStatus.IconBlend? = nil,
                            pulseWeight: Double = 1) -> NSImage? {
        switch style {
        case .speaker:
            let image = NSImage(
                systemSymbolName: MenuBarStatus.symbolName(for: state),
                variableValue: isMuted ? 0 : Double(masterVolumePercent) / 100,
                accessibilityDescription: nil)
            image?.isTemplate = true
            return image
        case .audiout:
            let unlit: CGFloat = increaseContrast ? 0.55 : 0.30
            let shown = blend ?? MenuBarStatus.IconBlend.resting(
                state: state, percent: masterVolumePercent, isMuted: isMuted)
            let lights = state == .connecting && !isMuted
                ? MenuBarStatus.connectingRings(shown.rings, elapsed: pulseElapsed, weight: pulseWeight)
                : shown.rings
            let ringAlphas = lights.map { unlit + (1 - unlit) * CGFloat($0) }
            let look = Look(state)
            let image = NSImage(size: NSSize(width: 22, height: 18), flipped: true) { _ in
                guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
                ctx.saveGState()
                ctx.scaleBy(x: 0.1, y: 0.1)
                draw(look, solidity: CGFloat(shown.solidity), slash: CGFloat(shown.slash),
                     ringsAway: CGFloat(shown.ringsAway), ringAlphas: ringAlphas, in: ctx)
                ctx.restoreGState()
                return true
            }
            image.isTemplate = true
            return image
        }
    }

    // MARK: - The drawn icon
    //
    // Every number below is in tenths of a point (the design's 10× units) on
    // a 220 × 180 frame; `make` scales the context by 0.1 once. The numbers
    // are the Figma page "Menu bar icon · hi-fi rings (R2)".

    private enum Look {
        case rings, ringsWithWooferMark, markAlone

        init(_ state: MenuBarStatus.State) {
            switch state {
            case .failure(let whileStreaming), .needsPassword(let whileStreaming):
                self = whileStreaming ? .ringsWithWooferMark : .markAlone
            case .streaming, .idle, .connecting: self = .rings
            }
        }
    }

    /// One ring: its ellipse, the width of its stroke inside that ellipse, and
    /// its fade from left to right as (position, alpha) stops. The design
    /// paints the fade in greys; a template keeps only alpha, so each grey g
    /// at opacity a became alpha a × (1 − g).
    private struct Ring {
        let frame: CGRect
        let width: CGFloat
        let fade: [(CGFloat, CGFloat)]
    }

    private static let outerFade: [(CGFloat, CGFloat)] =
        [(0, 1), (0.34, 0.985), (0.49, 0.83), (0.65, 0.46), (0.81, 0.37), (1, 0.40)]
    private static let rings = [
        Ring(frame: CGRect(x: 112, y: 57, width: 35, height: 70), width: 13, fade: outerFade),
        Ring(frame: CGRect(x: 134.5, y: 34.5, width: 50, height: 110), width: 14,
             fade: [(0, 1), (0.34, 0.99), (0.45, 0.88), (0.59, 0.52), (0.72, 0.41),
                    (0.79, 0.36), (0.87, 0), (1, 0)]),
        Ring(frame: CGRect(x: 163.5, y: 12, width: 52, height: 155), width: 15, fade: outerFade),
    ]
    /// The mute slash through the speaker, from its top end, (1.2, 1) pt,
    /// `fraction` of the way to its bottom end, (10.1, 17) pt.
    private static func slash(upTo fraction: CGFloat) -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 12, y: 10))
        path.addLine(to: CGPoint(x: 12 + 89 * fraction, y: 10 + 160 * fraction))
        return path
    }
    private static let black = CGColor(gray: 0, alpha: 1)

    /// Paint order: rings, speaker, then the mark or the slash. `solidity`,
    /// `slash` and `ringsAway` run 0 to 1; between them the speaker fills from
    /// the bottom, the slash and its clear band through the speaker draw
    /// themselves from the top end, and the rings slide 6 pt right as they fade
    /// while the speaker slides to the middle of the icon (5.35 pt right),
    /// where a muted speaker sits alone.
    private static func draw(_ look: Look, solidity: CGFloat, slash slashAmount: CGFloat,
                             ringsAway: CGFloat, ringAlphas: [CGFloat], in ctx: CGContext) {
        // (a) Rings. Those sharing an alpha share one layer, so where two cross
        // the later one covers the earlier, as opaque paint does in the design,
        // instead of the two alphas adding up. Brighter layers go first: the
        // design puts the dim rings' group above the lit ones.
        if look != .markAlone && ringsAway < 1 {
            var alphas: [CGFloat] = []
            for alpha in ringAlphas where !alphas.contains(alpha) { alphas.append(alpha) }
            for alpha in alphas.sorted(by: >) {
                ctx.saveGState()
                ctx.translateBy(x: 60 * ringsAway, y: 0)
                ctx.setAlpha(alpha * (1 - ringsAway))
                drawLayer(in: ctx, erasing: []) {
                    for (ring, ringAlpha) in zip(rings, ringAlphas) where ringAlpha == alpha {
                        draw(ring, in: ctx)
                    }
                }
                ctx.restoreGState()
            }
        }

        // (b) Speaker: the cabinet's frame at (5, 20), 103 × 140, corner 25.
        // Part-way through a fill the solid rises from the cabinet's bottom
        // like a level meter: solid below the fill line, outline above it.
        // A mute's clear band is cut out of the speaker only. The speaker, its
        // slash and its band move together towards the middle.
        ctx.saveGState()
        ctx.translateBy(x: 53.5 * ringsAway, y: 0)
        ctx.setFillColor(black)
        ctx.setStrokeColor(black)
        let slashBand = slashAmount > 0
            ? [slash(upTo: slashAmount).copy(strokingWithWidth: 40, lineCap: .round,
                                             lineJoin: .round, miterLimit: 10)]
            : []
        drawLayer(in: ctx, erasing: slashBand) {
        let fillLine = 160 - 140 * solidity
        if solidity < 1 {
            ctx.saveGState()
            ctx.clip(to: CGRect(x: 0, y: 0, width: 220, height: fillLine))
            ctx.setLineWidth(13)
            ctx.addPath(roundedRect(x: 11.5, y: 26.5, width: 90, height: 127, corner: 18.5))
            ctx.strokePath()
            ctx.setLineWidth(8.5)
            ctx.strokeEllipse(in: circle(x: 56.5, y: 58.5, radius: 11.25))
            ctx.setLineWidth(16)
            ctx.strokeEllipse(in: circle(x: 56.5, y: 110.25, radius: 18.75))
            ctx.restoreGState()
        }
        if solidity > 0 {
            ctx.saveGState()
            ctx.clip(to: CGRect(x: 0, y: fillLine, width: 220, height: 180 - fillLine))
            let speaker = CGMutablePath()
            speaker.addPath(roundedRect(x: 5, y: 20, width: 103, height: 140, corner: 25))
            speaker.addEllipse(in: circle(x: 56.5, y: 56.25, radius: 15.75))
            speaker.addEllipse(in: circle(x: 56.5, y: 56.25, radius: 7.25))
            speaker.addEllipse(in: circle(x: 56.5, y: 112, radius: 27.75))
            if look != .ringsWithWooferMark {
                speaker.addEllipse(in: circle(x: 56.5, y: 112, radius: 11))
            }
            ctx.addPath(speaker)
            ctx.fillPath(using: .evenOdd)
            ctx.restoreGState()
        }
        }

        // (c) The mark or the slash.
        switch look {
        case .rings:
            if slashAmount > 0 {
                ctx.setLineWidth(15)
                ctx.setLineCap(.round)
                ctx.addPath(slash(upTo: slashAmount))
                ctx.strokePath()
            }
            ctx.restoreGState()
        case .ringsWithWooferMark:
            ctx.restoreGState()
            ctx.addPath(roundedRect(x: 52, y: 90, width: 9, height: 26, corner: 4.5))
            ctx.fillPath()
            ctx.fillEllipse(in: circle(x: 56.5, y: 125.5, radius: 4.75))
        case .markAlone:
            ctx.restoreGState()
            ctx.addPath(roundedRect(x: 143, y: 35, width: 20, height: 70, corner: 10))
            ctx.fillPath()
            ctx.fillEllipse(in: circle(x: 153, y: 131, radius: 11))
        }
    }

    /// One ring at full strength: its band cleared first, then filled with
    /// its left-to-right fade.
    private static func draw(_ ring: Ring, in ctx: CGContext) {
        let band = CGPath(ellipseIn: ring.frame.insetBy(dx: ring.width / 2, dy: ring.width / 2),
                          transform: nil)
            .copy(strokingWithWidth: ring.width, lineCap: .butt, lineJoin: .miter, miterLimit: 10)
        let fade = CGGradient(colorSpace: CGColorSpaceCreateDeviceGray(),
                              colorComponents: ring.fade.flatMap { [0, $0.1] },
                              locations: ring.fade.map(\.0), count: ring.fade.count)!
        ctx.saveGState()
        ctx.setBlendMode(.clear)
        ctx.addPath(band)
        ctx.fillPath()
        ctx.setBlendMode(.normal)
        ctx.addPath(band)
        ctx.clip()
        ctx.drawLinearGradient(fade,
                               start: CGPoint(x: ring.frame.minX, y: ring.frame.midY),
                               end: CGPoint(x: ring.frame.maxX, y: ring.frame.midY),
                               options: [])
        ctx.restoreGState()
    }

    /// Draws `body` into its own layer, clears `erasing` out of that layer,
    /// then composites it, so the clearing never touches what is below.
    private static func drawLayer(in ctx: CGContext, erasing: [CGPath], body: () -> Void) {
        ctx.saveGState()
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        body()
        ctx.setBlendMode(.destinationOut)
        ctx.setFillColor(black)
        for path in erasing {
            ctx.addPath(path)
            ctx.fillPath()
        }
        ctx.endTransparencyLayer()
        ctx.restoreGState()
    }

    private static func roundedRect(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat,
                                    corner: CGFloat) -> CGPath {
        CGPath(roundedRect: CGRect(x: x, y: y, width: width, height: height),
               cornerWidth: corner, cornerHeight: corner, transform: nil)
    }

    private static func circle(x: CGFloat, y: CGFloat, radius: CGFloat) -> CGRect {
        CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2)
    }
}
