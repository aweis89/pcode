import AppKit
import CoreGraphics
import QuartzCore

// MARK: - Code Block Row (Header + Copy + Horizontal Scroll + Async Prism Highlighting)

/// Non-interactive edge fade indicating horizontal overflow inside a code block.
private final class CodeOverflowFadeView: NSView {
    enum Edge { case leading, trailing }

    private let edge: Edge
    private let gradientLayer = CAGradientLayer()

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    init(edge: Edge) {
        self.edge = edge
        super.init(frame: .zero)
        wantsLayer = true
        gradientLayer.startPoint = CGPoint(x: 0, y: 0.5)
        gradientLayer.endPoint = CGPoint(x: 1, y: 0.5)
        gradientLayer.actions = [
            "position": NSNull(),
            "bounds": NSNull(),
            "frame": NSNull(),
            "colors": NSNull(),
            "opacity": NSNull(),
            "hidden": NSNull(),
        ]
        layer?.addSublayer(gradientLayer)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func applyTheme(_ theme: TranscriptTheme) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let clear = theme.codeBackground.withAlphaComponent(0).cgColor
            let solid = theme.codeBackground.withAlphaComponent(0.96).cgColor
            gradientLayer.colors = edge == .trailing ? [clear, solid] : [solid, clear]
        }
    }

    override func layout() {
        super.layout()
        gradientLayer.frame = bounds
    }
}

final class CodeBlockView: NSView, TranscriptRowHosting {
    let itemKind: TranscriptItem.Kind = .codeBlock
    let scrollView = HorizontalBlockScrollView()
    let textView = TextKit2BlockView()
    private let leadingOverflowFade = CodeOverflowFadeView(edge: .leading)
    private let trailingOverflowFade = CodeOverflowFadeView(edge: .trailing)
    private let headerView = NSView()
    private let languageLabel = NSTextField(labelWithString: "")
    let expandButton = BlockActionButton.widthExpandButton(symbolPointSize: 10)
    private let copyButton = BlockActionButton(title: "Copy", symbol: "doc.on.doc")
    private let dividerLayer = CALayer()
    /// Blockquote bars for a card split out of a quote, drawn left of the card (outside its
    /// bounds) at the column edge, like `TextLayoutFragment`'s prose quote bars.
    private var quoteBarLayers: [CALayer] = []
    private var quoteBarCalloutColor: NSColor?

    private var copyCode: String = ""
    private var onToggleWidth: (() -> Void)?
    private var isWidthExpanded = false
    private var isHovered = false
    private var highlightGeneration: UInt64 = 0
    private var highlightTask: Task<Void, Never>?
    private var lastTheme: TranscriptTheme?
    private var lastHighlightedCode: String?
    private var lastHighlightedLanguage: String?
    private var lastHighlightedAttr: NSAttributedString?
    private var lastHighlightedPalette: SyntaxPalette?

    var primaryTextView: TextKit2BlockView? { textView }
    var selectableTextLength: Int { textView.textContentStorage.attributedString?.length ?? 0 }
    var showsTrailingOverflowCue: Bool { !trailingOverflowFade.isHidden }
    var showsLeadingOverflowCue: Bool { !leadingOverflowFade.isHidden }
    override var isFlipped: Bool { true }

    static let headerHeight: CGFloat = 28

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        headerView.wantsLayer = true
        headerView.layer?.addSublayer(dividerLayer)
        languageLabel.isEditable = false
        languageLabel.isSelectable = false
        languageLabel.drawsBackground = false
        languageLabel.isBezeled = false
        languageLabel.lineBreakMode = .byTruncatingTail

        expandButton.target = self
        expandButton.action = #selector(expandWidthPressed)
        expandButton.isHidden = true

        copyButton.target = self
        copyButton.action = #selector(copyCodePressed)

        headerView.addSubview(languageLabel)
        headerView.addSubview(expandButton)
        headerView.addSubview(copyButton)
        addSubview(headerView)

