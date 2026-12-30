import AppKit
import SwiftUI

/// A sent prompt taken apart into what the user typed and the "Add to Message" quotes it
/// carries, so it is drawn with quote bars instead of the `>` marks the model reads.
enum QuotedPrompt {
    enum Part {
        case text(String)
        case quote(ComposerQuote)
    }

    /// Most visual lines a quote shows before clamping behind "Show more".
    static let maxCollapsedLines = 3
    /// Subtle metadata scale and opacity for the quote's origin tag ("From the reply to: …").
    static let labelScale: CGFloat = 0.75
    static let labelLineHeightScale: CGFloat = 0.78
    static let bodyScale: CGFloat = 0.94
    static let bodyLineHeightScale: CGFloat = 0.94
    static let toggleScale: CGFloat = 0.76

    static func labelColor(in theme: TranscriptTheme) -> NSColor {
        theme.foreground.withAlphaComponent(theme.isDark ? 0.42 : 0.46)
    }

    static func bodyColor(in theme: TranscriptTheme) -> NSColor {
        theme.foreground.withAlphaComponent(0.8)
    }

    static func barColor(in theme: TranscriptTheme) -> NSColor {
        theme.foreground.withAlphaComponent(theme.isDark ? 0.22 : 0.18)
    }

    /// The parts of `prompt` in wire order, or nil when it carries no quote. Only what
    /// `ComposerQuote.prompt` writes counts: a `>` the user typed stays as typed.
    static func parts(of prompt: String) -> [Part]? {
        guard prompt.contains("> From ") else { return nil }
        let lines = prompt.split(separator: "\n", omittingEmptySubsequences: false)
        var parts: [Part] = []
        var typed: [Substring] = []
        var hasQuote = false

        func flushTyped() {
            let text = typed.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !text.isEmpty { parts.append(.text(text)) }
            typed.removeAll()
        }

        var index = 0
        while index < lines.count {
            let startsBlock = index == 0 || lines[index - 1].isEmpty
            if startsBlock, index + 2 < lines.count, lines[index + 1] == ">",
               let source = ComposerQuote.source(fromHeader: lines[index])
            {
                let quoted = lines[(index + 2)...].prefix { $0 == ">" || $0.hasPrefix("> ") }
                let text = quoted.map { $0.dropFirst(2) }.joined(separator: "\n")
                if let quote = ComposerQuote(text: text, origin: source.origin, turnPrompt: source.turnPrompt) {
                    flushTyped()
                    parts.append(.quote(quote))
                    hasQuote = true
                    index = quoted.endIndex
                    continue
                }
            }
            typed.append(lines[index])
            index += 1
        }
        flushTyped()
        return hasQuote ? parts : nil
    }

    /// Display order: quotes above what the user typed, matching the composer.
    static func orderedForDisplay(_ parts: [Part]) -> [Part] {
        var quotes: [Part] = []
        var texts: [Part] = []
        for part in parts {
            switch part {
            case .quote: quotes.append(part)
            case .text: texts.append(part)
            }
        }
        return quotes + texts
    }

    /// Separate a prompt's quotes from the text the user typed, or nil when it carries no quote.
    static func split(of prompt: String) -> (quotes: [ComposerQuote], text: String)? {
        guard let parts = parts(of: prompt) else { return nil }
        var quotes: [ComposerQuote] = []
        var texts: [String] = []
        for part in parts {
            switch part {
            case .quote(let quote): quotes.append(quote)
            case .text(let typed): texts.append(typed)
            }
        }
        return (quotes, texts.joined(separator: "\n\n"))
    }
}

