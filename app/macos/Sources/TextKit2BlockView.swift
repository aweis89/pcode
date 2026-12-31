import AppKit
import CoreGraphics

extension NSAttributedString.Key {
    /// Background pill color drawn behind inline code spans by `TextLayoutFragment`.
    static let pcodeInlineCodeFill = NSAttributedString.Key("PCodeInlineCodeFill")
    /// Nesting depth (`Int`) for blockquote left accent bars drawn by `TextLayoutFragment`.
    static let pcodeBlockquoteDepth = NSAttributedString.Key("PCodeBlockquoteDepth")
    /// Colour of the outermost of those bars, for a quote that is a callout.
    static let pcodeCalloutColor = NSAttributedString.Key("PCodeCalloutColor")
    /// Horizontal rule color drawn by `TextLayoutFragment`.
    static let pcodeThematicBreak = NSAttributedString.Key("PCodeThematicBreak")
    /// Block background color for a code paragraph inside prose, drawn by `TextLayoutFragment`
    /// as one padded rounded rect from the text's left edge to the column's right edge.
    static let pcodeCodeBlockFill = NSAttributedString.Key("PCodeCodeBlockFill")
    /// Rule colour drawn under a nested table's header row by `TextLayoutFragment`,
    /// from the paragraph's head indent across `.pcodeTableWidth` points.
    static let pcodeTableHeaderRule = NSAttributedString.Key("PCodeTableHeaderRule")
    /// Total width (`CGFloat`) of a nested table's tab-aligned grid.
    static let pcodeTableWidth = NSAttributedString.Key("PCodeTableWidth")
}

/// Custom TextKit 2 layout fragment that draws inline-code pills, continuous blockquote
/// left bars, and thematic breaks in CoreGraphics without text attachments.
final class TextLayoutFragment: NSTextLayoutFragment {
    /// Padding between a `.pcodeCodeBlockFill` background and its text (the paragraph's
    /// indents and spacing must leave this much room).
    static let codeBlockFillPadding = CGSize(width: 10, height: 6)
    /// Vertical padding around an inline-code run's glyph box.
    static let inlineCodePillPadding: CGFloat = 2.5
    static let inlineCodePillCornerRadius: CGFloat = 4.5
    /// How far an inline-code pill extends past its glyphs on each side.
    static let inlineCodePillOutset: CGFloat = 4

    /// Ink extent (above / below the baseline, as positive distances) of a representative
    /// string for `font`, cached per font. `ascender`/`descender` overstate the visible
    /// glyphs (JetBrains Mono's line box is ~1.32em against ~1.05em of ink).
    private static let inkExtentCache = NSCache<NSFont, NSValue>()