        scrollView.documentView = textView
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(codeScrolled), name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView)
        addSubview(scrollView)
        leadingOverflowFade.isHidden = true
        trailingOverflowFade.isHidden = true
        addSubview(leadingOverflowFade, positioned: .above, relativeTo: scrollView)
        addSubview(trailingOverflowFade, positioned: .above, relativeTo: scrollView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        highlightTask?.cancel()
    }

    func setSelectedRange(_ range: NSRange?) {
        textView.selectedRange = range
    }

    func setHovered(_ hovered: Bool) {
        isHovered = hovered
        updateExpandButtonAlpha()
    }

    private func updateExpandButtonAlpha() {
        expandButton.alphaValue = isHovered ? 1 : (isWidthExpanded ? 0.85 : AnswerActionsRowView.idleButtonAlpha)
    }

    func resetForTranscriptReuse() {
        onToggleWidth = nil
        isWidthExpanded = false
        setHovered(false)
        setSelectedRange(nil)
        setCurtainRevealProgress(nil)
        textView.inkSweepFrontier = nil
        layer?.removeAllAnimations()
        highlightTask?.cancel()
        highlightTask = nil
        highlightGeneration &+= 1
        lastHighlightedCode = nil
        lastHighlightedLanguage = nil
        lastHighlightedAttr = nil
        lastHighlightedPalette = nil
        expandButton.isHidden = true
        expandButton.setWidthExpanded(false)
        scrollView.resetScrollOrigin()
        leadingOverflowFade.isHidden = true
        trailingOverflowFade.isHidden = true
        copyButton.cancelCopiedFlash()
        setQuoteBars(depth: 0, columnOffset: 0, extendAbove: 0, extendBelow: 0)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyLayerColors()
        applyQuoteBarColor()
    }

    /// Show `depth` quote bars at `level * quoteStep` from the column edge, which is
    /// `columnOffset` points left of this card. They run `extendAbove`/`extendBelow` past the
    /// card so they meet the bars of neighbouring prose rows across the row gaps.
    /// `calloutColor` is the outermost bar's, when the quote is a callout.
    func setQuoteBars(
        depth: Int, calloutColor: NSColor? = nil, columnOffset: CGFloat, extendAbove: CGFloat, extendBelow: CGFloat
    ) {
        guard let layer else { return }
        quoteBarCalloutColor = calloutColor
        while quoteBarLayers.count > depth {
            quoteBarLayers.removeLast().removeFromSuperlayer()
        }
        while quoteBarLayers.count < depth {
            let bar = CALayer()
            bar.cornerRadius = 1.5
            bar.actions = ["position": NSNull(), "bounds": NSNull()]
            layer.addSublayer(bar)
            quoteBarLayers.append(bar)
        }
        // The bars sit outside the card, so it must not clip (AppKit clips by default).
        clipsToBounds = depth == 0
        guard depth > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (level, bar) in quoteBarLayers.enumerated() {
            bar.frame = CGRect(
                x: -columnOffset + CGFloat(level) * MarkdownIndent.quoteStep,
                y: -extendAbove,
                width: 3,
                height: bounds.height + extendAbove + extendBelow)
        }
        CATransaction.commit()
        applyQuoteBarColor()
    }

    private func applyQuoteBarColor() {
        guard !quoteBarLayers.isEmpty else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            for (level, bar) in quoteBarLayers.enumerated() {
                bar.backgroundColor = MarkdownCallout.barColor(quoteBarCalloutColor, level: level).cgColor
            }
        }
    }

    /// `naturalWidth` is `Self.naturalWidth(code:typography:)`, which the transcript
    /// caches per revision, so the lines aren't measured again here.
    func configure(
        code: String,
        fullCopyCode: String,
        language: String?,
        showHeader: Bool,
        width: CGFloat,
        naturalWidth: CGFloat,
        typography: TypographySnapshot,
        theme: TranscriptTheme,
        highlighter: any SyntaxHighlighter,
        documentView: TranscriptDocumentView?,
        selectedRange: NSRange?,
        canExpandWidth: Bool = false,
        isWidthExpanded: Bool = false,
        onToggleWidth: (() -> Void)? = nil
    ) -> CGFloat {
        scrollView.transcriptDocumentView = documentView
        copyCode = fullCopyCode
        lastTheme = theme
        self.onToggleWidth = onToggleWidth
        self.isWidthExpanded = isWidthExpanded
        highlightTask?.cancel()
        highlightGeneration &+= 1
        let gen = highlightGeneration

        let codeFont = typography.codeNSFont(scale: typography.codeBlockScale)
        let lineHeight = typography.lineHeight(scale: typography.codeBlockScale)
        let palette = SyntaxPalette.make(background: theme.codeBackground, foreground: theme.foreground)

        let initialAttr: NSAttributedString
        let needsAsyncHighlight: Bool
        let isStreamingExtension: Bool
        if let cached = highlighter.cachedTokens(code: code, language: language) {
            let styled = PrismSyntaxHighlighter.attributedString(
                from: cached,
                font: codeFont,
                palette: palette,
                lineHeight: lineHeight)
            initialAttr = styled
            lastHighlightedCode = code
            lastHighlightedLanguage = language
            lastHighlightedAttr = styled
            lastHighlightedPalette = palette
            needsAsyncHighlight = false
            isStreamingExtension = false
        } else if let prevCode = lastHighlightedCode,
                  let prevAttr = lastHighlightedAttr,
                  lastHighlightedLanguage == language,
                  lastHighlightedPalette == palette,
                  code.hasPrefix(prevCode),
                  code.count > prevCode.count
        {
            // Preserve the already-highlighted prefix while streaming new lines/chars
            // so syntax colors don't flicker back to plain text on every 120Hz frame.
            let suffix = String(code.dropFirst(prevCode.count))
            let combined = NSMutableAttributedString(attributedString: prevAttr)
            combined.append(PrismSyntaxHighlighter.plainAttributedString(
                code: suffix,
                font: codeFont,
                foreground: theme.foreground,
                lineHeight: lineHeight))
            initialAttr = combined
            needsAsyncHighlight = true
            isStreamingExtension = true
        } else {
            initialAttr = PrismSyntaxHighlighter.plainAttributedString(
                code: code,
                font: codeFont,
                foreground: theme.foreground,
                lineHeight: lineHeight)
            needsAsyncHighlight = true
            isStreamingExtension = false
        }

        let horizontalPad = Self.textInsetX
        let verticalPad: CGFloat = 10
        let contentWidth = max(1, width - horizontalPad * 2)
        let layoutWidth = max(contentWidth, naturalWidth - horizontalPad * 2)
        let textHeight = textView.configure(attributedText: initialAttr, width: layoutWidth)
        textView.selectedRange = selectedRange
        textView.frame = CGRect(x: 0, y: 0, width: layoutWidth, height: textHeight)

        let headerH: CGFloat = showHeader ? Self.headerHeight : 0
        headerView.isHidden = !showHeader
        if showHeader {
            headerView.frame = CGRect(x: 0, y: 0, width: width, height: headerH)
            languageLabel.stringValue = Self.languageTitle(language)
            // The Copy button's face and colour, so the two header labels share a baseline
            // and a weight; the label still reads as a caption under the code's own font.
            languageLabel.font = BlockActionButton.titleFont
            languageLabel.textColor = theme.secondaryForeground
            languageLabel.sizeToFit()

            let showExpand = canExpandWidth && onToggleWidth != nil
            expandButton.isHidden = !showExpand
            expandButton.setWidthExpanded(isWidthExpanded)
            effectiveAppearance.performAsCurrentDrawingAppearance {
                copyButton.applyTheme(foreground: theme.secondaryForeground, background: .clear)
                if showExpand {
                    expandButton.applyTheme(foreground: theme.secondaryForeground, background: .clear)
                }
            }
            updateExpandButtonAlpha()
            let frames = Self.headerFrames(
                width: width, labelSize: languageLabel.frame.size, buttonWidth: copyButton.frame.width,
                showsExpand: showExpand)
            languageLabel.frame = frames.label
            copyButton.frame = frames.button
            expandButton.isHidden = frames.expand.isEmpty
            if !frames.expand.isEmpty {
                expandButton.frame = frames.expand
            }
            dividerLayer.frame = CGRect(x: 0, y: headerH - 1, width: width, height: 1)
        } else {
            expandButton.isHidden = true
        }

        scrollView.frame = CGRect(
            x: horizontalPad,
            y: headerH + verticalPad,
            width: contentWidth,
            height: textHeight)

        let totalHeight = headerH + textHeight + verticalPad * 2
        applyLayerColors()
        updateOverflowFades()

        if needsAsyncHighlight {
            highlightTask = Task { [weak self] in
                if isStreamingExtension {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    guard !Task.isCancelled else { return }
                }
                // Off-screen measuring configures and resets at once; don't tokenize for it.
                guard !Task.isCancelled else { return }
                let tokens = await highlighter.tokenize(code: code, language: language)
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.highlightGeneration == gen else { return }
                    let styled = PrismSyntaxHighlighter.attributedString(
                        from: tokens,
                        font: codeFont,
                        palette: palette,
                        lineHeight: lineHeight)
                    self.lastHighlightedCode = code
                    self.lastHighlightedLanguage = language
                    self.lastHighlightedAttr = styled
                    self.lastHighlightedPalette = palette
                    _ = self.textView.configure(attributedText: styled, width: layoutWidth)
                    self.textView.needsDisplay = true
                }
            }
        }

        return totalHeight
    }

    private func applyLayerColors() {
        guard let theme = lastTheme else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = theme.codeBackground.cgColor
            layer?.cornerRadius = 8
            layer?.borderWidth = 1
            layer?.borderColor = theme.foreground.withAlphaComponent(theme.isDark ? 0.10 : 0.12).cgColor
            dividerLayer.backgroundColor = theme.foreground.withAlphaComponent(theme.isDark ? 0.08 : 0.10).cgColor
        }
        leadingOverflowFade.applyTheme(theme)
        trailingOverflowFade.applyTheme(theme)
    }

    @objc private func codeScrolled() {
        updateOverflowFades()
    }

    private func updateOverflowFades() {
        let visibleWidth = scrollView.frame.width
        let maxScrollX = max(0, textView.frame.width - visibleWidth)
        let scrollX = scrollView.contentView.bounds.origin.x
        let fadeWidth = min(28, max(0, visibleWidth * 0.25))
        let showTrailing = maxScrollX > 1 && scrollX < maxScrollX - 1 && fadeWidth > 1
        let showLeading = maxScrollX > 1 && scrollX > 1 && fadeWidth > 1
        trailingOverflowFade.isHidden = !showTrailing
        if showTrailing {
            trailingOverflowFade.frame = CGRect(
                x: scrollView.frame.maxX - fadeWidth,
                y: scrollView.frame.minY,
                width: fadeWidth,
                height: scrollView.frame.height)
        }
        leadingOverflowFade.isHidden = !showLeading
        if showLeading {
            leadingOverflowFade.frame = CGRect(
                x: scrollView.frame.minX,
                y: scrollView.frame.minY,
                width: fadeWidth,
                height: scrollView.frame.height)
        }
    }

    /// Horizontal padding inside a code card around its text.
    static let textInsetX: CGFloat = 12
    static let copyButtonHeight: CGFloat = 20
    /// The Copy button's frame reaches past its glyphs; this much of the frame sits outside
    /// them, so the glyphs end `textInsetX` from the card's edge as the label starts there.
    static let copyButtonTrailing: CGFloat = 8

    /// The header's caption: the fence's language, or "code" for a bare fence.
    static func languageTitle(_ language: String?) -> String {
        let trimmed = language?.trimmingCharacters(in: .whitespaces) ?? ""
        return trimmed.isEmpty ? "code" : trimmed
    }

    static let expandButtonWidth: CGFloat = 24
    static let headerButtonGap: CGFloat = 4

    /// The language label at the code's left inset and the action buttons at the right, all
    /// centred on the header's midline. The label stops short of the leftmost button, so a
    /// long language name truncates instead of running under it.
    static func headerFrames(
        width: CGFloat, labelSize: CGSize, buttonWidth: CGFloat, showsExpand: Bool = false
    ) -> (label: CGRect, button: CGRect, expand: CGRect) {
        let buttonW = max(54, buttonWidth + 8)
        let buttonY = floor((headerHeight - copyButtonHeight) * 0.5)
        let button = CGRect(
            x: max(textInsetX, width - buttonW - copyButtonTrailing),
            y: buttonY,
            width: buttonW,
            height: copyButtonHeight)
        let expandX = button.minX - headerButtonGap - expandButtonWidth
        let expand = (showsExpand && expandX >= textInsetX)
            ? CGRect(x: expandX, y: buttonY, width: expandButtonWidth, height: copyButtonHeight)
            : .zero
        let trailingEdge = expand.isEmpty ? button.minX : expand.minX
        let labelRoom = max(0, trailingEdge - 8 - textInsetX)
        let label = CGRect(
            x: textInsetX,
            y: floor((headerHeight - labelSize.height) * 0.5),
            width: min(ceil(labelSize.width), labelRoom),
            height: labelSize.height)
        return (label, button, expand)
    }
    /// Room past the widest line, so the last glyph never sits on the card's scroll edge.
    static let lineSlack: CGFloat = 12

    /// Card width that shows every line of `code` without scrolling sideways. Diff cards
    /// share the same insets, so they size their patch text with this too.
    static func naturalWidth(code: String, typography: TypographySnapshot) -> CGFloat {
        let font = typography.codeNSFont(scale: typography.codeBlockScale)
        return ceil(widestLineWidth(in: code, font: font)) + lineSlack + textInsetX * 2
    }

    /// Measure the widest line accurately (ASCII fast path for pure printable ASCII without tabs,
    /// full `NSString.size(withAttributes:)` whenever tabs or non-ASCII/emoji/CJK are present).
    static func widestLineWidth(in code: String, font: NSFont) -> CGFloat {
        let advance = ("M" as NSString).size(withAttributes: [.font: font]).width
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        var maxWidth: CGFloat = 0

        for line in code.split(separator: "\n", omittingEmptySubsequences: false) {
            let hasComplex = line.unicodeScalars.contains { scalar in
                scalar.value < 0x20 || scalar.value > 0x7E
            }
            let w: CGFloat
            if hasComplex {
                w = (String(line) as NSString).size(withAttributes: attrs).width
            } else {
                w = CGFloat(line.count) * advance
            }
            if w > maxWidth { maxWidth = w }
        }
        return maxWidth
    }

    @objc private func copyCodePressed() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(copyCode, forType: .string)
        copyButton.flashCopied()
    }

    @objc private func expandWidthPressed() {
        onToggleWidth?()
    }
}

