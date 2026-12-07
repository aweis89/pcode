import AppKit
import CoreGraphics

extension PCodeRevealEffectRenderer {
    /// Whole words fade in one after another and lift (or drop, for negative `rise`) into place.
    ///
    /// A "word" is a maximal run of non-whitespace characters, so trailing punctuation rides with
    /// its word and an unbroken URL or code span is one big word. A word starts appearing only
    /// once the frontier has passed its end (nothing right of `revealX` is ever painted), with
    /// eased progress `p = clamp((revealX - wordEndX) / featherWidth)`. Because every word ends
    /// at or before the line's end and the caller keeps routing a line here until the frontier
    /// is `featherWidth` past that end, the last word reaches `p = 1` exactly as the line settles.
    ///
    /// Each word is clipped to the span from the previous word's end to its own end (so the
    /// whitespace before it, and any inline-code background across it, goes with it), drawn into
    /// a transparency layer at alpha `p` and offset by `rise·(1-p)`. Fully revealed words at the
    /// start of the line are drawn together in a single pass.
    ///
    /// Per frame: one UTF-16 scan of the line plus two `locationForCharacter` calls per word, one
    /// clipped fragment draw for the settled prefix, and one clipped fragment draw (in its own
    /// transparency layer) per fading word, typically 2–5 at the default band width.
    static func drawWordFade(_ l: PCodeRevealFrontierLine) {
        guard let spans = wordEnds(l) else {
            drawFeather(l)
            return
        }
        let context = l.context
        let lineRect = l.lineRect
        let feather = max(8, l.params.featherWidth)
        let rise = l.params.rise

        // Leading decoration (blockquote bars, list gutters) left of the first word's overhang:
        // draw plainly, clipped at the frontier. Keep the 6pt overhang margin immediately left of
        // `lineOriginX` with word 0 so a leading inline-code pill or italic glyph rises with it.
        let firstSpanStart = max(lineRect.minX, l.lineOriginX - 6)
        let decorRight = min(firstSpanStart, l.revealX)
        if decorRight > lineRect.minX {
            drawClipped(l, CGRect(x: lineRect.minX, y: lineRect.minY, width: decorRight - lineRect.minX, height: lineRect.height))
        }

        var spanStart = firstSpanStart
        var settledEnd: CGFloat?
        let lastIndex = spans.count - 1
        for (i, end) in spans.enumerated() {
            defer { spanStart = end }
            let raw = (l.revealX - end) / feather
            if raw <= 0 { break } // Ends are strictly increasing, so every later word is hidden too.
            // Let the last word carry any right overhang (inline-code pill cap, italic slant) up to
            // `lineRect.maxX` without ever painting past `revealX`.
            let clipEnd = i == lastIndex ? max(end, min(lineRect.maxX, l.revealX)) : end
            if raw >= 1 {
                settledEnd = clipEnd
                continue
            }
            if let settled = settledEnd {
                drawClipped(l, CGRect(x: firstSpanStart, y: lineRect.minY, width: settled - firstSpanStart, height: lineRect.height))
                settledEnd = nil
            }
            let inv = 1 - raw
            let p = 1 - inv * inv * inv // cubic ease-out
            let rect = CGRect(x: spanStart, y: lineRect.minY, width: clipEnd - spanStart, height: lineRect.height)
            guard rect.width > 0 else { continue }
            context.saveGState()
            context.translateBy(x: 0, y: rise * (1 - p))
            context.clip(to: rect)
            context.setAlpha(p)
            context.beginTransparencyLayer(in: rect, auxiliaryInfo: nil)
            l.fragment.draw(at: l.fragmentFrame.origin, in: context)
            context.endTransparencyLayer()
            context.restoreGState()
        }
        if let settled = settledEnd {
            drawClipped(l, CGRect(x: firstSpanStart, y: lineRect.minY, width: settled - firstSpanStart, height: lineRect.height))
        }
    }

    private static func drawClipped(_ l: PCodeRevealFrontierLine, _ rect: CGRect) {
        guard rect.width > 0 else { return }
        l.context.saveGState()
        l.context.clip(to: rect)
        l.fragment.draw(at: l.fragmentFrame.origin, in: l.context)
        l.context.restoreGState()
    }

    /// View-space x of each word's end on the frontier line, in increasing order, or nil when the
    /// line has no words or its positions don't read left to right (RTL, odd layouts).
    private static func wordEnds(_ l: PCodeRevealFrontierLine) -> [CGFloat]? {
        let line = l.line
        let text = line.attributedString.string as NSString
        let range = line.characterRange
        guard range.location != NSNotFound, range.length > 0, NSMaxRange(range) <= text.length else { return nil }
        let width = line.typographicBounds.width
        let originX = l.lineOriginX
        let slack: CGFloat = 1

        var ends: [CGFloat] = []
        ends.reserveCapacity(16)
        var lastX: CGFloat = 0
        var index = range.location
        let upper = NSMaxRange(range)
        while index < upper {
            while index < upper, isSpace(text.character(at: index)) { index += 1 }
            guard index < upper else { break }
            let start = index
            while index < upper, !isSpace(text.character(at: index)) { index += 1 }
            let startX = line.locationForCharacter(at: start).x
            let endX = index < upper ? line.locationForCharacter(at: index).x : width
            let clampedEnd = min(endX, width)
            guard startX.isFinite, endX.isFinite,
                  startX >= lastX - slack, endX > startX, clampedEnd > lastX, endX <= width + slack
            else { return nil }
            lastX = clampedEnd
            ends.append(originX + clampedEnd)
        }
        return ends.isEmpty ? nil : ends
    }

    private static func isSpace(_ c: unichar) -> Bool {
        switch c {
        case 0x20, 0x09, 0x0A, 0x0D, 0x0B, 0x0C, 0xA0, 0x2028, 0x2029, 0x3000: true
        case 0x2000...0x200B: true
        default: false
        }
    }
}