    static func inkExtent(of font: NSFont) -> (ascent: CGFloat, descent: CGFloat) {
        if let cached = inkExtentCache.object(forKey: font)?.sizeValue {
            return (cached.width, cached.height)
        }
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(string: "Hdgy()[]|", attributes: [.font: font]))
        let ink = CTLineGetImageBounds(line, nil)
        let ascent = ink.isNull ? font.capHeight : max(font.capHeight, ink.maxY)
        let descent = ink.isNull ? -font.descender : max(0, -ink.minY)
        inkExtentCache.setObject(NSValue(size: CGSize(width: ascent, height: descent)), forKey: font)
        return (ascent, descent)
    }

    /// Vertical span (fragment-local) of an inline-code pill: the code font's glyph box plus
    /// `inlineCodePillPadding`, centred on the glyphs and kept inside its line so pills on
    /// consecutive lines never touch.
    static func inlineCodePillSpan(font: NSFont?, baseline: CGFloat, lineBounds: CGRect) -> (minY: CGFloat, height: CGFloat) {
        guard let font else {
            return (lineBounds.minY + 1, max(1, lineBounds.height - 2))
        }
        let ink = inkExtent(of: font)
        let top = max(lineBounds.minY, baseline - ink.ascent - inlineCodePillPadding)
        let bottom = min(lineBounds.maxY, baseline + ink.descent + inlineCodePillPadding)
        return (top, max(1, bottom - top))
    }

    /// Horizontal extent (line-local) of an inline-code run's glyphs on one line, from the
    /// line's caret offsets. The characters either side of the code carry a kern
    /// (`visitInlineCode`) and a caret between kerned glyphs sits halfway across the kern,
    /// so each edge moves back by half of it. A kern on a line's last character, or on one
    /// followed by a line break, is dropped, so there the caret is already at the glyph.
    static func inlineCodeGlyphSpan(
        in paragraph: NSAttributedString, run: NSRange, line: NSRange,
        startCaret: CGFloat, endCaret: CGFloat
    ) -> (minX: CGFloat, maxX: CGFloat) {
        func kern(at index: Int) -> CGFloat {
            max(0, (paragraph.attribute(.kern, at: index, effectiveRange: nil) as? CGFloat) ?? 0)
        }
        let leading = run.location > line.location ? kern(at: run.location - 1) : 0
        let end = NSMaxRange(run)
        let nextOnLine = end < NSMaxRange(line) && end < paragraph.length
            && ![0x0A, 0x0D, 0x2028, 0x2029].contains((paragraph.string as NSString).character(at: end))
        let trailing = nextOnLine ? kern(at: end - 1) : 0
        return (min(startCaret, endCaret) + leading / 2, max(startCaret, endCaret) - trailing / 2)
    }

    override var renderingSurfaceBounds: CGRect {
        // Expand slightly horizontally for inline-code pill padding and blockquote bars.
        var base = super.renderingSurfaceBounds.insetBy(dx: -6, dy: -2)
        if let rule = tableHeaderRuleRect() {
            base = base.union(rule.rect)
        }
        // Quote bars sit left of the fragment's (indented) origin.
        if let paragraph = (textElement as? NSTextParagraph)?.attributedString, paragraph.length > 0,
           let depth = paragraph.attribute(.pcodeBlockquoteDepth, at: 0, effectiveRange: nil) as? Int, depth > 0
        {
            base = base.union(CGRect(
                x: -layoutFragmentFrame.minX, y: 0,
                width: CGFloat(depth) * 14, height: layoutFragmentFrame.height))
        }
        guard let fill = codeBlockFillRect() else { return base }
        return base.union(fill.rect)
    }

    /// Fragment-local hairline under a nested table's header row, if any: midway through the
    /// paragraph spacing below the row, spanning the grid's width.
    private func tableHeaderRuleRect() -> (rect: CGRect, color: NSColor)? {
        guard let paragraph = (textElement as? NSTextParagraph)?.attributedString, paragraph.length > 0,
              let color = paragraph.attribute(.pcodeTableHeaderRule, at: 0, effectiveRange: nil) as? NSColor,
              let width = paragraph.attribute(.pcodeTableWidth, at: 0, effectiveRange: nil) as? CGFloat,
              let lastLine = textLineFragments.last
        else { return nil }
        let style = paragraph.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        let spacing = style?.paragraphSpacing ?? 0
        let y = (lastLine.typographicBounds.maxY + spacing * 0.5).rounded(.down)
        // Fragment-local: the fragment's frame already starts at the paragraph's indent.
        let x = (style?.headIndent ?? 0) - layoutFragmentFrame.minX
        return (CGRect(x: x, y: y, width: max(1, width), height: 1), color)
    }

    /// Fragment-local rect and color of a code paragraph's block background, if any.
    private func codeBlockFillRect() -> (rect: CGRect, color: NSColor)? {
        guard let paragraph = (textElement as? NSTextParagraph)?.attributedString, paragraph.length > 0,
              let color = paragraph.attribute(.pcodeCodeBlockFill, at: 0, effectiveRange: nil) as? NSColor,
              let firstLine = textLineFragments.first,
              let lastLine = textLineFragments.last
        else { return nil }
        let pad = Self.codeBlockFillPadding
        // The fragment frame may already start at the paragraph indent, so measure where the
        // text actually begins rather than trusting `headIndent`.
        let textLeft = firstLine.typographicBounds.minX + firstLine.locationForCharacter(at: 0).x
        let minX = textLeft - pad.width
        let columnWidth = textLayoutManager?.textContainer?.size.width ?? layoutFragmentFrame.width
        let maxX = max(minX + 1, columnWidth - layoutFragmentFrame.minX)
        let minY = firstLine.typographicBounds.minY - pad.height
        let maxY = lastLine.typographicBounds.maxY + pad.height
        return (CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY), color)
    }

    /// Skip blockquote bars in `draw(at:in:)`. The ink-sweep reveal draws a partly revealed
    /// fragment once per line, each clipped to that line's bounds, which would cut the bar at
    /// every line gap; it sets this and draws the bar itself with `drawBlockquoteBars`.
    var suppressesBlockquoteBars = false

    /// Draw this paragraph's blockquote bars from the fragment's top down `height` points.
    func drawBlockquoteBars(at origin: CGPoint, height: CGFloat, in context: CGContext) {
        guard height > 0,
              let paragraph = (textElement as? NSTextParagraph)?.attributedString, paragraph.length > 0,
              let depth = paragraph.attribute(.pcodeBlockquoteDepth, at: 0, effectiveRange: nil) as? Int, depth > 0
        else { return }
        context.saveGState()
        defer { context.restoreGState() }
        let callout = paragraph.attribute(.pcodeCalloutColor, at: 0, effectiveRange: nil) as? NSColor
        // `origin` is the fragment's origin, which TextKit 2 places at the paragraph's
        // indent; bars sit at the column's left edge (container x = level * 14).
        let columnX = origin.x - layoutFragmentFrame.minX
        // One bar down the whole quote: rounded at its ends, not at every paragraph. Whole
        // points, so neighbouring pieces meet without a seam.
        let neighbours = neighbouringQuoteDepths()
        let top = origin.y.rounded()
        let bottom = max(top + 1, (origin.y + height).rounded())
        context.clip(to: CGRect(x: columnX, y: top, width: CGFloat(depth) * 14, height: bottom - top))
        for level in 0..<depth {
            let above: CGFloat = level < neighbours.above ? 3 : 0
            let below: CGFloat = level < neighbours.below ? 3 : 0
            let rect = CGRect(
                x: columnX + CGFloat(level) * 14, y: top - above,
                width: 3, height: bottom - top + above + below)
            let radius = min(1.5, rect.height / 2)
            context.setFillColor(MarkdownCallout.barColor(callout, level: level).cgColor)
            let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
            context.addPath(path)
            context.fillPath()
        }
    }

    /// Quote depth of the paragraphs just before and after this one, 0 where there is none.
    private func neighbouringQuoteDepths() -> (above: Int, below: Int) {
        guard let storage = textLayoutManager?.textContentManager as? NSTextContentStorage,
              let text = storage.attributedString, let range = textElement?.elementRange
        else { return (0, 0) }
        let start = storage.offset(from: storage.documentRange.location, to: range.location)
        let end = storage.offset(from: storage.documentRange.location, to: range.endLocation)
        func depth(at index: Int) -> Int {
            guard index >= 0, index < text.length else { return 0 }
            return text.attribute(.pcodeBlockquoteDepth, at: index, effectiveRange: nil) as? Int ?? 0
        }
        return (depth(at: start - 1), depth(at: end))
    }

    override func draw(at point: CGPoint, in context: CGContext) {
        if let paragraph = (textElement as? NSTextParagraph)?.attributedString, paragraph.length > 0 {
            drawDecorations(for: paragraph, at: point, in: context)
        }
        super.draw(at: point, in: context)
    }

    private func drawDecorations(for paragraph: NSAttributedString, at origin: CGPoint, in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }

        // 0. Blockquote vertical left bars (continuous across line spacing), beside a rule too
        if !suppressesBlockquoteBars {
            drawBlockquoteBars(at: origin, height: layoutFragmentFrame.height, in: context)
        }

        // 1. Thematic break (horizontal rule spanning full column width)
        if let ruleColor = paragraph.attribute(.pcodeThematicBreak, at: 0, effectiveRange: nil) as? NSColor {
            let y = origin.y + layoutFragmentFrame.height * 0.5
            let width = textLayoutManager?.textContainer?.size.width ?? layoutFragmentFrame.width
            let rect = CGRect(x: origin.x, y: y, width: width, height: 1)
            context.setFillColor(ruleColor.cgColor)
            context.fill(rect)
            return
        }

        // 2. Code block background (one padded rounded rect, not a per-glyph highlight)
        if let fill = codeBlockFillRect() {
            let rect = fill.rect.offsetBy(dx: origin.x, dy: origin.y)
            context.setFillColor(fill.color.cgColor)
            context.addPath(CGPath(roundedRect: rect, cornerWidth: 6, cornerHeight: 6, transform: nil))
            context.fillPath()
        }

        // 2b. Nested-table header rule
        if let rule = tableHeaderRuleRect() {
            context.setFillColor(rule.color.cgColor)
            context.fill(rule.rect.offsetBy(dx: origin.x, dy: origin.y))
        }

        // 3b. Tree connector (continuous across line spacing)

        // 4. Inline code rounded background pills
        // `NSTextLineFragment.locationForCharacter(at:)` expects paragraph-relative indices.
        for line in textLineFragments {
            let lineRange = line.characterRange
            guard lineRange.length > 0, lineRange.location + lineRange.length <= paragraph.length else { continue }
            paragraph.enumerateAttribute(.pcodeInlineCodeFill, in: lineRange, options: []) { value, runRange, _ in
                guard let fill = value as? NSColor, runRange.length > 0 else { return }
                let (minX, maxX) = Self.inlineCodeGlyphSpan(
                    in: paragraph, run: runRange, line: lineRange,
                    startCaret: line.locationForCharacter(at: runRange.location).x,
                    endCaret: line.locationForCharacter(at: runRange.location + runRange.length).x)
                guard maxX > minX else { return }

                let bounds = line.typographicBounds
                let font = paragraph.attribute(.font, at: runRange.location, effectiveRange: nil) as? NSFont
                let span = Self.inlineCodePillSpan(
                    font: font, baseline: bounds.minY + line.glyphOrigin.y, lineBounds: bounds)
                let pillRect = CGRect(
                    x: origin.x + bounds.origin.x + minX - Self.inlineCodePillOutset,
                    y: origin.y + span.minY,
                    width: (maxX - minX) + Self.inlineCodePillOutset * 2,
                    height: span.height)
                let radius = Self.inlineCodePillCornerRadius
                let path = CGPath(roundedRect: pillRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
                context.setFillColor(fill.cgColor)
                context.addPath(path)
                context.fillPath()
            }
        }

        // 5. A faint underline on paths and hashes that open something
        guard let confirmed = (textLayoutManager as? TextLayoutManager)?.confirmedReferences, !confirmed.isEmpty
        else { return }
        for line in textLineFragments {
            let lineRange = line.characterRange
            guard lineRange.length > 0, NSMaxRange(lineRange) <= paragraph.length else { continue }
            paragraph.enumerateAttribute(.link, in: lineRange, options: []) { value, run, _ in
                guard let url = value as? URL, confirmed.contains(url) else { return }
                let (minX, maxX) = Self.inlineCodeGlyphSpan(
                    in: paragraph, run: run, line: lineRange,
                    startCaret: line.locationForCharacter(at: run.location).x,
                    endCaret: line.locationForCharacter(at: NSMaxRange(run)).x)
                let bounds = line.typographicBounds
                Self.drawReferenceUnderline(
                    from: origin.x + bounds.minX + minX, to: origin.x + bounds.minX + maxX,
                    baseline: origin.y + bounds.minY + line.glyphOrigin.y,
                    color: paragraph.attribute(.foregroundColor, at: run.location, effectiveRange: nil) as? NSColor,
                    in: context)
            }
        }
    }

    /// The cue that a path or hash opens something. Thinner and fainter than a link's colour:
    /// an answer can name a dozen files.
    static func drawReferenceUnderline(
        from minX: CGFloat, to maxX: CGFloat, baseline: CGFloat, color: NSColor?, in context: CGContext
    ) {
        guard maxX > minX else { return }
        context.setFillColor((color ?? .labelColor).withAlphaComponent(0.34).cgColor)
        context.fill(CGRect(x: minX, y: (baseline + 2.5).rounded(), width: maxX - minX, height: 1))
    }
}