// MARK: - Table Block Row (Horizontal Scroll + 1px Hairline Grid)

/// What a table's cells need, measured once per revision, and the column widths that
/// follow for any row width. All widths are of cell text; the gaps between columns
/// (`columnGap`) come on top.
///
/// A table takes the first of these that works:
/// 1. Nothing wraps: columns hug their content, stretched to the row when the table
///    nearly fills it anyway (`stretchThreshold`), so its edge isn't ragged against prose.
/// 2. Columns wrap but each keeps a readable width: the row is filled, with the space
///    shared so the table comes out as short as possible.
/// 3. Not even that fits: columns take their readable minimum and the table scrolls.
struct TableMetrics: Equatable {
    /// Space between two columns' text.
    static let columnGap: CGFloat = 24
    /// A table at least this fraction of its row is stretched to fill it.
    static let stretchThreshold: CGFloat = 2.0 / 3.0

    /// Unwrapped width of every cell's text, header row first, each row `columnCount` long.
    let cellWidths: [[CGFloat]]
    /// Width of each column's longest word.
    let wordWidths: [CGFloat]
    /// The narrowest a wrapping column may get (about 18 characters of cell text).
    let readableWidth: CGFloat
    /// Room kept clear beside the table, for the button that charts it.
    var trailingReserve: CGFloat = 0

    var columnCount: Int { wordWidths.count }
    private var gaps: CGFloat { Self.columnGap * CGFloat(max(0, columnCount - 1)) }

    /// Each column's widest cell: its width when nothing wraps.
    var contentWidths: [CGFloat] {
        (0..<columnCount).map { col in
            cellWidths.reduce(0) { max($0, col < $1.count ? $1[col] : 0) }
        }
    }

    /// The narrowest each column may get: its content if that is short, otherwise
    /// `readableWidth`, or its longest word up to twice that (longer words break).
    var minimumWidths: [CGFloat] {
        zip(contentWidths, wordWidths).map { content, word in
            min(content, max(readableWidth, min(word, readableWidth * 2)))
        }
    }

    /// Whether the table can be `width` wide without any column dropping below its minimum.
    func fits(in width: CGFloat) -> Bool {
        minimumWidths.reduce(0, +) + gaps <= width - trailingReserve
    }

    /// Unwrapped row width including column gaps, trailing chart reserve, and leading inset.
    var naturalRowWidth: CGFloat {
        ceil(contentWidths.reduce(0, +) + gaps + trailingReserve + TableGridView.leadingInset)
    }

    /// Text width of each column in a row `width` wide (whole points).
    func columnWidths(fitting width: CGFloat) -> [CGFloat] {
        guard columnCount > 0 else { return [] }
        let width = width - trailingReserve
        let available = max(0, width - gaps)
        let content = contentWidths
        let contentTotal = content.reduce(0, +)
        if contentTotal <= available {
            guard contentTotal > 0, contentTotal + gaps >= width * Self.stretchThreshold else { return content }
            return Self.rounded(content.map { $0 * available / contentTotal }, total: available)
        }
        let minimum = minimumWidths
        let spare = available - minimum.reduce(0, +)
        guard spare > 0 else { return minimum }
        let room = zip(content, minimum).map { max(0, $0 - $1) }
        let roomTotal = room.reduce(0, +)
        guard roomTotal > 0 else { return minimum }
        var widths = zip(minimum, room).map { $0 + $1 * spare / roomTotal }
        balance(&widths, minimum: minimum, content: content)
        return Self.rounded(widths, total: available)
    }

    /// Moves width between columns, one step at a time, while that makes the table shorter.
    /// Precomputes each row's tallest and second-tallest column once per step so every candidate
    /// transfer evaluates in O(rows) with no allocations.
    private func balance(_ widths: inout [CGFloat], minimum: [CGFloat], content: [CGFloat]) {
        let rowCount = cellWidths.count
        let colCount = widths.count
        guard rowCount > 0, colCount > 1 else { return }
        let step: CGFloat = 6
        var rowMax1 = Array(repeating: CGFloat(1), count: rowCount)
        var rowMax1Col = Array(repeating: -1, count: rowCount)
        var rowMax2 = Array(repeating: CGFloat(1), count: rowCount)
        var isTallest = Array(repeating: false, count: colCount)

        for _ in 0..<80 {
            for c in 0..<colCount { isTallest[c] = false }
            for r in 0..<rowCount {
                let row = cellWidths[r]
                var m1: CGFloat = 1
                var m1Col = -1
                var m2: CGFloat = 1
                for c in 0..<min(row.count, colCount) {
                    let v = row[c] / max(1, widths[c])
                    if v > m1 {
                        m2 = m1
                        m1 = v
                        m1Col = c
                    } else if v > m2 {
                        m2 = v
                    }
                }
                rowMax1[r] = m1
                rowMax1Col[r] = m1Col
                rowMax2[r] = m2
                if m1Col >= 0 { isTallest[m1Col] = true }
            }

            var move: (from: Int, to: Int, give: CGFloat, delta: CGFloat)?
            for to in 0..<colCount where isTallest[to] && content[to] - widths[to] > 0.5 {
                for from in 0..<colCount where from != to {
                    let give = min(step, widths[from] - minimum[from], content[to] - widths[to])
                    guard give > 0.5 else { continue }
                    let fromW = max(1, widths[from] - give)
                    let toW = max(1, widths[to] + give)
                    var delta: CGFloat = 0
                    for r in 0..<rowCount {
                        let row = cellWidths[r]
                        let newFrom = from < row.count ? row[from] / fromW : 0
                        if rowMax1Col[r] == to {
                            let newTo = to < row.count ? row[to] / toW : 0
                            delta += max(rowMax2[r], max(newTo, newFrom)) - rowMax1[r]
                        } else if newFrom > rowMax1[r] {
                            delta += newFrom - rowMax1[r]
                        }
                    }
                    if delta < (move?.delta ?? -0.01) {
                        move = (from, to, give, delta)
                    }
                }
            }
            guard let move else { return }
            widths[move.from] -= move.give
            widths[move.to] += move.give
        }
    }

