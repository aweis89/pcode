import AppKit

/// Referenced lines as code: the file and line numbers over the lines themselves, which stand
/// beside the bar a quote has, with those around them dimmed. Above the editor and in the sent
/// prompt alike.
final class LineCardView: NSView, TranscriptControl {
    static let gap: CGFloat = 8
    private static let headerHeight: CGFloat = 25
    private static let rowHeight: CGFloat = 16
    private static let bottomPad: CGFloat = 7
    private static let inset: CGFloat = 10
    private static let barWidth: CGFloat = 3
    private static let maxWidth: CGFloat = 560
    private static let minWidth: CGFloat = 220
    private static let radius: CGFloat = 8

    private var lines: ReferencedLines?
    private var theme: TranscriptTheme?
    private var tokens: [[SyntaxToken]] = []
    private var highlighting: Task<Void, Never>?
    private var isHovered = false { didSet { if isHovered != oldValue { needsDisplay = true } } }
    /// Shows the lines in their file.
    var open: (() -> Void)? {
        didSet {
            if open == nil { isHovered = false }
            window?.invalidateCursorRects(for: self)
        }
    }
    /// Kept clear at the end of the header, for a button over it.
    var trailingInset: CGFloat = 0

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { highlighting?.cancel() }

    // MARK: Size

    static func height(_ lines: ReferencedLines) -> CGFloat {
        guard let rows = lines.snippet?.rows else { return headerHeight }
        return headerHeight + CGFloat(rows.count) * rowHeight + bottomPad
    }

    /// Wide enough for its longest line, up to `width`.
    static func size(_ lines: ReferencedLines, width: CGFloat) -> CGSize {
        let rows = lines.snippet?.rows ?? []
        let advance = advance(of: codeFont)
        let code = codeX(rows, advance: advance) + CGFloat(rows.map(\.text.count).max() ?? 0) * advance + inset * 2
        let header = header(lines.reference, theme: nil).size().width + 28 + inset * 2
        return CGSize(width: max(1, min(width, maxWidth, ceil(max(code, header, minWidth)))), height: height(lines))
    }

    private static var codeFont: NSFont {
        let font = Typography.shared.snapshot.codeNSFont()
        return NSFont(descriptor: font.fontDescriptor, size: 11) ?? font
    }

    private static func advance(of font: NSFont) -> CGFloat {
        ("0" as NSString).size(withAttributes: [.font: font]).width
    }

    private static func isDiff(_ rows: [LineSnippet.Row]) -> Bool {
        rows.contains { $0.kind == .added || $0.kind == .deleted }
    }

    /// Where the line numbers end.
    private static func numbersEnd(_ rows: [LineSnippet.Row], advance: CGFloat) -> CGFloat {
        let digits = max(2, rows.compactMap(\.number).max().map { String($0).count } ?? 0)
        return inset + barWidth + 8 + CGFloat(digits) * advance
    }

    private static func codeX(_ rows: [LineSnippet.Row], advance: CGFloat) -> CGFloat {
        numbersEnd(rows, advance: advance) + (isDiff(rows) ? advance + 8 : 0) + 10
    }

    // MARK: Contents

    func show(_ lines: ReferencedLines, theme: TranscriptTheme) {
        guard lines != self.lines || theme != self.theme else { return }
        let isNew = lines != self.lines
        self.lines = lines
        self.theme = theme
        toolTip = "Show \(lines.reference.path):\(lines.reference.numbers)"
        setAccessibilityLabel(lines.reference.spokenLabel)
        setAccessibilityValue(lines.snippet?.rows.map(\.text).joined(separator: "\n"))
        if isNew { highlight() }
        needsDisplay = true
    }