/// Layout manager that leaves links styled by their own attributes (theme accent colour, no
/// underline) instead of TextKit 2's default `linkRenderingAttributes` (system link blue and
/// a single underline), which would otherwise override the renderer's colour.
final class TextLayoutManager: NSTextLayoutManager {
    /// The path, task and hash markers in the text that name something real.
    var confirmedReferences: Set<URL> = []

    override func renderingAttributes(
        forLink link: Any,
        at location: any NSTextLocation
    ) -> [NSAttributedString.Key: Any] {
        [:]
    }
}

/// Bare TextKit 2 (`NSTextLayoutManager` + `NSTextContentStorage`) hosted in a plain `NSView`.
///
/// Avoids `NSTextView`'s private mouse-tracking loop, first-responder theft from the composer,
/// and unwanted `scrollRangeToVisible` calls, while giving full control over model-owned
/// cross-item selection, exact measurement, and custom fragment drawing.
final class TextKit2BlockView: NSView, NSTextLayoutManagerDelegate {
    let textContentStorage = NSTextContentStorage()
    let textLayoutManager: NSTextLayoutManager = TextLayoutManager()
    let textContainer = NSTextContainer()

    private var lastAttributedString: NSAttributedString?
    private var lastLayoutWidth: CGFloat = 0
    private var lastMeasuredHeight: CGFloat = 0
    private(set) var totalInkSweepLength: CGFloat = 0
    /// Bottom (this view's flipped y) and cumulative ink-sweep end of every laid-out line,
    /// cached at layout so the per-frame reveal cap never walks layout fragments.
    private var inkSweepLineBottoms: [CGFloat] = []
    private var inkSweepLineEnds: [CGFloat] = []
    /// Bounding rect of the first laid-out line fragment in this view's flipped coordinates.
    private(set) var firstLineFrame: CGRect = .zero
    /// Bounding rect of the final laid-out line fragment in this view's flipped coordinates.
    private(set) var lastLineFrame: CGRect = .zero