    /// `widths` in whole points that still sum to `total`: the rounding remainder goes to
    /// the widest column, where it shows least.
    private static func rounded(_ widths: [CGFloat], total: CGFloat) -> [CGFloat] {
        var result = widths.map { floor($0) }
        if let widest = result.indices.max(by: { result[$0] < result[$1] }) {
            result[widest] += max(0, floor(total) - result.reduce(0, +))
        }
        return result
    }
}

final class TableGridView: NSView {
    struct CellLayout {
        let attributed: NSAttributedString
        let alignment: MarkdownTable.Alignment
        /// Width of the text on one line, and of its longest unbreakable run.
        let width: CGFloat
        let wordWidth: CGFloat
    }

    /// One cell laid out with TextKit at its drawn width, so clicks and drags can be mapped to
    /// characters, and where its text sits in the table's `plainText` (the selection space).
    final class CellText {
        let storage: NSTextStorage
        let layoutManager = NSLayoutManager()
        let container: NSTextContainer
        let alignment: MarkdownTable.Alignment
        let plainStart: Int
        let plainLength: Int
        private static let linkKey = NSAttributedString.Key("PCodeCellLink")

        /// The paths, task IDs and hashes marked in the cell (`ReferenceLink`).
        var markers: Set<URL> { ReferenceLink.markers(in: storage, key: Self.linkKey) }

        init(
            _ attributed: NSAttributedString, alignment: MarkdownTable.Alignment = .left, width: CGFloat, plainStart: Int,
            plainLength: Int
        ) {
            self.alignment = alignment
            storage = NSTextStorage(attributedString: attributed)
            container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
            container.lineFragmentPadding = 0
            layoutManager.addTextContainer(container)
            storage.addLayoutManager(layoutManager)
            self.plainStart = plainStart
            self.plainLength = plainLength
            // TextKit 1 paints `.link` text blue and underlined, real or not. The renderer has
            // already coloured links, so keep where they lead under a key it leaves alone.
            let all = NSRange(location: 0, length: storage.length)
            attributed.enumerateAttribute(.link, in: all) { value, range, _ in
                guard let value else { return }
                storage.addAttribute(Self.linkKey, value: value, range: range)
            }
            storage.removeAttribute(.link, range: all)
        }

        /// This cell's characters within `range` of the table's `plainText`.
        func localRange(of range: NSRange) -> NSRange? {
            let cell = NSRange(location: plainStart, length: plainLength)
            guard let overlap = range.intersection(cell), overlap.length > 0 else { return nil }
            let location = min(overlap.location - plainStart, storage.length)
            let length = min(overlap.length, storage.length - location)
            return length > 0 ? NSRange(location: location, length: length) : nil
        }

        /// Caret offset in the table's `plainText` for `point` relative to the text's origin.
        func plainOffset(at point: CGPoint) -> Int {
            guard storage.length > 0, point.y >= 0 else { return plainStart }
            // `usedRect` reports only what is already laid out; it never lays out by itself.
            layoutManager.ensureLayout(for: container)
            if point.y > layoutManager.usedRect(for: container).maxY {
                return plainStart + plainLength
            }
            var fraction: CGFloat = 0
            let index = layoutManager.characterIndex(
                for: point, in: container, fractionOfDistanceBetweenInsertionPoints: &fraction)
            var offset = min(index, storage.length)
            if fraction >= 0.5, offset < storage.length {
                offset = NSMaxRange((storage.string as NSString).rangeOfComposedCharacterSequence(at: offset))
            }
            return plainStart + min(offset, plainLength)
        }

        /// Inline-code pills (relative to the text's origin), sized and placed like the ones
        /// `TextLayoutFragment` draws in paragraphs, so `code` in a cell reads the same.
        func inlineCodePills() -> [(rect: CGRect, fill: NSColor)] {
            guard storage.length > 0 else { return [] }
            layoutManager.ensureLayout(for: container)
            let outset = TextLayoutFragment.inlineCodePillOutset
            var pills: [(rect: CGRect, fill: NSColor)] = []
            storage.enumerateAttribute(
                .pcodeInlineCodeFill, in: NSRange(location: 0, length: storage.length)
            ) { value, run, _ in
                guard let fill = value as? NSColor, run.length > 0 else { return }
                let font = storage.attribute(.font, at: run.location, effectiveRange: nil) as? NSFont
                // The run's last character carries a trailing kern that spaces the next word.
                let trailingKern = (storage.attribute(.kern, at: NSMaxRange(run) - 1, effectiveRange: nil) as? CGFloat) ?? 0
                let glyphs = layoutManager.glyphRange(forCharacterRange: run, actualCharacterRange: nil)
                layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { lineRect, _, _, lineGlyphs, _ in
                    let piece = NSIntersectionRange(lineGlyphs, glyphs)
                    guard piece.length > 0 else { return }
                    let box = self.layoutManager.boundingRect(forGlyphRange: piece, in: self.container)
                    let endsRun = NSMaxRange(piece) == NSMaxRange(glyphs)
                    let maxX = box.maxX - (endsRun ? max(0, trailingKern) : 0)
                    guard maxX > box.minX else { return }
                    let baseline = lineRect.minY + self.layoutManager.location(forGlyphAt: piece.location).y
                    let span = TextLayoutFragment.inlineCodePillSpan(
                        font: font, baseline: baseline, lineBounds: lineRect)
                    pills.append((
                        CGRect(x: box.minX - outset, y: span.minY,
                               width: maxX - box.minX + outset * 2, height: span.height),
                        fill))
                }
            }
            return pills
        }

        /// Where each confirmed reference is underlined (relative to the text's origin): its
        /// extent on a line, that line's baseline, and the text's colour.
        func underlines(of confirmed: Set<URL>) -> [(minX: CGFloat, maxX: CGFloat, baseline: CGFloat, color: NSColor?)] {
            guard storage.length > 0, !confirmed.isEmpty else { return [] }
            layoutManager.ensureLayout(for: container)
            var lines: [(minX: CGFloat, maxX: CGFloat, baseline: CGFloat, color: NSColor?)] = []
            storage.enumerateAttribute(Self.linkKey, in: NSRange(location: 0, length: storage.length)) { value, run, _ in
                guard let url = value as? URL, confirmed.contains(url) else { return }
                let color = storage.attribute(.foregroundColor, at: run.location, effectiveRange: nil) as? NSColor
                let kern = (storage.attribute(.kern, at: NSMaxRange(run) - 1, effectiveRange: nil) as? CGFloat) ?? 0
                let glyphs = layoutManager.glyphRange(forCharacterRange: run, actualCharacterRange: nil)
                layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { lineRect, _, _, lineGlyphs, _ in
                    let piece = NSIntersectionRange(lineGlyphs, glyphs)
                    guard piece.length > 0 else { return }
                    let box = self.layoutManager.boundingRect(forGlyphRange: piece, in: self.container)
                    let trailing = NSMaxRange(piece) == NSMaxRange(glyphs) ? max(0, kern) : 0
                    lines.append((
                        box.minX, box.maxX - trailing,
                        lineRect.minY + self.layoutManager.location(forGlyphAt: piece.location).y, color))
                }
            }
            return lines
        }