extension TranscriptMarkdown {
    /// A prompt's `parts`: quotes on top beside a bar under a quiet origin tag, followed by
    /// the typed message as any prompt's.
    static func attributedString(
        forQuotedPrompt parts: [QuotedPrompt.Part],
        typography: TypographySnapshot,
        theme: TranscriptTheme,
        baseWeight: NSFont.Weight?,
        inlineCodeFill: NSColor?
    ) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for part in QuotedPrompt.orderedForDisplay(parts) {
            if out.length > 0 {
                // A short line of its own, outside the quote, so the bar doesn't run into the gap.
                out.append(NSAttributedString(string: "\n"))
                out.append(NSAttributedString(
                    string: "\n", attributes: quotedAttributes(font: .systemFont(ofSize: 4), lineHeight: 10)))
            }
            switch part {
            case .text(let text):
                out.append(attributedString(
                    forHumanPrompt: text, typography: typography, theme: theme,
                    baseWeight: baseWeight, inlineCodeFill: inlineCodeFill))
            case .quote(let quote):
                let block = NSMutableAttributedString(string: quote.label + "\n", attributes: quotedAttributes(
                    font: typography.proseNSFont(scale: QuotedPrompt.labelScale, weight: .regular),
                    lineHeight: typography.lineHeight(scale: QuotedPrompt.labelLineHeightScale),
                    color: QuotedPrompt.labelColor(in: theme),
                    lineBreak: .byTruncatingTail))
                block.append(NSAttributedString(string: quote.text, attributes: quotedAttributes(
                    font: typography.proseNSFont(scale: QuotedPrompt.bodyScale, weight: baseWeight),
                    lineHeight: typography.lineHeight(scale: QuotedPrompt.bodyLineHeightScale),
                    color: QuotedPrompt.bodyColor(in: theme))))
                let range = NSRange(location: 0, length: block.length)
                block.addAttribute(.pcodeBlockquoteDepth, value: 1, range: range)
                block.enumerateAttribute(.paragraphStyle, in: range) { value, run, _ in
                    guard let style = (value as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle
                    else { return }
                    style.firstLineHeadIndent = MarkdownIndent.quoteStep
                    style.headIndent = MarkdownIndent.quoteStep
                    block.addAttribute(.paragraphStyle, value: style, range: run)
                }
                out.append(block)
            }
        }
        return out
    }

    fileprivate static func quotedAttributes(
        font: NSFont, lineHeight: CGFloat, color: NSColor = .clear,
        lineBreak: NSLineBreakMode = .byWordWrapping
    ) -> [NSAttributedString.Key: Any] {
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = lineHeight
        style.maximumLineHeight = lineHeight
        style.lineBreakMode = lineBreak
        return [.font: font, .foregroundColor: color, .paragraphStyle: style]
    }
}

/// Subtle inline "Show more" / "Show less" button under a long quote inside a prompt row.
final class PromptQuoteToggleButton: NSButton, TranscriptControl {
    private var isHovered = false { didSet { if isHovered != oldValue { updateAppearance() } } }
    private var restingColor: NSColor = .secondaryLabelColor
    private var hoverColor: NSColor = .labelColor
    private var labelFont: NSFont = .systemFont(ofSize: 11, weight: .medium)
    private var labelText = ""

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        bezelStyle = .inline
        setButtonType(.momentaryChange)
        alignment = .left
        focusRingType = .none
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(title: String, font: NSFont, restingColor: NSColor, hoverColor: NSColor) {
        labelText = title
        labelFont = font
        self.restingColor = restingColor
        self.hoverColor = hoverColor
        updateAppearance()
    }

    func updateAppearance() {
        let color = isHovered ? hoverColor : restingColor
        attributedTitle = NSAttributedString(string: labelText, attributes: [
            .font: labelFont,
            .foregroundColor: color,
        ])
    }

    func resetHover() {
        isHovered = false
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }
}

/// One quoted excerpt rendered above a sent prompt's typed text: vertical left bar, quiet
/// origin label, body clamped to `QuotedPrompt.maxCollapsedLines` visual lines, and an
/// inline "Show more" / "Show less" toggle when the quote overflows.
final class PromptQuoteView: NSView {
    private static let barWidth: CGFloat = 3
    private static let labelToBodyGap: CGFloat = 2
    private static let bodyToToggleGap: CGFloat = 3
    private static let fadeWidth: CGFloat = 44

    private let barLayer = CALayer()
    let labelField = NSTextField(labelWithString: "")
    let bodyView = TextKit2BlockView()
    let toggleButton = PromptQuoteToggleButton(frame: .zero)

    private var onToggle: (() -> Void)?
    private var lastTheme: TranscriptTheme?
    private var lastIsExpanded = false
    /// Whether this quote exceeds `QuotedPrompt.maxCollapsedLines` at the current width.
    private(set) var isExpandable = false
    /// Whether the body is currently clipped to `QuotedPrompt.maxCollapsedLines`.
    private(set) var isClamped = false
    /// Right edge of the first line (the origin label), for action-bar overlap checks.
    private(set) var firstLineMaxX: CGFloat = 0

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        barLayer.cornerRadius = Self.barWidth * 0.5
        layer?.addSublayer(barLayer)

        labelField.isEditable = false
        labelField.isSelectable = false
        labelField.drawsBackground = false
        labelField.isBezeled = false
        labelField.lineBreakMode = .byTruncatingTail
        labelField.maximumNumberOfLines = 1
        labelField.usesSingleLineMode = true
        labelField.cell?.truncatesLastVisibleLine = true
        addSubview(labelField)