    /// Active ink-sweep frontier in linear horizontal points across all lines (`nil` = fully revealed).
    var inkSweepFrontier: CGFloat? {
        didSet {
            guard inkSweepFrontier != oldValue else { return }
            if let dirty = inkSweepDirtyRect(from: oldValue, to: inkSweepFrontier) {
                setNeedsDisplay(dirty)
            } else {
                needsDisplay = true
            }
        }
    }

    /// Width of the soft alpha feather at the leading edge of the ink-sweep reveal (~6 chars).
    var inkSweepFeatherWidth: CGFloat {
        get { revealEffectParams.featherWidth }
        set { revealEffectParams.featherWidth = newValue }
    }

    /// How the ink-sweep frontier line is drawn (see `RevealEffect`).
    var revealEffect: RevealEffect = .feather {
        didSet { if revealEffect != oldValue, inkSweepFrontier != nil { needsDisplay = true } }
    }

    var revealEffectParams = RevealEffectParams() {
        didSet { if revealEffectParams != oldValue, inkSweepFrontier != nil { needsDisplay = true } }
    }

    /// How far behind the frontier a line still changes as the frontier moves: the feather, or
    /// the wider `.edgeTint` band. Lines closer than this go through the effect renderer (and are
    /// repainted each frame) so a wrapped line's tail never snaps to its settled look.
    private var inkSweepSettleWidth: CGFloat {
        RevealEffectRenderer.settleWidth(revealEffect, revealEffectParams)
    }

    /// Active selection range in this item's local UTF-16 coordinates, owned by the transcript model.
    var selectedRange: NSRange? {
        didSet {
            if selectedRange != oldValue {
                needsDisplay = true
            }
        }
    }

    /// Search words to mark, wherever they are in the text.
    var markedTerms: SearchTerms? {
        didSet {
            guard markedTerms != oldValue else { return }
            markedRanges = nil
            needsDisplay = true
        }
    }
    /// Where `markedTerms` are in the current text, once drawn.
    private var markedRanges: [NSRange]?

    /// The questions in the current text, once asked for.
    private var foundQuestions: [NSRange]?
    var questionRanges: [NSRange] {
        if let foundQuestions { return foundQuestions }
        let ranges = textContentStorage.attributedString.map(AnswerQuestions.ranges(in:)) ?? []
        foundQuestions = ranges
        return ranges
    }
    /// The question under the pointer, drawn on `highlightColor`.
    var hoveredQuestion: NSRange? {
        didSet { if hoveredQuestion != oldValue { needsDisplay = true } }
    }
    var highlightColor: NSColor = .clear

    /// Which of the text's reference markers name something real, and so get an underline.
    var confirmedReferences: Set<URL> {
        get { (textLayoutManager as? TextLayoutManager)?.confirmedReferences ?? [] }
        set {
            guard let manager = textLayoutManager as? TextLayoutManager, manager.confirmedReferences != newValue
            else { return }
            manager.confirmedReferences = newValue
            needsDisplay = true
        }
    }

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        textContainer.lineFragmentPadding = 0
        textContainer.widthTracksTextView = false
        textContainer.heightTracksTextView = false
        textLayoutManager.textContainer = textContainer
        textLayoutManager.delegate = self
        textContentStorage.addTextLayoutManager(textLayoutManager)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func textLayoutManager(
        _ textLayoutManager: NSTextLayoutManager,
        textLayoutFragmentFor location: any NSTextLocation,
        in textElement: NSTextElement
    ) -> NSTextLayoutFragment {
        TextLayoutFragment(textElement: textElement, range: textElement.elementRange)
    }

    /// Update the rendered attributed text and layout width, returning exact measured height.
    /// When only a trailing suffix changed (e.g. live streaming), applies a minimal suffix edit
    /// to `textContentStorage.textStorage` so TextKit 2 preserves earlier layout fragments.
    @discardableResult
    func configure(attributedText: NSAttributedString, width: CGFloat) -> CGFloat {
        markedRanges = nil
        let clampedWidth = max(1, width)
        let textChanged = lastAttributedString.map { !$0.isEqual(to: attributedText) } ?? true
        let widthChanged = abs(lastLayoutWidth - clampedWidth) > 0.25

        if textChanged {
            foundQuestions = nil
            hoveredQuestion = nil
            let immutableCopy = (attributedText.copy() as? NSAttributedString) ?? attributedText
            let storage: NSTextStorage
            if let existing = textContentStorage.textStorage {
                storage = existing
            } else {
                let created = NSTextStorage()
                textContentStorage.textStorage = created
                storage = created
            }

            if let oldAttr = lastAttributedString, storage.length == oldAttr.length {
                let prefixLen = Self.commonAttributedPrefixLength(oldAttr, immutableCopy)
                if prefixLen > 0 {
                    let replaceRange = NSRange(location: prefixLen, length: oldAttr.length - prefixLen)
                    let suffix = immutableCopy.attributedSubstring(
                        from: NSRange(location: prefixLen, length: immutableCopy.length - prefixLen))
                    textContentStorage.performEditingTransaction {
                        storage.replaceCharacters(in: replaceRange, with: suffix)
                    }
                } else {
                    textContentStorage.performEditingTransaction {
                        storage.setAttributedString(immutableCopy)
                    }
                }
            } else {
                textContentStorage.performEditingTransaction {
                    storage.setAttributedString(immutableCopy)
                }
            }
            lastAttributedString = immutableCopy
        }
        if widthChanged || textChanged {
            textContainer.size = CGSize(width: clampedWidth, height: 0)
            lastLayoutWidth = clampedWidth
            textLayoutManager.ensureLayout(for: textLayoutManager.documentRange)
            let metrics = computeLayoutMetrics()
            totalInkSweepLength = metrics.inkSweepLength
            lastMeasuredHeight = metrics.height
            firstLineFrame = metrics.firstLineFrame
            lastLineFrame = metrics.lastLineFrame
            needsDisplay = true
        }
        return lastMeasuredHeight
    }

