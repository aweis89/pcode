import AppKit
import CoreGraphics

/// How the single frontier line of a `.inkSweep` reveal is drawn.
///
/// Lines fully behind the frontier always draw normally and lines past it are skipped; only
/// the line the frontier is crossing goes through `RevealEffectRenderer`. Every effect is
/// a pure function of the frontier position (no per-glyph clocks), so it costs nothing once a
/// block has settled and never changes layout: any vertical "rise" is a draw-time offset that
/// stays inside the line's own rect.
enum RevealEffect: String, CaseIterable, Identifiable {
    /// Soft alpha feather at the leading edge (the shipped default).
    case feather
    /// Glyphs in the feather band start blurred and slightly low, sharpening and lifting into place.
    case blurRise
    /// Glyphs in the feather band carry an accent tint that cools to the normal text colour.
    case edgeTint
    /// Whole words fade (and lift slightly) in one after another instead of a continuous sweep.
    case wordFade
    /// `.blurRise` with the `.edgeTint` accent on top (the two only touch shape vs. colour).
    case blurRiseTint

    var id: String { rawValue }

    /// The effect for the Settings toggles: each on its own, both combined, or neither.
    static func from(blurRise: Bool, edgeTint: Bool) -> RevealEffect {
        switch (blurRise, edgeTint) {
        case (true, true): .blurRiseTint
        case (true, false): .blurRise
        case (false, true): .edgeTint
        case (false, false): .feather
        }
    }

    var usesTint: Bool { self == .edgeTint || self == .blurRiseTint }

    var title: String {
        switch self {
        case .feather: "Feather (current)"
        case .blurRise: "Blur + rise"
        case .edgeTint: "Edge tint"
        case .wordFade: "Word fade"
        case .blurRiseTint: "Blur + rise + tint"
        }
    }
}

/// Tunables shared by every effect; the playground exposes them as sliders.
struct RevealEffectParams: Equatable {
    /// Width of the leading-edge band in sweep points (also the classic alpha feather width).
    var featherWidth: CGFloat = 48
    /// Maximum blur radius at the very leading edge (`.blurRise`).
    var blurRadius: CGFloat = 3.5
    /// Maximum downward draw offset at the leading edge (`.blurRise`, `.wordFade`).
    var rise: CGFloat = 3
    /// Slider ranges in Settings (the playground goes wider).
    static let featherWidthRange: ClosedRange<CGFloat> = 16...160
    static let blurRadiusRange: ClosedRange<CGFloat> = 0...8
    static let riseRange: ClosedRange<CGFloat> = -6...6
    static let tintStrengthRange: ClosedRange<CGFloat> = 0...1

    /// The Settings tunables while an effect is on; the built-in defaults for the plain
    /// feather, so moving a slider never changes the shipped reveal.
    static func effective(
        for effect: RevealEffect, tuned: RevealEffectParams, accent: NSColor = .pcodeAccent
    ) -> RevealEffectParams {
        var params = effect == .feather ? RevealEffectParams() : tuned
        params.tintColor = accent
        return params
    }

    /// Accent colour for `.edgeTint`.
    var tintColor: NSColor = .pcodeAccent
    /// Peak tint mix `0...1` at the leading edge (`.edgeTint`).
    var tintStrength: CGFloat = 0.85
}

/// Everything an effect needs to draw the one line the frontier is crossing.
struct RevealFrontierLine {
    let context: CGContext
    let fragment: NSTextLayoutFragment
    /// The fragment's frame in view coordinates (flipped).
    let fragmentFrame: CGRect
    let line: NSTextLineFragment
    /// The full line rect in view coordinates, already widened to keep quote bars visible.
    let lineRect: CGRect
    /// View-space x of the reveal frontier on this line; nothing right of it may show.
    let revealX: CGFloat
    /// Sweep-space offset where this line starts (the frontier is `revealX - lineOriginX + lineStart`).
    let lineStart: CGFloat
    let params: RevealEffectParams