        /// The allowed link strictly under `point` relative to the text's origin.
        func linkURL(at point: CGPoint) -> URL? {
            guard storage.length > 0 else { return nil }
            let glyph = layoutManager.glyphIndex(for: point, in: container, fractionOfDistanceThroughGlyph: nil)
            let glyphRect = layoutManager.boundingRect(
                forGlyphRange: NSRange(location: glyph, length: 1), in: container)
            guard glyphRect.contains(point) else { return nil }
            let index = layoutManager.characterIndexForGlyph(at: glyph)
            guard index < storage.length else { return nil }
            let raw = storage.attribute(Self.linkKey, at: index, effectiveRange: nil)
            let url = (raw as? URL) ?? (raw as? String).flatMap(URL.init(string:))
            guard let url,
                  TranscriptMarkdown.isAllowedLinkURL(url) || ReferenceLink.isMarker(url)
            else { return nil }
            return url
        }
    }

    /// Text width of each column; columns sit `TableMetrics.columnGap` apart, the
    /// first starting at `leadingInset`.
    var columnWidths: [CGFloat] = []
    var rowHeights: [CGFloat] = []
    var cells: [[CellText]] = []
    var hasHeader = false
    /// The rule under the header row.
    var headerRuleColor: NSColor = .separatorColor
    /// The hairlines between body rows.
    var rowRuleColor: NSColor = .separatorColor
    var sortMarkColor: NSColor = .labelColor
    var selectedRange: NSRange?
    var markedTerms: SearchTerms? {
        didSet { if markedTerms != oldValue { needsDisplay = true } }
    }
    /// The column the rows are sorted by, marked on its heading.
    var sort: TableSort? { didSet { if sort != oldValue { needsDisplay = true } } }
    /// The column whose heading the pointer is on.
    var hoveredHeading: Int? { didSet { if hoveredHeading != oldValue { needsDisplay = true } } }
    /// Which reference markers in the cells name something real, and so get an underline.
    var confirmedReferences: Set<URL> = [] {
        didSet { if confirmedReferences != oldValue { needsDisplay = true } }
    }

    /// Where the first column's text starts: the same inset prose text has in its row, so
    /// the table's left edge is the prose's.
    static let leadingInset: CGFloat = ProseRowView.textInsetX
    static let cellPadY: CGFloat = 7
    /// Padding above the first row and below the last. There is no box to keep text clear
    /// of, so more would only read as extra space around the table.
    static let edgePadY: CGFloat = 2

    /// Space above and below the text of row `row` out of `count`.
    static func rowPadding(row: Int, count: Int) -> (top: CGFloat, bottom: CGFloat) {
        (row == 0 ? edgePadY : cellPadY, row == count - 1 ? edgePadY : cellPadY)
    }

    /// Width of the grid, from the view's left edge to the end of the last column.
    static func totalWidth(columnWidths: [CGFloat]) -> CGFloat {
        leadingInset + columnWidths.reduce(0, +)
            + TableMetrics.columnGap * CGFloat(max(0, columnWidths.count - 1))
    }

    override var isFlipped: Bool { true }

    /// Text origin x of column `col`.
    func columnX(_ col: Int) -> CGFloat {
        Self.leadingInset + columnWidths.prefix(col).reduce(0, +) + TableMetrics.columnGap * CGFloat(col)
    }

    /// Text origin y of row `row`.
    func rowTextY(_ row: Int) -> CGFloat {
        rowHeights.prefix(row).reduce(0, +) + Self.rowPadding(row: row, count: rowHeights.count).top
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, !rowHeights.isEmpty else { return }
        ctx.saveGState()
        defer { ctx.restoreGState() }

        var cellRowY: CGFloat = 0
        for rowIdx in cells.indices where rowIdx < rowHeights.count {
            let rowH = rowHeights[rowIdx]
            if cellRowY + rowH > dirtyRect.minY && cellRowY < dirtyRect.maxY {
                drawRow(rowIdx, dirtyRect: dirtyRect, in: ctx)
            }
            cellRowY += rowH
        }

        // Rules only between rows: a firmer one under the header, hairlines below it. They
        // start at the text's edge and no box is drawn, so the table sits in the column
        // like a paragraph rather than as a card of its own.
        let px: CGFloat = 1.0 / (window?.backingScaleFactor ?? 2.0)
        let ruleX = Self.leadingInset
        let ruleWidth = Self.totalWidth(columnWidths: columnWidths) - ruleX
        var rowY: CGFloat = 0
        for (idx, h) in rowHeights.dropLast().enumerated() {
            rowY += h
            let isHeaderRule = hasHeader && idx == 0
            ctx.setFillColor((isHeaderRule ? headerRuleColor : rowRuleColor).cgColor)
            let thickness = isHeaderRule ? 1 : px
            ctx.fill(CGRect(x: ruleX, y: rowY - thickness, width: ruleWidth, height: thickness))
        }
    }

    /// The text of row `row`, where the grid draws it.
    private func drawRow(_ row: Int, dirtyRect: CGRect, in ctx: CGContext) {
        let y = rowTextY(row)
        for (col, cell) in cells[row].enumerated() where col < columnWidths.count {
            let rect = CGRect(x: columnX(col), y: y, width: max(1, columnWidths[col]), height: rowHeights[row])
            if rect.intersects(dirtyRect) { draw(cell, at: rect.origin, in: ctx) }
        }
        if hasHeader, row == 0 { drawSortMarks(in: ctx) }
    }

    /// The header row and its rule, for the copy pinned over a scrolled table.
    func drawHeader(dirtyRect: CGRect, in ctx: CGContext) {
        guard let height = rowHeights.first, !cells.isEmpty else { return }
        drawRow(0, dirtyRect: dirtyRect, in: ctx)
        ctx.setFillColor(headerRuleColor.cgColor)
        ctx.fill(CGRect(
            x: Self.leadingInset, y: height - 1,
            width: Self.totalWidth(columnWidths: columnWidths) - Self.leadingInset, height: 1))
    }

    private func draw(_ cell: CellText, at origin: CGPoint, in ctx: CGContext) {
        let layoutManager = cell.layoutManager
        let radius = TextLayoutFragment.inlineCodePillCornerRadius
        for pill in cell.inlineCodePills() {
            ctx.setFillColor(pill.fill.cgColor)
            ctx.addPath(CGPath(
                roundedRect: pill.rect.offsetBy(dx: origin.x, dy: origin.y),
                cornerWidth: radius, cornerHeight: radius, transform: nil))
            ctx.fillPath()
        }
        for line in cell.underlines(of: confirmedReferences) {
            TextLayoutFragment.drawReferenceUnderline(
                from: origin.x + line.minX, to: origin.x + line.maxX, baseline: origin.y + line.baseline,
                color: line.color, in: ctx)
        }
        func fill(_ range: NSRange, color: NSColor) {
            ctx.setFillColor(color.cgColor)
            let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            layoutManager.enumerateEnclosingRects(
                forGlyphRange: glyphs,
                withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                in: cell.container
            ) { rect, _ in
                ctx.fill(rect.offsetBy(dx: origin.x, dy: origin.y))
            }
        }
        for range in markedTerms?.ranges(in: cell.storage.string) ?? [] {
            fill(range, color: SearchTerms.markColor)
        }
        if let range = selectedRange, let local = cell.localRange(of: range) {
            fill(local, color: .selectedTextBackgroundColor)
        }
        let all = layoutManager.glyphRange(for: cell.container)
        layoutManager.drawGlyphs(forGlyphRange: all, at: origin)
    }