    /// Right edge of the widest laid-out line, leaving out the whitespace a line wraps on:
    /// it takes up room in the line's bounds but nobody sees it.
    var visibleTextMaxX: CGFloat {
        var maxX: CGFloat = 0
        textLayoutManager.enumerateTextLayoutFragments(
            from: textLayoutManager.documentRange.location,
            options: [.ensuresLayout]
        ) { fragment in
            for line in fragment.textLineFragments {
                let range = line.characterRange
                let text = line.attributedString.string as NSString
                let lastVisible = text.rangeOfCharacter(
                    from: CharacterSet.whitespacesAndNewlines.inverted, options: .backwards, range: range)
                guard lastVisible.location != NSNotFound else { continue }
                let end = NSMaxRange(lastVisible)
                // Right-to-left lines start at their right edge, so take whichever end is further.
                let lineMaxX = end < NSMaxRange(range)
                    ? line.typographicBounds.minX + max(
                        line.locationForCharacter(at: range.location).x,
                        line.locationForCharacter(at: end).x)
                    : line.typographicBounds.maxX
                maxX = max(maxX, fragment.layoutFragmentFrame.minX + lineMaxX)
            }
            return true
        }
        return maxX
    }

    private func computeLayoutMetrics() -> (
        height: CGFloat,
        inkSweepLength: CGFloat,
        firstLineFrame: CGRect,
        lastLineFrame: CGRect
    ) {
        inkSweepLineBottoms.removeAll(keepingCapacity: true)
        inkSweepLineEnds.removeAll(keepingCapacity: true)
        if (textContentStorage.textStorage?.length ?? 0) == 0 {
            return (0, 0, .zero, .zero)
        }
        var totalSpan: CGFloat = 0
        var maxY: CGFloat = 0
        var initialLine: CGRect?
        var finalLine: CGRect = .zero
        textLayoutManager.enumerateTextLayoutFragments(
            from: textLayoutManager.documentRange.location,
            options: [.ensuresLayout]
        ) { fragment in
            let frame = fragment.layoutFragmentFrame
            if frame.maxY > maxY {
                maxY = frame.maxY
            }
            for line in fragment.textLineFragments {
                totalSpan += max(1, ceil(line.typographicBounds.width))
                let b = line.typographicBounds
                let rect = CGRect(
                    x: frame.origin.x + b.origin.x,
                    y: frame.origin.y + b.origin.y,
                    width: b.width,
                    height: b.height)
                if initialLine == nil {
                    initialLine = rect
                }
                finalLine = rect
                // Kept non-decreasing so `inkSweepLength(aboveY:)` can binary search.
                inkSweepLineBottoms.append(max(rect.maxY, inkSweepLineBottoms.last ?? rect.maxY))
                inkSweepLineEnds.append(totalSpan)
            }
            return true
        }
        let height = maxY > 0 ? maxY : textLayoutManager.usageBoundsForTextContainer.height
        return (height, totalSpan, initialLine ?? .zero, finalLine)
    }