    private func highlight() {
        highlighting?.cancel()
        tokens = []
        guard let lines, let rows = lines.snippet?.rows else { return }
        // A gap's words are not code.
        let code = rows.map { $0.kind == .gap ? "" : $0.text }.joined(separator: "\n")
        let language = FileDiff.inferLanguage(for: lines.reference.path)
        if let cached = PrismSyntaxHighlighter.shared.cachedTokens(code: code, language: language) {
            tokens = DiffSyntaxStore.splitTokensByLine(cached, lineCount: rows.count)
            return
        }
        highlighting = Task { @MainActor [weak self] in
            let found = await PrismSyntaxHighlighter.shared.tokenize(code: code, language: language)
            guard !Task.isCancelled, let self else { return }
            self.tokens = DiffSyntaxStore.splitTokensByLine(found, lineCount: rows.count)
            self.needsDisplay = true
        }
    }

    // MARK: Drawing

    private static func header(_ reference: LineReference, theme: TranscriptTheme?) -> NSAttributedString {
        let foreground = theme?.foreground ?? .labelColor
        let out = NSMutableAttributedString(string: reference.fileName, attributes: [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
            .foregroundColor: foreground.withAlphaComponent(0.9),
        ])
        out.append(NSAttributedString(string: "  \(reference.numbers)", attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium),
            .foregroundColor: theme?.accent ?? .controlAccentColor,
        ]))
        if !reference.folder.isEmpty {
            out.append(NSAttributedString(string: "   \(reference.folder)", attributes: [
                .font: NSFont.systemFont(ofSize: 10.5), .foregroundColor: foreground.withAlphaComponent(0.45),
            ]))
        }
        return truncating(out)
    }

    private static func truncating(_ text: NSMutableAttributedString) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        text.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: text.length))
        return text
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let lines, let theme, let context = NSGraphicsContext.current?.cgContext else { return }
        let card = NSBezierPath(roundedRect: bounds, xRadius: Self.radius, yRadius: Self.radius)
        theme.foreground.withAlphaComponent(isHovered ? 0.09 : 0.06).setFill()
        card.fill()

        let symbol = PromptImages.symbol(PromptImages.linesSymbol, size: 9, color: theme.accent)
        let symbolSize = symbol?.size ?? .zero
        symbol?.draw(
            in: CGRect(
                x: Self.inset, y: (Self.headerHeight - symbolSize.height) / 2,
                width: symbolSize.width, height: symbolSize.height),
            from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        let headerX = Self.inset + symbolSize.width + 6
        Self.header(lines.reference, theme: theme).draw(
            with: CGRect(x: headerX, y: 5, width: max(1, bounds.width - headerX - Self.inset - trailingInset), height: 16),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        if let rows = lines.snippet?.rows { draw(rows, theme: theme, in: context) }
    }

    private func draw(_ rows: [LineSnippet.Row], theme: TranscriptTheme, in context: CGContext) {
        let font = Self.codeFont
        let advance = Self.advance(of: font)
        let numbersEnd = Self.numbersEnd(rows, advance: advance)
        let codeX = Self.codeX(rows, advance: advance)
        let backdrop = theme.background.blended(withFraction: 0.06, of: theme.foreground) ?? theme.background
        let palette = SyntaxPalette.make(background: backdrop, foreground: theme.foreground)
        let textY = ((Self.rowHeight - ceil(font.ascender - font.descender)) / 2).rounded()

        for (index, row) in rows.enumerated() {
            let top = Self.headerHeight + CGFloat(index) * Self.rowHeight
            let sign: (String, NSColor)? = switch row.kind {
            case .added: ("+", .systemGreen)
            case .deleted: ("−", .systemRed)
            case .plain, .gap: nil
            }
            context.saveGState()
            defer { context.restoreGState() }
            if row.isReferenced {
                (sign?.1 ?? theme.accent).withAlphaComponent(theme.isDark ? 0.14 : 0.10).setFill()
                CGRect(
                    x: Self.inset + Self.barWidth, y: top,
                    width: bounds.width - Self.inset * 2 - Self.barWidth, height: Self.rowHeight).fill()
            } else {
                context.setAlpha(0.5)
            }
            if let number = row.number {
                let text = NSAttributedString(string: "\(number)", attributes: [
                    .font: font, .foregroundColor: theme.foreground.withAlphaComponent(0.55),
                ])
                text.draw(at: CGPoint(x: numbersEnd - text.size().width, y: top + textY))
            }
            if let (mark, color) = sign {
                NSAttributedString(string: mark, attributes: [.font: font, .foregroundColor: color])
                    .draw(at: CGPoint(x: numbersEnd + 8, y: top + textY))
            }
            text(of: row, at: index, font: font, palette: palette, theme: theme).draw(
                with: CGRect(
                    x: codeX, y: top + textY, width: max(1, bounds.width - codeX - Self.inset - 4),
                    height: Self.rowHeight),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }

        // One bar beside the lines meant, as beside a quote.
        theme.accent.withAlphaComponent(0.8).setFill()
        for run in rows.indices.filter({ rows[$0].isReferenced }).runs {
            let bar = CGRect(
                x: Self.inset, y: Self.headerHeight + CGFloat(run.lowerBound) * Self.rowHeight,
                width: Self.barWidth, height: CGFloat(run.count) * Self.rowHeight)
            NSBezierPath(roundedRect: bar, xRadius: 1.5, yRadius: 1.5).fill()
        }
    }

    private func text(
        of row: LineSnippet.Row, at index: Int, font: NSFont, palette: SyntaxPalette, theme: TranscriptTheme
    ) -> NSAttributedString {
        let out = NSMutableAttributedString()
        if row.kind == .gap {
            out.append(NSAttributedString(string: "⋯  \(row.text)", attributes: [
                .font: NSFont.systemFont(ofSize: 10.5), .foregroundColor: theme.foreground.withAlphaComponent(0.55),
            ]))
        } else {
            let known = tokens.indices.contains(index) ? tokens[index] : []
            for token in known.isEmpty ? [SyntaxToken(content: row.text, kind: .plain)] : known {
                out.append(NSAttributedString(string: token.content, attributes: [
                    .font: font, .foregroundColor: palette.color(for: token.kind),
                ]))
            }
        }
        return Self.truncating(out)
    }

    // MARK: Opening

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func mouseEntered(with event: NSEvent) { isHovered = open != nil }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func resetCursorRects() { if open != nil { addCursorRect(bounds, cursor: .pointingHand) } }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// Taken, or the mouse-up would go to whatever is behind.
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { open?() }
    }
    override func accessibilityPerformPress() -> Bool {
        open?()
        return open != nil
    }
}