        bodyView.wantsLayer = true
        bodyView.layer?.masksToBounds = true
        addSubview(bodyView)

        toggleButton.target = self
        toggleButton.action = #selector(togglePressed)
        toggleButton.isHidden = true
        addSubview(toggleButton)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func togglePressed() {
        toggleButton.resetHover()
        onToggle?()
    }

    func resetForReuse() {
        onToggle = nil
        lastTheme = nil
        lastIsExpanded = false
        isExpandable = false
        isClamped = false
        firstLineMaxX = 0
        bodyView.layer?.mask = nil
        bodyView.markedTerms = nil
        toggleButton.resetHover()
        toggleButton.isHidden = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    /// Lay out `quote` within `width` and return its natural width (<= `width`) and total height.
    func configure(
        quote: ComposerQuote,
        expanded: Bool,
        width: CGFloat,
        typography: TypographySnapshot,
        theme: TranscriptTheme,
        baseWeight: NSFont.Weight?,
        onToggle: (() -> Void)?
    ) -> CGSize {
        self.onToggle = onToggle
        lastTheme = theme
        lastIsExpanded = expanded

        let indent = MarkdownIndent.quoteStep
        let bodyWidth = max(1, width - indent)

        let labelFont = typography.proseNSFont(scale: QuotedPrompt.labelScale, weight: .regular)
        let labelHeight = ceil(typography.lineHeight(scale: QuotedPrompt.labelLineHeightScale))
        labelField.stringValue = quote.label
        labelField.font = labelFont
        // NSTextFieldCell draws with a 2pt horizontal inset on each side; compensate on the
        // leading edge so the origin tag aligns flush with the quote body and toggle below.
        let labelNatural = ceil(labelField.fittingSize.width)
        let labelDisplayWidth = max(0, labelNatural - 2)
        labelField.frame = CGRect(x: indent - 2, y: 0, width: bodyWidth + 2, height: labelHeight)

        let bodyAttr = NSAttributedString(string: quote.text, attributes: TranscriptMarkdown.quotedAttributes(
            font: typography.proseNSFont(scale: QuotedPrompt.bodyScale, weight: baseWeight),
            lineHeight: typography.lineHeight(scale: QuotedPrompt.bodyLineHeightScale),
            color: QuotedPrompt.bodyColor(in: theme)))
        let fullBodyHeight = bodyView.configure(attributedText: bodyAttr, width: bodyWidth)
        let (lines, hasMoreLines) = bodyView.lineFrames(limit: QuotedPrompt.maxCollapsedLines)
        isExpandable = hasMoreLines
        isClamped = hasMoreLines && !expanded
        let firstBodyLineMaxX = ceil(lines.first?.maxX ?? 0)
        // Cover both the origin tag and the top line of the quote body so `.bar`/`.band` resting
        // action buttons never sit on top of either.
        firstLineMaxX = min(width, indent + max(labelDisplayWidth, firstBodyLineMaxX))

        let visibleBodyHeight = isClamped ? ceil(lines.last?.maxY ?? fullBodyHeight) : ceil(fullBodyHeight)
        let bodyY = labelHeight + Self.labelToBodyGap
        bodyView.frame = CGRect(x: indent, y: bodyY, width: bodyWidth, height: visibleBodyHeight)
        applyFadeMask(lastLine: isClamped ? lines.last : nil, bodyWidth: bodyWidth)

        let bodyNatural: CGFloat = isClamped
            ? ceil(lines.map(\.maxX).max() ?? bodyView.visibleTextMaxX)
            : ceil(bodyView.visibleTextMaxX)

        var totalHeight = bodyY + visibleBodyHeight
        var toggleNatural: CGFloat = 0
        if isExpandable {
            let title = expanded ? "Show less" : "Show more"
            let toggleFont = typography.proseNSFont(scale: QuotedPrompt.toggleScale, weight: .medium)
            toggleButton.configure(
                title: title,
                font: toggleFont,
                restingColor: theme.secondaryForeground,
                hoverColor: theme.foreground)
            let titleWidth = ceil(toggleButton.fittingSize.width) + 2
            let toggleHeight = ceil(typography.lineHeight(scale: QuotedPrompt.toggleScale)) + 2
            toggleNatural = min(bodyWidth, titleWidth)
            toggleButton.frame = CGRect(
                x: indent, y: totalHeight + Self.bodyToToggleGap,
                width: toggleNatural, height: toggleHeight)
            toggleButton.toolTip = expanded ? "Collapse quote" : "Show full quote"
            toggleButton.setAccessibilityLabel(expanded ? "Collapse quote" : "Show full quote")
            toggleButton.isHidden = false
            totalHeight = toggleButton.frame.maxY
        } else {
            toggleButton.resetHover()
            toggleButton.isHidden = true
            toggleButton.frame = .zero
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        barLayer.frame = CGRect(x: 0, y: 1, width: Self.barWidth, height: max(1, totalHeight - 2))
        CATransaction.commit()

        applyColors()
        let naturalWidth = min(width, indent + max(labelDisplayWidth, bodyNatural, toggleNatural) + 2)
        return CGSize(width: naturalWidth, height: totalHeight)
    }

    /// Gently fade the trailing end of the last clamped line only when it nears the right margin.
    private func applyFadeMask(lastLine: CGRect?, bodyWidth: CGFloat) {
        guard let lastLine, lastLine.maxX >= bodyWidth * 0.72, let textLayer = bodyView.layer else {
            bodyView.layer?.mask = nil
            return
        }
        let bounds = bodyView.bounds
        let fadeEnd = min(bounds.width, lastLine.maxX)
        let fadeW = min(Self.fadeWidth, max(0, lastLine.width * 0.4))
        let fadeStart = max(0, fadeEnd - fadeW)
        let mask = CALayer()
        mask.frame = bounds
        let solidAbove = CALayer()
        solidAbove.backgroundColor = NSColor.black.cgColor
        solidAbove.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(0, lastLine.minY))
        let lastLineHeight = max(0, bounds.height - lastLine.minY)
        let solidLine = CALayer()
        solidLine.backgroundColor = NSColor.black.cgColor
        solidLine.frame = CGRect(x: 0, y: lastLine.minY, width: fadeStart, height: lastLineHeight)
        let fade = CAGradientLayer()
        fade.colors = [NSColor.black.cgColor, NSColor.black.withAlphaComponent(0).cgColor]
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        fade.frame = CGRect(x: fadeStart, y: lastLine.minY, width: max(0, fadeEnd - fadeStart), height: lastLineHeight)
        mask.addSublayer(solidAbove)
        mask.addSublayer(solidLine)
        mask.addSublayer(fade)
        mask.isGeometryFlipped = textLayer.isGeometryFlipped
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        textLayer.mask = mask
        CATransaction.commit()
    }

    func applyColors() {
        guard let theme = lastTheme else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            barLayer.backgroundColor = QuotedPrompt.barColor(in: theme).cgColor
            CATransaction.commit()
            labelField.textColor = QuotedPrompt.labelColor(in: theme)
            if !toggleButton.isHidden { toggleButton.updateAppearance() }
        }
    }