    /// The cell under `point`, clamped to the nearest row and column, and its text origin.
    private func cell(near point: CGPoint) -> (cell: CellText, origin: CGPoint)? {
        guard !cells.isEmpty, !columnWidths.isEmpty, !rowHeights.isEmpty else { return nil }
        let col = column(near: point.x)
        // A row owns its padding.
        var rowEnd: CGFloat = 0
        let row = rowHeights.indices.first { rowEnd += rowHeights[$0]; return point.y < rowEnd }
            ?? rowHeights.count - 1
        guard row < cells.count, col < cells[row].count else { return nil }
        return (cells[row][col], CGPoint(x: columnX(col), y: rowTextY(row)))
    }

    /// A column owns the half gap on either side of its text.
    func column(near x: CGFloat) -> Int {
        columnWidths.indices.first { x < columnX($0) + columnWidths[$0] + TableMetrics.columnGap / 2 } ?? columnWidths.count - 1
    }

    /// Caret offset in the table's `plainText` for `point` in this view's coordinates.
    func plainOffset(at point: CGPoint, plainLength: Int) -> Int {
        if point.y < 0 { return 0 }
        if point.y >= rowHeights.reduce(0, +) { return plainLength }
        guard let (cell, origin) = cell(near: point) else { return plainLength }
        return cell.plainOffset(at: CGPoint(x: point.x - origin.x, y: point.y - origin.y))
    }

    func linkURL(at point: CGPoint) -> URL? {
        guard bounds.contains(point), let (cell, origin) = cell(near: point),
              let url = cell.linkURL(at: CGPoint(x: point.x - origin.x, y: point.y - origin.y))
        else { return nil }
        return ReferenceLink.resolvedLinkURL(url, in: self)
    }
}

/// A table's header row, drawn again over the table while its own is scrolled out of sight.
/// Clicks, drags and scrolling go to the table underneath.
private final class PinnedTableHeader: NSView {
    weak var grid: TableGridView?
    var scrollX: CGFloat = 0 {
        didSet { if scrollX != oldValue { needsDisplay = true } }
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let grid, let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.translateBy(x: -scrollX, y: 0)
        grid.drawHeader(dirtyRect: dirtyRect.offsetBy(dx: scrollX, dy: 0), in: ctx)
    }
}

extension TranscriptDocumentView {
    /// Keep a long table's header in sight while its rows scroll under it.
    func pinTableHeaders() {
        guard let scrollView = enclosingScrollView else { return }
        let visibleTop = unobscuredVisibleRect(in: scrollView).minY
        for case let table as TableBlockView in mountedViews.values {
            table.pinHeader(toVisibleTop: visibleTop - table.frame.minY)
        }
    }
}

final class TableBlockView: NSView, TranscriptRowHosting {
    let itemKind: TranscriptItem.Kind = .table
    let scrollView = HorizontalBlockScrollView()
    private let gridView = TableGridView()
    private let pinnedHeader = PinnedTableHeader()
    /// Opens the table as a chart; there only when its numbers make one (`ChartSpec(table:)`).
    let chartButton = BlockActionButton(
        title: "", symbol: "chart.bar.fill", accessibilityTitle: TableBlockView.chartActionTitle, symbolPointSize: 11)
    /// Expands an overflowing table into the wide column inline, or returns it to prose width.
    let expandButton = BlockActionButton.widthExpandButton(symbolPointSize: 11)
    private var chart: ChartSpec?
    private var onToggleWidth: (() -> Void)?
    private var isWidthExpanded = false
    private var isHovered = false
    static let chartActionTitle = "View as Chart"
    private static let chartButtonSize = CGSize(width: 24, height: 20)
    private static let chartButtonGap: CGFloat = 8
    private static let buttonClusterGap: CGFloat = 4
    static var chartReserve: CGFloat { chartButtonGap + chartButtonSize.width }
    static var expandExtraReserve: CGFloat { buttonClusterGap + chartButtonSize.width }
    private var plainLength: Int = 0
    private var lastTheme: TranscriptTheme?