    /// View-space x where this line's glyphs start.
    var lineOriginX: CGFloat { fragmentFrame.origin.x + line.typographicBounds.origin.x }
}

enum RevealEffectRenderer {
    /// How far (sweep points) the frontier must pass a line before it draws as plain text. Also
    /// how far past the end the reveal queue runs, so the last glyphs finish animating instead
    /// of snapping when the block completes.
    static func settleWidth(_ effect: RevealEffect, _ params: RevealEffectParams) -> CGFloat {
        let feather = max(8, params.featherWidth)
        guard effect.usesTint else { return feather }
        return max(feather, edgeTintBand(params))
    }

    /// Extra margin a frontier line's dirty rect needs so offsets and blur halos are repainted.
    /// Returns `0` for effects that stay strictly inside `lineRect` (`.feather`, `.edgeTint`) so
    /// live sessions never expand their per-frame dirty rects.
    static func overdrawMargin(_ effect: RevealEffect, _ params: RevealEffectParams) -> CGFloat {
        switch effect {
        case .feather, .edgeTint: 0
        case .wordFade: ceil(abs(params.rise)) + 2
        case .blurRise, .blurRiseTint: ceil(max(0, params.blurRadius) * 2 + abs(params.rise)) + 2
        }
    }

    static func drawFrontierLine(_ effect: RevealEffect, _ line: RevealFrontierLine) {
        switch effect {
        case .feather: drawFeather(line)
        case .blurRise: drawBlurRise(line)
        case .edgeTint: drawEdgeTint(line)
        case .wordFade: drawWordFade(line)
        case .blurRiseTint: drawBlurRiseTint(line)
        }
    }

    /// The classic alpha feather: draw the line clipped at the frontier, then fade its last
    /// `featherWidth` points to transparent with a `.destinationIn` gradient.
    static func drawFeather(_ l: RevealFrontierLine) {
        let context = l.context
        let lineRect = l.lineRect
        let clipRight = min(lineRect.maxX, l.revealX)
        guard clipRight > lineRect.minX else { return }
        let clippedRect = CGRect(x: lineRect.minX, y: lineRect.minY, width: clipRight - lineRect.minX, height: lineRect.height)

        context.saveGState()
        context.clip(to: clippedRect)
        context.beginTransparencyLayer(in: clippedRect, auxiliaryInfo: nil)
        l.fragment.draw(at: l.fragmentFrame.origin, in: context)
        applyTrailingFade(l, in: clippedRect)
        context.endTransparencyLayer()
        context.restoreGState()
    }

    /// Opacity across a reveal's soft edge, solid to clear. Eased at both ends: a straight ramp
    /// shows as a visible line where it meets the solid text.
    static let softEdge: [(location: CGFloat, alpha: CGFloat)] = [
        (0, 1), (0.25, 0.844), (0.5, 0.5), (0.75, 0.156), (1, 0),
    ]

    private static let softEdgeGradient: CGGradient? = CGColorSpace(name: CGColorSpace.sRGB).flatMap {
        CGGradient(
            colorsSpace: $0,
            colors: softEdge.map { CGColor(gray: 1, alpha: $0.alpha) } as CFArray,
            locations: softEdge.map(\.location))
    }

    /// Fade the current transparency layer to clear over the `featherWidth` points before the
    /// frontier. Effects can reuse this so their band ends in the same soft edge.
    static func applyTrailingFade(_ l: RevealFrontierLine, in rect: CGRect) {
        let feather = max(8, l.params.featherWidth)
        let gradStartX = max(rect.minX, l.revealX - feather)
        let gradEndX = l.revealX
        guard gradEndX > gradStartX, let gradient = softEdgeGradient else { return }
        l.context.saveGState()
        l.context.setBlendMode(.destinationIn)
        l.context.drawLinearGradient(
            gradient,
            start: CGPoint(x: gradStartX, y: rect.midY),
            end: CGPoint(x: gradEndX, y: rect.midY),
            options: [.drawsBeforeStartLocation])
        l.context.restoreGState()
    }
}