    func accessibilityAction(index: Int, total: Int) -> (name: String, perform: () -> Void)? {
        guard isExpandable, let onToggle else { return nil }
        let suffix = total > 1 ? " \(index + 1)" : ""
        return ((lastIsExpanded ? "Collapse quote" : "Show full quote") + suffix, onToggle)
    }
}

/// Vertical stack of `PromptQuoteView`s rendered above a prompt row's typed text.
final class PromptQuoteStack: NSView {
    static let quoteGap: CGFloat = 10
    static let textGap: CGFloat = 10

    private(set) var quoteViews: [PromptQuoteView] = []
    private var visibleCount = 0
    override var isFlipped: Bool { true }

    var firstLineMaxX: CGFloat { quoteViews.first?.firstLineMaxX ?? 0 }

    var namedActions: [(name: String, perform: () -> Void)] {
        let active = quoteViews.prefix(visibleCount)
        return active.enumerated().compactMap { index, view in
            view.accessibilityAction(index: index, total: visibleCount)
        }
    }

    func setMarkedTerms(_ terms: SearchTerms?) {
        for view in quoteViews.prefix(visibleCount) {
            view.bodyView.markedTerms = terms
        }
    }

    func resetForReuse() {
        visibleCount = 0
        for view in quoteViews {
            view.resetForReuse()
            view.isHidden = true
        }
        isHidden = true
    }

    func applyColors() {
        for view in quoteViews where !view.isHidden { view.applyColors() }
    }