    var primaryTextView: TextKit2BlockView? { nil }
    var selectableTextLength: Int { plainLength }
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        scrollView.documentView = gridView
        addSubview(scrollView)
        expandButton.isHidden = true
        expandButton.target = self
        expandButton.action = #selector(expandWidthPressed)
        addSubview(expandButton)
        chartButton.isHidden = true
        chartButton.toolTip = Self.chartActionTitle
        chartButton.target = self
        chartButton.action = #selector(showChart)
        addSubview(chartButton)
        pinnedHeader.wantsLayer = true
        pinnedHeader.layer?.masksToBounds = true
        pinnedHeader.grid = gridView
        pinnedHeader.isHidden = true
        // It repeats a row VoiceOver already reads.
        pinnedHeader.setAccessibilityElement(false)
        addSubview(pinnedHeader)
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(gridScrolled), name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView)
    }

    @objc private func showChart() {
        guard let chart, let lastTheme else { return }
        WorkspacePreview.showChart(chart, theme: lastTheme, from: scrollView.transcriptDocumentView ?? self)
    }

    @objc private func expandWidthPressed() {
        onToggleWidth?()
    }

    func setHovered(_ hovered: Bool) {
        isHovered = hovered
        updateButtonAlphas()
    }

    private func updateButtonAlphas() {
        chartButton.alphaValue = isHovered ? 1 : AnswerActionsRowView.idleButtonAlpha
        expandButton.alphaValue = isHovered ? 1 : (isWidthExpanded ? 0.85 : AnswerActionsRowView.idleButtonAlpha)
    }

    /// Beside the header's end, following it down while it is pinned.
    private func layoutTrailingButtons() {
        guard let headerHeight = gridView.rowHeights.first else { return }
        let size = Self.chartButtonSize
        let padding = TableGridView.rowPadding(row: 0, count: gridView.rowHeights.count)
        let textMidY = padding.top + (headerHeight - padding.top - padding.bottom) / 2
        let top = pinnedHeader.isHidden ? 0 : pinnedHeader.frame.minY
        let y = top + max(0, (textMidY - size.height / 2).rounded())
        var cursorX = min(gridView.frame.width, scrollView.frame.width) + Self.chartButtonGap
        if !expandButton.isHidden {
            expandButton.frame = CGRect(x: cursorX, y: y, width: size.width, height: size.height)
            cursorX += size.width + Self.buttonClusterGap
        }
        if !chartButton.isHidden {
            chartButton.frame = CGRect(x: cursorX, y: y, width: size.width, height: size.height)
        }
    }

    @objc private func gridScrolled() {
        pinnedHeader.scrollX = scrollView.contentView.bounds.minX
    }

    /// The header stays at `visibleTop` (this view's coordinates) once its own row is above
    /// it, until only the last row is left to scroll past.
    func pinHeader(toVisibleTop visibleTop: CGFloat) {
        defer { layoutTrailingButtons() }
        let heights = gridView.rowHeights
        guard gridView.hasHeader, visibleTop > 0, heights.count > 2 else {
            pinnedHeader.isHidden = true
            return
        }
        let lowest = heights.dropLast().reduce(0, +) - heights[0]
        // No wider than the table: it is opaque, and the chart button sits beside it.
        pinnedHeader.frame = CGRect(
            x: 0, y: min(visibleTop, lowest),
            width: min(gridView.frame.width, scrollView.frame.width), height: heights[0])
        pinnedHeader.isHidden = visibleTop >= gridView.frame.height
    }

    /// The column whose heading is under `point`, to sort by.
    func heading(at point: CGPoint) -> Int? {
        // Past the scroll view, the grid goes on unseen.
        scrollView.frame.contains(point) ? gridView.heading(at: gridPoint(point)) : nil
    }

    func setHoveredHeading(_ column: Int?) {
        guard gridView.hoveredHeading != column else { return }
        gridView.hoveredHeading = column
        pinnedHeader.needsDisplay = true
    }

    /// `point` (this view's coordinates) in the grid: over the pinned header, in the row it
    /// shows. Not for selecting: a selection dragged across the header goes on to the rows behind
    /// it, not up to the top of the table.
    private func gridPoint(_ point: CGPoint) -> CGPoint {
        var point = point
        if !pinnedHeader.isHidden, pinnedHeader.frame.contains(point) { point.y -= pinnedHeader.frame.minY }
        return gridView.convert(point, from: self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setSelectedRange(_ range: NSRange?) {
        let range = (range?.length ?? 0) > 0 ? range : nil
        if gridView.selectedRange != range {
            gridView.selectedRange = range
            gridView.needsDisplay = true
            pinnedHeader.needsDisplay = true
        }
    }

    func setMarkedTerms(_ terms: SearchTerms?) {
        gridView.markedTerms = terms
        pinnedHeader.needsDisplay = true
    }

    func selectionOffset(at point: CGPoint) -> Int? {
        gridView.plainOffset(at: gridView.convert(point, from: self), plainLength: plainLength)
    }

    func linkURL(at point: CGPoint) -> URL? {
        gridView.linkURL(at: gridPoint(point))
    }

    var referenceMarkers: Set<URL> {
        gridView.cells.joined().reduce(into: []) { $0.formUnion($1.markers) }
    }

    func showReferences(_ confirmed: Set<URL>) {
        gridView.confirmedReferences = confirmed
        pinnedHeader.needsDisplay = true
    }

    func resetForTranscriptReuse() {
        isWidthExpanded = false
        onToggleWidth = nil
        setHovered(false)
        setSelectedRange(nil)
        setHoveredHeading(nil)
        setCurtainRevealProgress(nil)
        layer?.removeAllAnimations()
        scrollView.resetScrollOrigin()
        pinnedHeader.isHidden = true
        chart = nil
        chartButton.isHidden = true
        expandButton.isHidden = true
        expandButton.setWidthExpanded(false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyLayerColors()
    }

    /// `metrics` is `Self.metrics(table:typography:theme:)`, which the transcript caches
    /// per revision; it is measured here only when missing or for another column count.
    /// The columns and the height are the same however it is sorted.
    func configure(
        table written: MarkdownTable,
        sort: TableSort? = nil,
        width: CGFloat,
        metrics: TableMetrics?,
        typography: TypographySnapshot,
        theme: TranscriptTheme,
        documentView: TranscriptDocumentView?,
        selectedRange: NSRange?,
        canExpandWidth: Bool = false,
        isWidthExpanded: Bool = false,
        onToggleWidth: (() -> Void)? = nil
    ) -> CGFloat {
        scrollView.transcriptDocumentView = documentView
        lastTheme = theme
        self.onToggleWidth = onToggleWidth
        self.isWidthExpanded = isWidthExpanded
        let table = written.sorted(by: sort)
        plainLength = (table.plainText as NSString).length

        let colCount = max(table.headers.count, table.rows.map(\.count).max() ?? 0)
        guard colCount > 0 else { return 0 }

        let hasHeader = !table.headers.isEmpty
        let cachedMetrics = metrics?.columnCount == colCount ? metrics : nil
        let allRows = Self.cellRows(
            table, colCount: colCount, typography: typography, theme: theme,
            measureWidths: cachedMetrics == nil)
        let metrics = cachedMetrics
            ?? Self.metrics(allRows, table: table, colCount: colCount, typography: typography)
        let showExpand = canExpandWidth && onToggleWidth != nil
        let hasChart = metrics.trailingReserve > 0
        let extraExpandReserve: CGFloat = showExpand
            ? (hasChart ? Self.expandExtraReserve : Self.chartReserve) : 0
        let colWidths = metrics.columnWidths(fitting: width - TableGridView.leadingInset - extraExpandReserve)

        var rowHeights: [CGFloat] = []
        rowHeights.reserveCapacity(allRows.count)
        for (r, row) in allRows.enumerated() {
            let scale = hasHeader && r == 0 ? Self.headerScale : Self.bodyScale
            var maxH: CGFloat = ceil(typography.lineHeight(scale: scale))
            for (c, cell) in row.enumerated() {
                let h = cell.attributed.boundingRect(
                    with: CGSize(width: max(1, colWidths[c]), height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading]).height
                if h > maxH { maxH = ceil(h) }
            }
            let padding = TableGridView.rowPadding(row: r, count: allRows.count)
            rowHeights.append(maxH + padding.top + padding.bottom)
        }

        let totalW = TableGridView.totalWidth(columnWidths: colWidths)
        let totalH = rowHeights.reduce(0, +)

        gridView.columnWidths = colWidths
        gridView.rowHeights = rowHeights
        gridView.cells = Self.cellTexts(table, rows: allRows, columnWidths: colWidths)
        gridView.hasHeader = hasHeader
        gridView.sort = table.isSortable ? sort : nil
        gridView.selectedRange = (selectedRange?.length ?? 0) > 0 ? selectedRange : nil
        let scrollW = max(1, width - metrics.trailingReserve - extraExpandReserve)
        gridView.frame = CGRect(
            x: 0, y: 0, width: colCount > 1 ? totalW : max(totalW, min(scrollW, totalW + TableGridView.sortMarkRoom)), height: totalH)

        applyLayerColors()
        gridView.needsDisplay = true
        pinnedHeader.needsDisplay = true
        scrollView.frame = CGRect(x: 0, y: 0, width: scrollW, height: totalH)
        chart = hasChart ? ChartSpec(table: written) : nil
        chartButton.isHidden = chart == nil
        expandButton.isHidden = !showExpand
        expandButton.setWidthExpanded(isWidthExpanded)
        updateButtonAlphas()
        layoutTrailingButtons()
        return totalH
    }

    /// Body cells are set a little smaller than prose; the header smaller again, in the
    /// secondary colour, so it reads as labels for the columns rather than as a first row.
    static let bodyScale: CGFloat = 0.92
    static let headerScale: CGFloat = 0.86

    /// Single-line floor height for `table` before cells are laid out, matching the exact
    /// minimum height `configure` produces so first measurement never shrinks.
    static func estimatedHeight(for table: MarkdownTable, typography: TypographySnapshot) -> CGFloat {
        let colCount = max(table.headers.count, table.rows.map(\.count).max() ?? 0)
        let hasHeader = !table.headers.isEmpty
        let rowCount = table.rows.count + (hasHeader ? 1 : 0)
        guard colCount > 0, rowCount > 0 else { return 0 }
        let headerH: CGFloat = hasHeader ? ceil(typography.lineHeight(scale: headerScale)) : 0
        let bodyH = CGFloat(table.rows.count) * ceil(typography.lineHeight(scale: bodyScale))
        let padH = TableGridView.edgePadY * 2
            + TableGridView.cellPadY * 2 * CGFloat(max(0, rowCount - 1))
        return headerH + bodyH + padH
    }

    /// What `table`'s cells need (see `TableMetrics`), or nil for a table with no columns.
    static func metrics(
        table: MarkdownTable,
        typography: TypographySnapshot,
        theme: TranscriptTheme
    ) -> TableMetrics? {
        let colCount = max(table.headers.count, table.rows.map(\.count).max() ?? 0)
        guard colCount > 0 else { return nil }
        let rows = cellRows(
            table, colCount: colCount, typography: typography, theme: theme, measureWidths: true)
        return metrics(rows, table: table, colCount: colCount, typography: typography)
    }

    /// Row width a table asks of the transcript column: 0 (the prose measure) when it fits
    /// there, otherwise its natural unwrapped width up to `wide`, so a medium table doesn't
    /// stretch needlessly across an extra-wide column.
    static func preferredRowWidth(_ metrics: TableMetrics, prose: CGFloat, wide: CGFloat) -> CGFloat {
        guard !metrics.fits(in: prose - TableGridView.leadingInset) else { return 0 }
        return min(wide, max(prose, metrics.naturalRowWidth))
    }

    /// The header row (if any) and body rows, each padded to `colCount` cells.
    private static func cellRows(
        _ table: MarkdownTable,
        colCount: Int,
        typography: TypographySnapshot,
        theme: TranscriptTheme,
        measureWidths: Bool
    ) -> [[TableGridView.CellLayout]] {
        let header = table.headers.isEmpty ? [] : [(table.headers, true)]
        let alignments = resolvedAlignments(table, colCount: colCount)
        return (header + table.rows.map { ($0, false) }).map { cells, isHeader in
            buildRow(
                cells, alignments: alignments, colCount: colCount,
                isHeader: isHeader, typography: typography, theme: theme,
                measureWidths: measureWidths)
        }
    }

    /// Lays out each rendered cell at its column's text width, recording where its text sits
    /// in `table.plainText` (cells joined by tabs, rows by newlines), so a point in the grid
    /// maps to a selection offset. Padding cells past a short row's end sit at that row's end.
    private static func cellTexts(
        _ table: MarkdownTable,
        rows: [[TableGridView.CellLayout]],
        columnWidths: [CGFloat]
    ) -> [[TableGridView.CellText]] {
        let sourceRows = (table.headers.isEmpty ? [] : [table.headers]) + table.rows
        var lineStart = 0
        return zip(sourceRows, rows).map { source, rendered in
            let lengths = source.map { ($0.plainText as NSString).length }
            let lineLength = lengths.reduce(0, +) + max(0, lengths.count - 1)
            var start = lineStart
            let texts = rendered.enumerated().map { col, layout in
                let width = max(1, columnWidths[col])
                let length = col < lengths.count ? lengths[col] : 0
                let cellStart = col < lengths.count ? start : lineStart + lineLength
                if col < lengths.count { start += length + 1 }
                return TableGridView.CellText(
                    layout.attributed, alignment: layout.alignment, width: width, plainStart: cellStart, plainLength: length)
            }
            lineStart += lineLength + 1
            return texts
        }
    }

    private static func metrics(
        _ rows: [[TableGridView.CellLayout]],
        table: MarkdownTable,
        colCount: Int,
        typography: TypographySnapshot
    ) -> TableMetrics {
        let wordWidths = (0..<colCount).map { col in rows.reduce(0) { max($0, $1[col].wordWidth) } }
        let cellWidths = rows.map { $0.map(\.width) }
        let sample = "the loader reads a" as NSString
        let readable = ceil(sample.size(withAttributes: [.font: typography.proseNSFont(scale: bodyScale)]).width)
        return TableMetrics(
            cellWidths: cellWidths, wordWidths: wordWidths, readableWidth: readable,
            trailingReserve: ChartSpec(table: table) == nil ? 0 : chartReserve)
    }

    private func applyLayerColors() {
        guard let theme = lastTheme else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            gridView.headerRuleColor = theme.foreground.withAlphaComponent(theme.isDark ? 0.30 : 0.32)
            gridView.sortMarkColor = theme.foreground
            gridView.rowRuleColor = theme.foreground.withAlphaComponent(theme.isDark ? 0.13 : 0.14)
            layer?.backgroundColor = theme.background.cgColor
            pinnedHeader.layer?.backgroundColor = theme.background.cgColor
            chartButton.applyTheme(foreground: theme.secondaryForeground, background: .clear)
            expandButton.applyTheme(foreground: theme.secondaryForeground, background: .clear)
        }
    }

    static func resolvedAlignments(_ table: MarkdownTable, colCount: Int) -> [MarkdownTable.Alignment] {
        ColumnAlignment.resolved(table.alignments, rows: table.rows.map { $0.map(\.plainText) }, count: colCount)
    }

    private static func buildRow(
        _ cells: [MarkdownTableCell],
        alignments: [MarkdownTable.Alignment],
        colCount: Int,
        isHeader: Bool,
        typography: TypographySnapshot,
        theme: TranscriptTheme,
        measureWidths: Bool
    ) -> [TableGridView.CellLayout] {
        let scale = isHeader ? headerScale : bodyScale
        return (0..<colCount).map { idx in
            let raw = idx < cells.count ? cells[idx].markdown : ""
            let align = idx < alignments.count ? alignments[idx] : .left
            let attr = NSMutableAttributedString(attributedString: TranscriptMarkdown.attributedString(
                forInlineCell: raw,
                typography: typography,
                theme: theme,
                scale: scale,
                weight: isHeader ? typography.weight.nsEmphasisWeight : nil))
            let all = NSRange(location: 0, length: attr.length)
            if isHeader {
                // Links keep their colour; everything else steps back to the secondary one.
                attr.enumerateAttribute(.link, in: all) { link, range, _ in
                    if link == nil { attr.addAttribute(.foregroundColor, value: theme.secondaryForeground, range: range) }
                }
            }
            if align == .right {
                // Fixed-width digits, so figures in a right-aligned column line up by place.
                attr.enumerateAttribute(.font, in: all) { font, range, _ in
                    guard let font = font as? NSFont else { return }
                    attr.addAttribute(.font, value: TypographySnapshot.monospacedDigits(font), range: range)
                }
            }
            // Measured before the paragraph style goes on, so alignment can't shift the result.
            var width: CGFloat = 0
            var wordWidth: CGFloat = 0
            if measureWidths {
                width = unwrappedWidth(attr)
                wordWidth = longestWordWidth(attr, fullWidth: width)
            }

            let style = NSMutableParagraphStyle()
            style.minimumLineHeight = typography.lineHeight(scale: scale)
            style.maximumLineHeight = typography.lineHeight(scale: scale)
            switch align {
            case .left, .natural: style.alignment = .left
            case .center: style.alignment = .center
            case .right: style.alignment = .right
            }
            attr.addAttribute(.paragraphStyle, value: style, range: all)
            return TableGridView.CellLayout(
                attributed: attr, alignment: align, width: width, wordWidth: wordWidth)
        }
    }

    /// Rendered width of the widest unbreakable word in `attr`. CJK scalars are treated as
    /// break boundaries so space-free CJK prose does not inflate a column's minimum width.
    private static func longestWordWidth(_ attr: NSAttributedString, fullWidth: CGFloat) -> CGFloat {
        let text = attr.string as NSString
        guard text.length > 0 else { return 0 }
        var widest: CGFloat = 0
        var wordStart = 0
        for index in 0...text.length {
            let atBreak = index == text.length
                || UnicodeScalar(text.character(at: index)).map(isWordBreakScalar) == true
            guard atBreak else { continue }
            let length = index - wordStart
            if length > 0 {
                if length == text.length { return fullWidth }
                let range = NSRange(location: wordStart, length: length)
                widest = max(widest, unwrappedWidth(attr.attributedSubstring(from: range)))
            }
            wordStart = index + 1
        }
        return widest
    }

    private static func isWordBreakScalar(_ scalar: UnicodeScalar) -> Bool {
        if CharacterSet.whitespacesAndNewlines.contains(scalar) { return true }
        let v = scalar.value
        return (0x3000...0x30FF).contains(v)
            || (0x3400...0x4DBF).contains(v)
            || (0x4E00...0x9FFF).contains(v)
            || (0xF900...0xFAFF).contains(v)
            || (0xFF00...0xFFEF).contains(v)
    }

    /// Width of `text` on a single line, with a spare point so a cell given exactly this
    /// much never wraps.
    private static func unwrappedWidth(_ text: NSAttributedString) -> CGFloat {
        guard text.length > 0 else { return 0 }
        let size = CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        return ceil(text.boundingRect(with: size, options: [.usesLineFragmentOrigin, .usesFontLeading]).width) + 1
    }
}