private extension [Int] {
    /// Where the numbers, in order, follow each other.
    var runs: [Range<Int>] {
        reduce(into: []) { runs, index in
            if let last = runs.last, last.upperBound == index {
                runs[runs.count - 1] = last.lowerBound..<(index + 1)
            } else {
                runs.append(index..<(index + 1))
            }
        }
    }
}

/// The lines a sent prompt named, one card under the other.
final class LineCardStack: NSView {
    private(set) var cards: [LineCardView] = []

    override var isFlipped: Bool { true }

    /// The clicks, for VoiceOver.
    var namedActions: [(String, () -> Void)] {
        cards.compactMap { card in
            card.open.map { ("Show \(card.accessibilityLabel() ?? "lines")", $0) }
        }
    }

    static func size(_ lines: [ReferencedLines], width: CGFloat) -> CGSize {
        let sizes = lines.map { LineCardView.size($0, width: width) }
        return CGSize(
            width: sizes.map(\.width).max() ?? 0,
            height: sizes.map(\.height).reduce(0, +) + LineCardView.gap * CGFloat(max(0, lines.count - 1)))
    }

    /// Set the frame first: the cards fill its width.
    func show(_ lines: [ReferencedLines], theme: TranscriptTheme, open: ((LineReference) -> Void)?) {
        while cards.count > lines.count { cards.removeLast().removeFromSuperview() }
        while cards.count < lines.count {
            let card = LineCardView()
            cards.append(card)
            addSubview(card)
        }
        var y: CGFloat = 0
        for (card, line) in zip(cards, lines) {
            card.show(line, theme: theme)
            card.open = open.map { open in { open(line.reference) } }
            card.frame = CGRect(x: 0, y: y, width: bounds.width, height: LineCardView.height(line))
            y = card.frame.maxY + LineCardView.gap
        }
    }
}