    /// Lay out `quotes` within `width`, returning the widest natural width (<= `width`) and total height.
    func configure(
        quotes: [ComposerQuote],
        expandedIndices: Set<Int>,
        width: CGFloat,
        typography: TypographySnapshot,
        theme: TranscriptTheme,
        baseWeight: NSFont.Weight?,
        onToggle: ((Int) -> Void)?
    ) -> CGSize {
        guard !quotes.isEmpty else {
            resetForReuse()
            return .zero
        }
        isHidden = false
        visibleCount = quotes.count
        while quoteViews.count < quotes.count {
            let view = PromptQuoteView(frame: .zero)
            addSubview(view)
            quoteViews.append(view)
        }
        for index in quotes.count..<quoteViews.count {
            quoteViews[index].resetForReuse()
            quoteViews[index].isHidden = true
            quoteViews[index].frame = .zero
        }

        var y: CGFloat = 0
        var maxNaturalWidth: CGFloat = 0
        for (index, quote) in quotes.enumerated() {
            if index > 0 { y += Self.quoteGap }
            let view = quoteViews[index]
            view.isHidden = false
            let size = view.configure(
                quote: quote,
                expanded: expandedIndices.contains(index),
                width: width,
                typography: typography,
                theme: theme,
                baseWeight: baseWeight,
                onToggle: onToggle.map { toggle in { toggle(index) } })
            view.frame = CGRect(x: 0, y: y, width: width, height: size.height)
            maxNaturalWidth = max(maxNaturalWidth, size.width)
            y += size.height
        }
        return CGSize(width: maxNaturalWidth, height: y)
    }
}

/// A waiting prompt's text, its quotes cut to a line each above the message until it lands
/// in the transcript.
struct PendingPromptText: View {
    let text: String
    let font: Font
    let foreground: Color
    let accent: Color
    /// Quotes shown above the typed message; the rest are counted so a waiting prompt stays small.
    private static let maxQuotes = 2

    var body: some View {
        if let split = QuotedPrompt.split(of: text) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(split.quotes.prefix(Self.maxQuotes).enumerated()), id: \.offset) { _, quote in
                    self.quote(quote)
                }
                if split.quotes.count > Self.maxQuotes {
                    Text("+\(split.quotes.count - Self.maxQuotes) more")
                        .font(.system(size: 11))
                        .foregroundStyle(foreground.opacity(0.5))
                }
                if !split.text.isEmpty {
                    prose(split.text)
                }
            }
        } else if let answers = AnsweredQuestion.parse(text) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(answers.prefix(Self.maxQuotes).enumerated()), id: \.offset) { _, entry in
                    VStack(alignment: .leading, spacing: 3) {
                        Group {
                            if !entry.header.isEmpty {
                                let topic = Text(entry.header).fontWeight(.semibold).foregroundStyle(accent)
                                let dot = Text(" · ").foregroundStyle(foreground.opacity(0.45))
                                let question = Text(entry.question).foregroundStyle(foreground.opacity(0.68))
                                Text("\(topic)\(dot)\(question)")
                            } else {
                                Text(entry.question).foregroundStyle(foreground.opacity(0.68))
                            }
                        }
                        .font(.system(size: 12))
                        .lineLimit(1)
                        if entry.skipped && entry.picked.isEmpty && entry.typed.isEmpty {
                            Text(AnsweredQuestion.skippedText)
                                .font(.system(size: 13).italic())
                                .foregroundStyle(foreground.opacity(0.68))
                        } else {
                            if !entry.picked.isEmpty {
                                ChipFlowLayout(spacing: 5) {
                                    ForEach(Array(entry.picked.enumerated()), id: \.offset) { _, option in
                                        HStack(spacing: 4) {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 9, weight: .bold))
                                                .foregroundStyle(accent)
                                                .accessibilityHidden(true)
                                            Text(verbatim: option)
                                                .font(.system(size: 12.5, weight: .semibold))
                                                .foregroundStyle(foreground)
                                                .lineLimit(1)
                                        }
                                        .padding(.horizontal, 7).padding(.vertical, 2)
                                        .background(accent.opacity(0.15), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                    }
                                }
                            }
                            if !entry.typed.isEmpty {
                                prose(entry.typed)
                            }
                        }
                    }
                }
                if answers.count > Self.maxQuotes {
                    Text("+\(answers.count - Self.maxQuotes) more")
                        .font(.system(size: 11))
                        .foregroundStyle(foreground.opacity(0.5))
                }
            }
        } else {
            prose(text)
        }
    }

    private func prose(_ text: String) -> some View {
        // No picture shows here, so say that one is waiting too.
        Text(PromptImages.displayText(text, namesAllImages: true))
            .font(font)
            .foregroundStyle(foreground.opacity(0.92))
            .lineLimit(3)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func quote(_ quote: ComposerQuote) -> some View {
        Text(quote.singleLine)
            .font(.system(size: 12))
            .foregroundStyle(foreground.opacity(0.7))
            .lineLimit(1)
            .padding(.leading, 11)
            .overlay(alignment: .leading) { ComposerQuote.bar(accent) }
    }
}