    /// Ink-sweep frontier that uncovers exactly the lines lying wholly above `y` (this view's
    /// flipped coordinates), or `nil` when every line does. A line is swept in a few frames,
    /// so one that is only partly in view would be drawn before the rest of it scrolls up.
    /// O(log lines) on the layout cache.
    func inkSweepLength(aboveY y: CGFloat) -> CGFloat? {
        var lo = 0
        var hi = inkSweepLineBottoms.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if inkSweepLineBottoms[mid] <= y {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        if lo == inkSweepLineBottoms.count { return nil }
        return lo == 0 ? 0 : inkSweepLineEnds[lo - 1]
    }

    /// The first laid-out line's baseline in this view's flipped coordinates, as TextKit
    /// placed it (a line mixing fonts sits on the deepest descender among them).
    func firstLineBaseline() -> CGFloat? {
        guard (textContentStorage.textStorage?.length ?? 0) > 0 else { return nil }
        var baseline: CGFloat?
        textLayoutManager.enumerateTextLayoutFragments(
            from: textLayoutManager.documentRange.location,
            options: [.ensuresLayout]
        ) { fragment in
            if let line = fragment.textLineFragments.first {
                baseline = fragment.layoutFragmentFrame.origin.y + line.typographicBounds.origin.y + line.glyphOrigin.y
            }
            return false
        }
        return baseline
    }

    /// Where character `index` is drawn on the first line, which may be cut in the middle: past a
    /// cut that is well before its natural place.
    func firstLineX(ofCharacter index: Int) -> CGFloat? {
        guard let fragment = textLayoutManager.textLayoutFragment(for: textLayoutManager.documentRange.location),
              let line = fragment.textLineFragments.first, index <= NSMaxRange(line.characterRange)
        else { return nil }
        return fragment.layoutFragmentFrame.minX + line.typographicBounds.minX + line.locationForCharacter(at: index).x
    }

    /// Frames of the first `limit` laid-out lines in this view's flipped coordinates, and
    /// whether any line follows them.
    func lineFrames(limit: Int) -> (frames: [CGRect], hasMore: Bool) {
        guard limit > 0, (textContentStorage.textStorage?.length ?? 0) > 0 else { return ([], false) }
        var frames: [CGRect] = []
        var hasMore = false
        textLayoutManager.enumerateTextLayoutFragments(
            from: textLayoutManager.documentRange.location,
            options: [.ensuresLayout]
        ) { fragment in
            let origin = fragment.layoutFragmentFrame.origin
            for line in fragment.textLineFragments {
                if frames.count == limit {
                    hasMore = true
                    return false
                }
                let b = line.typographicBounds
                frames.append(CGRect(x: origin.x + b.origin.x, y: origin.y + b.origin.y, width: b.width, height: b.height))
            }
            return true
        }
        return (frames, hasMore)
    }

    private func inkSweepDirtyRect(from oldFrontier: CGFloat?, to newFrontier: CGFloat?) -> CGRect? {
        guard let oldF = oldFrontier, let newF = newFrontier else { return nil }
        let margin = RevealEffectRenderer.overdrawMargin(revealEffect, revealEffectParams)
        let lo = min(oldF, newF) - inkSweepSettleWidth - 4
        let hi = max(oldF, newF) + 4 + margin
        var cursor: CGFloat = 0
        var union: CGRect?
        textLayoutManager.enumerateTextLayoutFragments(
            from: textLayoutManager.documentRange.location,
            options: []
        ) { fragment in
            let fragOrigin = fragment.layoutFragmentFrame.origin
            for line in fragment.textLineFragments {
                let lineW = max(1, ceil(line.typographicBounds.width))
                let lineStart = cursor
                let lineEnd = cursor + lineW
                cursor = lineEnd
                if lineEnd >= lo && lineStart <= hi {
                    let b = line.typographicBounds
                    let rect = CGRect(
                        x: fragOrigin.x + b.origin.x - 8 - margin,
                        y: fragOrigin.y + b.origin.y - 4 - margin,
                        width: b.width + 16 + margin * 2,
                        height: b.height + 8 + margin * 2)
                    union = union.map { $0.union(rect) } ?? rect
                }
                if lineStart > hi { return false }
            }
            return true
        }
        return union
    }

    /// Compute the longest UTF-16 prefix length where both text and attributes match identically,
    /// backing up across any split UTF-16 surrogate pair or composed character sequence.
    static func commonAttributedPrefixLength(_ lhs: NSAttributedString, _ rhs: NSAttributedString) -> Int {
        let lhsStr = lhs.string as NSString
        let rhsStr = rhs.string as NSString
        let textPrefixLen = (lhsStr.commonPrefix(with: rhs.string, options: .literal) as NSString).length
        guard textPrefixLen > 0 else { return 0 }

        var matched = 0
        while matched < textPrefixLen {
            var lhsRange = NSRange()
            var rhsRange = NSRange()
            let lhsAttrs = lhs.attributes(at: matched, longestEffectiveRange: &lhsRange, in: NSRange(location: matched, length: textPrefixLen - matched))
            let rhsAttrs = rhs.attributes(at: matched, longestEffectiveRange: &rhsRange, in: NSRange(location: matched, length: textPrefixLen - matched))
            guard NSDictionary(dictionary: lhsAttrs).isEqual(to: rhsAttrs) else {
                break
            }
            let step = min(NSMaxRange(lhsRange), NSMaxRange(rhsRange))
            guard step > matched else { break }
            matched = step
        }

        // Never split a UTF-16 surrogate pair or extended grapheme cluster in either string.
        while matched > 0 {
            var backedUp = false
            if matched < lhsStr.length {
                let r = lhsStr.rangeOfComposedCharacterSequence(at: matched)
                if r.location < matched {
                    matched = r.location
                    backedUp = true
                }
            }
            if matched > 0 && matched < rhsStr.length {
                let r = rhsStr.rangeOfComposedCharacterSequence(at: matched)
                if r.location < matched {
                    matched = r.location
                    backedUp = true
                }
            }
            if !backedUp { break }
        }
        return matched
    }

    /// Measure exact height using the same TextKit 2 engine that draws the view.
    func measureHeight(for attributedText: NSAttributedString, width: CGFloat) -> CGFloat {
        configure(attributedText: attributedText, width: width)
    }

    private func fill(
        _ range: NSRange, color: NSColor, type: NSTextLayoutManager.SegmentType = .selection,
        in context: CGContext, dirtyRect: NSRect
    ) {
        guard let textRange = textRange(fromUTF16: range) else { return }
        // One shape: standard segments can repeat a line, which would show in a see-through colour.
        let shape = CGMutablePath()
        textLayoutManager.enumerateTextSegments(in: textRange, type: type, options: []) { _, segment, _, _ in
            if segment.intersects(dirtyRect) { shape.addRect(segment) }
            return true
        }
        context.setFillColor(color.cgColor)
        context.addPath(shape)
        context.fillPath()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        defer { context.restoreGState() }

        // 1. Draw search marks, then model-owned selection rects, behind text fragments.
        if let markedTerms, let text = textContentStorage.attributedString?.string {
            let ranges = markedRanges ?? markedTerms.ranges(in: text)
            markedRanges = ranges
            for range in ranges {
                fill(range, color: SearchTerms.markColor, in: context, dirtyRect: dirtyRect)
            }
        }
        if let hoveredQuestion {
            fill(hoveredQuestion, color: highlightColor, type: .standard, in: context, dirtyRect: dirtyRect)
        }
        if let range = selectedRange, range.length > 0 {
            fill(range, color: .selectedTextBackgroundColor, in: context, dirtyRect: dirtyRect)
        }

        // 2. Draw visible TextKit 2 layout fragments (include margin for pill/bar overhangs and
        // any active frontier reveal blur halo or vertical rise offset).
        let verticalMargin = max(
            4,
            inkSweepFrontier != nil
                ? RevealEffectRenderer.overdrawMargin(revealEffect, revealEffectParams)
                : 0)
        let expandedDirty = dirtyRect.insetBy(dx: 0, dy: -verticalMargin)
        textLayoutManager.ensureLayout(for: expandedDirty)

        if let frontier = inkSweepFrontier {
            drawInkSweepFragments(frontier: frontier, in: expandedDirty, context: context)
            return
        }

        let startLocation = textLayoutManager.textLayoutFragment(for: CGPoint(x: 0, y: max(0, expandedDirty.minY)))?.rangeInElement.location
            ?? textLayoutManager.documentRange.location
        textLayoutManager.enumerateTextLayoutFragments(
            from: startLocation,
            options: [.ensuresLayout]
        ) { fragment in
            let frame = fragment.layoutFragmentFrame
            if frame.minY > expandedDirty.maxY {
                return false
            }
            if frame.maxY >= expandedDirty.minY {
                fragment.draw(at: frame.origin, in: context)
            }
            return true
        }
    }

    /// Draw settled layout fragments with a soft left-to-right ink-sweep reveal frontier.
    /// Lines before the frontier draw normally; lines after are skipped; the single frontier
    /// line is masked with a soft horizontal feather.
    private func drawInkSweepFragments(frontier: CGFloat, in expandedDirty: CGRect, context: CGContext) {
        let settleWidth = inkSweepSettleWidth
        var cursor: CGFloat = 0

        textLayoutManager.enumerateTextLayoutFragments(
            from: textLayoutManager.documentRange.location,
            options: [.ensuresLayout]
        ) { fragment in
            let fragFrame = fragment.layoutFragmentFrame
            let lines = fragment.textLineFragments
            guard !lines.isEmpty else { return true }

            var fragSpan: CGFloat = 0
            for line in lines {
                fragSpan += max(1, ceil(line.typographicBounds.width))
            }
            let fragStart = cursor
            let fragEnd = cursor + fragSpan

            if fragStart >= frontier {
                // Entire fragment is beyond the reveal frontier; stop walking.
                return false
            }

            if fragEnd + settleWidth <= frontier {
                // Entire fragment is completely revealed.
                cursor = fragEnd
                if fragFrame.maxY >= expandedDirty.minY && fragFrame.minY <= expandedDirty.maxY {
                    fragment.draw(at: fragFrame.origin, in: context)
                }
                return true
            }

            // Partial fragment: draw revealed lines whole, and soft-feather the single frontier line.
            // Per-line clips would cut quote bars at each line gap, so the bars are drawn once,
            // unclipped, down to the last revealed line (or the whole fragment on its last line).
            let quoteFragment = fragment as? TextLayoutFragment
            quoteFragment?.suppressesBlockquoteBars = true
            var revealedHeight: CGFloat = 0
            defer {
                quoteFragment?.suppressesBlockquoteBars = false
                quoteFragment?.drawBlockquoteBars(at: fragFrame.origin, height: revealedHeight, in: context)
            }
            for line in lines {
                let lineW = max(1, ceil(line.typographicBounds.width))
                let lineStart = cursor
                let lineEnd = cursor + lineW
                cursor = lineEnd

                if lineStart >= frontier {
                    return false
                }

                let lb = line.typographicBounds
                revealedHeight = line === lines.last ? fragFrame.height : lb.maxY
                // Extend left edge to `fragFrame.origin.x` so blockquote left accent bars are
                // never clipped out during ink-sweep, and keep exact vertical bounds (no ±2pt
                // overlap into adjacent lines).
                let leftX = min(fragFrame.origin.x, fragFrame.origin.x + lb.origin.x - 6)
                let rightX = fragFrame.origin.x + lb.origin.x + lb.width + 6
                let lineRect = CGRect(
                    x: leftX,
                    y: fragFrame.origin.y + lb.origin.y,
                    width: max(1, rightX - leftX),
                    height: lb.height)

                guard lineRect.intersects(expandedDirty) else { continue }

                if lineEnd + settleWidth <= frontier {
                    context.saveGState()
                    context.clip(to: lineRect)
                    fragment.draw(at: fragFrame.origin, in: context)
                    context.restoreGState()
                } else {
                    let revealX = fragFrame.origin.x + lb.origin.x + (frontier - lineStart)
                    RevealEffectRenderer.drawFrontierLine(revealEffect, RevealFrontierLine(
                        context: context,
                        fragment: fragment,
                        fragmentFrame: fragFrame,
                        line: line,
                        lineRect: lineRect,
                        revealX: revealX,
                        lineStart: lineStart,
                        params: revealEffectParams))
                }
            }
            return true
        }
    }

    /// Map a point in this view's flipped coordinate space to a UTF-16 caret offset in the text.
    func utf16Offset(at point: CGPoint) -> Int {
        let totalLength = (textContentStorage.attributedString?.length) ?? 0
        guard totalLength > 0 else { return 0 }

        let clampedPoint = CGPoint(
            x: max(0, point.x),
            y: max(0, min(point.y, max(0, bounds.height - 0.5))))
        textLayoutManager.ensureLayout(for: textLayoutManager.documentRange)

        guard let fragment = textLayoutManager.textLayoutFragment(for: clampedPoint) else {
            return point.y <= 0 ? 0 : totalLength
        }

        let fragOrigin = fragment.layoutFragmentFrame.origin
        let localY = clampedPoint.y - fragOrigin.y
        let localX = clampedPoint.x - fragOrigin.x

        let baseOffset = textContentStorage.offset(
            from: textLayoutManager.documentRange.location,
            to: fragment.rangeInElement.location)

        let fullNSString = (textContentStorage.attributedString?.string ?? "") as NSString

        for line in fragment.textLineFragments {
            let lineBounds = line.typographicBounds
            if localY <= lineBounds.maxY || line === fragment.textLineFragments.last {
                let ptInLine = CGPoint(x: localX - lineBounds.origin.x, y: localY - lineBounds.origin.y)
                let lineRange = line.characterRange
                let rawIdx = line.characterIndex(for: ptInLine)

                // `characterIndex(for:)` returns `NSNotFound` (`Int.max`) when `ptInLine.x`
                // falls past the line's glyphs. Clamp safely to the line boundaries.
                if rawIdx == NSNotFound || !NSLocationInRange(rawIdx, lineRange) {
                    if ptInLine.x <= 0 {
                        return min(max(0, baseOffset + lineRange.location), totalLength)
                    }
                    var endOffset = min(baseOffset + NSMaxRange(lineRange), totalLength)
                    if endOffset > baseOffset + lineRange.location && endOffset > 0 {
                        let lastChar = fullNSString.character(at: endOffset - 1)
                        if lastChar == 0x0A || lastChar == 0x2028 {
                            endOffset -= 1
                        }
                    }
                    return min(max(0, endOffset), totalLength)
                }

                var offset = min(max(0, baseOffset + rawIdx), totalLength)
                let fraction = line.fractionOfDistanceThroughGlyph(for: ptInLine)
                if fraction >= 0.5, offset < totalLength {
                    let composed = fullNSString.rangeOfComposedCharacterSequence(at: offset)
                    offset = min(NSMaxRange(composed), totalLength)
                }
                return offset
            }
        }
        return min(max(0, baseOffset), totalLength)
    }

    /// Return an allowed link URL (`http`, `https`, or local `file`) strictly under `point`,
    /// ignoring margins and trailing whitespace.
    func linkURL(at point: CGPoint) -> URL? {
        guard let offset = characterIndex(under: point),
              let raw = textContentStorage.attributedString?.attribute(.link, at: offset, effectiveRange: nil),
              let url = raw as? URL ?? (raw as? String).flatMap(URL.init(string:))
        else { return nil }
        return ReferenceLink.resolvedLinkURL(url, in: self)
    }

    /// The UTF-16 index of the character strictly under `point`, or nil off the text.
    func characterIndex(under point: CGPoint) -> Int? {
        guard bounds.contains(point),
              let attr = textContentStorage.attributedString,
              attr.length > 0
        else { return nil }

        textLayoutManager.ensureLayout(for: textLayoutManager.documentRange)
        guard let fragment = textLayoutManager.textLayoutFragment(for: point),
              fragment.layoutFragmentFrame.contains(point)
        else { return nil }

        let fragOrigin = fragment.layoutFragmentFrame.origin
        let localPt = CGPoint(x: point.x - fragOrigin.x, y: point.y - fragOrigin.y)
        let baseOffset = textContentStorage.offset(
            from: textLayoutManager.documentRange.location,
            to: fragment.rangeInElement.location)

        for line in fragment.textLineFragments {
            let lineBounds = line.typographicBounds
            guard lineBounds.contains(localPt) else { continue }
            let ptInLine = CGPoint(x: localPt.x - lineBounds.origin.x, y: localPt.y - lineBounds.origin.y)
            let idx = line.characterIndex(for: ptInLine)
            guard NSLocationInRange(idx, line.characterRange) else { return nil }
            let offset = baseOffset + idx
            return offset >= 0 && offset < attr.length ? offset : nil
        }
        return nil
    }

    /// Where the link under `point` is drawn.
    func linkRect(at point: CGPoint) -> CGRect? {
        guard let text = textContentStorage.attributedString, text.length > 0 else { return nil }
        let index = min(utf16Offset(at: point), text.length - 1)
        // The caret can land after the character under the pointer.
        for offset in [index, index - 1] where offset >= 0 {
            var range = NSRange()
            let all = NSRange(location: 0, length: text.length)
            if text.attribute(.link, at: offset, longestEffectiveRange: &range, in: all) != nil {
                return boundingRect(forUTF16: range)
            }
        }
        return nil
    }

    /// Bounding rect (in this view's coordinates) of a UTF-16 range, useful for testing and menus.
    func boundingRect(forUTF16 range: NSRange) -> CGRect? {
        guard range.length > 0, let textRange = textRange(fromUTF16: range) else { return nil }
        textLayoutManager.ensureLayout(for: textLayoutManager.documentRange)
        var union: CGRect?
        textLayoutManager.enumerateTextSegments(in: textRange, type: .standard, options: []) { _, rect, _, _ in
            union = union.map { $0.union(rect) } ?? rect
            return true
        }
        return union
    }

    func textRange(fromUTF16 range: NSRange) -> NSTextRange? {
        let docStart = textLayoutManager.documentRange.location
        guard let start = textContentStorage.location(docStart, offsetBy: range.location),
              let end = textContentStorage.location(start, offsetBy: range.length)
        else { return nil }
        return NSTextRange(location: start, end: end)
    }
}

extension TextKit2BlockView {
    /// Fade out the end of `lastLine`, the last one showing of a clamped text, in place of an ellipsis.
    func fadeEnd(ofLine lastLine: CGRect) {
        guard let textLayer = layer else { return }
        let fadeEnd = min(bounds.width, lastLine.maxX)
        let fadeW = min(56, max(0, lastLine.width * 0.5))
        let fadeStart = max(0, fadeEnd - fadeW)
        let mask = CALayer()
        mask.frame = bounds
        let solidAbove = CALayer()
        solidAbove.backgroundColor = NSColor.black.cgColor
        solidAbove.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(0, lastLine.minY))
        let solidLine = CALayer()
        solidLine.backgroundColor = NSColor.black.cgColor
        solidLine.frame = CGRect(x: 0, y: lastLine.minY, width: fadeStart, height: bounds.height - lastLine.minY)
        let fade = CAGradientLayer()
        fade.colors = [NSColor.black.cgColor, NSColor.black.withAlphaComponent(0).cgColor]
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        fade.frame = CGRect(x: fadeStart, y: lastLine.minY, width: fadeEnd - fadeStart, height: bounds.height - lastLine.minY)
        mask.addSublayer(solidAbove)
        mask.addSublayer(solidLine)
        mask.addSublayer(fade)
        mask.isGeometryFlipped = textLayer.isGeometryFlipped
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        textLayer.mask = mask
        CATransaction.commit()
    }
}
