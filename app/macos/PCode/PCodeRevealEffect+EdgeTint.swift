import AppKit
import CoreGraphics

extension PCodeRevealEffectRenderer {
    /// How far behind the frontier (in sweep points) the `.edgeTint` accent reaches. Wider than
    /// the alpha feather so the tint is still visible where glyphs are already fairly opaque.
    static func edgeTintBand(_ params: PCodeRevealEffectParams) -> CGFloat {
        max(8, params.featherWidth) * 2.25
    }

    /// Classic alpha feather, plus an accent tint on the glyphs near the frontier that cools to
    /// their normal colour over `edgeTintBand` points.
    ///
    /// The line is drawn into a transparency layer, the tint gradient is composited with
    /// `.sourceAtop` (so only already-painted pixels take the tint and their alpha is kept), and
    /// then the usual `.destinationIn` feather fades the leading edge. Anything the fragment
    /// paints on this line, inline code pill backgrounds included, picks up the tint too.
    /// Cost per frame: one fragment draw into a layer plus two gradient fills, about the same as
    /// `.feather`.
    static func drawEdgeTint(_ l: PCodeRevealFrontierLine) {
        let context = l.context
        let lineRect = l.lineRect
        let clipRight = min(lineRect.maxX, l.revealX)
        guard clipRight > lineRect.minX else { return }
        let clippedRect = CGRect(x: lineRect.minX, y: lineRect.minY, width: clipRight - lineRect.minX, height: lineRect.height)

        context.saveGState()
        context.clip(to: clippedRect)
        context.beginTransparencyLayer(in: clippedRect, auxiliaryInfo: nil)
        l.fragment.draw(at: l.fragmentFrame.origin, in: context)
        applyEdgeTint(l, in: clippedRect)
        applyTrailingFade(l, in: clippedRect)
        context.endTransparencyLayer()
        context.restoreGState()
    }

    /// `.blurRise` drawn into one transparency layer, then the edge tint composited `.sourceAtop`
    /// so it colours the blurred, offset glyphs (and the plain run behind the blur band) exactly
    /// where they land. Costs one extra layer and gradient over `.blurRise`.
    static func drawBlurRiseTint(_ l: PCodeRevealFrontierLine) {
        let lineRect = l.lineRect
        let clipRight = min(lineRect.maxX, l.revealX)
        guard clipRight > lineRect.minX else { return }
        let margin = overdrawMargin(.blurRiseTint, l.params)
        let layerRect = CGRect(
            x: lineRect.minX, y: lineRect.minY - margin,
            width: clipRight - lineRect.minX, height: lineRect.height + margin * 2)
        let context = l.context
        context.saveGState()
        context.clip(to: layerRect)
        context.beginTransparencyLayer(in: layerRect, auxiliaryInfo: nil)
        drawBlurRise(l)
        applyEdgeTint(l, in: layerRect)
        context.endTransparencyLayer()
        context.restoreGState()
    }

    /// The tint `distance` (0 at the edge, 1 at the end of the tail) behind the frontier: the
    /// chosen colour at the crest, drifting to a neighbouring hue as it cools into the text.
    static func coolingColor(_ tint: NSColor, distance: CGFloat) -> NSColor {
        let hue = (tint.hueComponent + 0.12 * min(1, max(0, distance))).truncatingRemainder(dividingBy: 1)
        return NSColor(
            colorSpace: .sRGB, hue: hue, saturation: tint.saturationComponent,
            brightness: tint.brightnessComponent, alpha: 1)
    }

    static func applyEdgeTint(_ l: PCodeRevealFrontierLine, in rect: CGRect) {
        let strength = min(1, max(0, l.params.tintStrength))
        let bandStartX = l.revealX - edgeTintBand(l.params)
        // Nothing of the band is on this line (only possible for a line the caller still routes here).
        guard strength > 0, bandStartX < rect.maxX,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              // Resolve dynamic colours (the accent) against the appearance current while drawing.
              let tint = l.params.tintColor.usingColorSpace(.sRGB)
        else { return }
        // Ease-in falloff (~t^1.6): a bright crest at the edge with a long, faint tail.
        let stops: [(CGFloat, CGFloat)] = [(0, 0), (0.3, 0.13), (0.55, 0.38), (0.8, 0.7), (1, 1)]
        let colors = stops.map { coolingColor(tint, distance: 1 - $0.0).withAlphaComponent($0.1 * strength).cgColor }
        guard let gradient = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: stops.map(\.0))
        else { return }
        l.context.saveGState()
        l.context.setBlendMode(.sourceAtop)
        l.context.drawLinearGradient(
            gradient,
            start: CGPoint(x: bandStartX, y: rect.midY),
            end: CGPoint(x: l.revealX, y: rect.midY),
            options: [])
        l.context.restoreGState()
    }
}
