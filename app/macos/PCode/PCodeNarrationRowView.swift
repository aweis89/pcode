import AppKit

/// A demoted assistant message (`.narration`): the message's opening text, dimmed like
/// thinking and clamped to two lines, with a chevron in the gutter to expand it in place, like
/// the collapsed tool rows around it (the row hangs into the gutter the same way, so the text
/// keeps the prose's left edge). Once expanded, the same row becomes a small "Show less"
/// header above the message's own rows.
final class PCodeNarrationRowView: NSView, PCodeTranscriptRowHosting {
    /// Same scale and muted colours as `PCodeThinkingCardView`, the transcript's other quiet text.
    static let bodyScale: CGFloat = PCodeThinkingCardView.bodyScale
    static let headerScale: CGFloat = 0.8
    static let maxCollapsedLines = 2
    static let verticalPadding: CGFloat = 2
    /// Width of the fade standing in for an ellipsis at the end of the last visible line.
    private static let fadeWidth: CGFloat = 56

    let itemKind: PCodeTranscriptItem.Kind = .narration
    let textView = PCodeTextKit2BlockView()
    private let headerLabel = NSTextField(labelWithString: "Show less")
    let glyphView = PCodeRowDisclosureGlyph()
    let tapButton = PCodeDisclosureHeaderButton()
    private var onToggle: (() -> Void)?
    private var lastTheme: PCodeTranscriptTheme?
    private var lastHovered = false
    private var lastIsExpanded = false
    private var hasConfigured = false
    /// The hover highlight and click target, hugging the text.
    private(set) var hugRect: CGRect = .zero

    /// The excerpt runs past two lines and is cut off (tests and accessibility).
    private(set) var isClamped = false
    /// A click expands or collapses the row.
    private(set) var isExpandable = false

    var primaryTextView: PCodeTextKit2BlockView? { lastIsExpanded ? nil : textView }
    var selectableTextLength: Int {
        lastIsExpanded ? 0 : (textView.textContentStorage.attributedString?.length ?? 0)
    }
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        addSubview(textView)

        headerLabel.isEditable = false
        headerLabel.isSelectable = false
        headerLabel.drawsBackground = false
        headerLabel.isBezeled = false
        headerLabel.isHidden = true
        addSubview(headerLabel)

        addSubview(glyphView)

        tapButton.target = self
        tapButton.action = #selector(togglePressed)
        addSubview(tapButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// The collapsed row's text: the excerpt as muted Markdown, the way thinking renders.
    static func attributedText(
        for payload: PCodeNarrationPayload,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme
    ) -> NSAttributedString {
        guard !payload.isExpanded else { return NSAttributedString() }
        return PCodeTranscriptMarkdown.attributedString(
            forProse: payload.excerpt,
            referenceDefinitions: payload.referenceDefinitions,
            typography: typography,
            theme: PCodeThinkingCardView.mutedTheme(theme),
            scale: bodyScale)
    }

    static func estimatedHeight(for payload: PCodeNarrationPayload, typography: PCodeTypographySnapshot) -> CGFloat {
        if payload.isExpanded {
            return typography.lineHeight(scale: headerScale) + verticalPadding * 2
        }
        let lines = min(maxCollapsedLines, max(1, payload.excerpt.count / 90 + 1))
        return CGFloat(lines) * typography.lineHeight(scale: bodyScale) + verticalPadding * 2
    }

    func setSelectedRange(_ range: NSRange?) {
        textView.selectedRange = lastIsExpanded ? nil : range
    }

    func setHovered(_ hovered: Bool) {
        guard lastHovered != hovered else { return }
        lastHovered = hovered
        applyColors(animated: true)
    }

    func hoverRegionContains(_ point: CGPoint) -> Bool {
        hugRect.contains(point)
    }

    var peekAnchorRect: CGRect? { (lastIsExpanded || !isExpandable) ? nil : hugRect }

    func resetForTranscriptReuse() {
        lastHovered = false
        hasConfigured = false
        lastIsExpanded = false
        onToggle = nil
        setSelectedRange(nil)
        setCurtainRevealProgress(nil)
        textView.inkSweepFrontier = nil
        textView.layer?.mask = nil
        layer?.removeAllAnimations()
        glyphView.reset()
        hugRect = .zero
        tapButton.setHoverTint(nil)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors(animated: false)
    }

    func configure(
        payload: PCodeNarrationPayload,
        attributedText: NSAttributedString,
        width: CGFloat,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme,
        selectedRange: NSRange?,
        onToggle: @escaping () -> Void
    ) -> CGFloat {
        let header = PCodeToolRowHeader.self
        let expansionChanged = hasConfigured && lastIsExpanded != payload.isExpanded
        self.onToggle = onToggle
        lastTheme = theme
        lastIsExpanded = payload.isExpanded
        hasConfigured = true

        let textX = header.textX
        let top = Self.verticalPadding
        let totalHeight: CGFloat
        let firstLineMidY: CGFloat
        let contentMaxX: CGFloat

        if payload.isExpanded {
            isClamped = false
            isExpandable = true
            textView.isHidden = true
            textView.layer?.mask = nil
            textView.selectedRange = nil
            let lineHeight = typography.lineHeight(scale: Self.headerScale)
            totalHeight = lineHeight + top * 2
            headerLabel.isHidden = false
            headerLabel.font = typography.proseNSFont(scale: Self.headerScale)
            headerLabel.textColor = theme.secondaryForeground
            headerLabel.sizeToFit()
            headerLabel.frame = CGRect(
                x: textX,
                y: floor((totalHeight - headerLabel.frame.height) * 0.5),
                width: min(headerLabel.frame.width, max(1, width - textX)),
                height: headerLabel.frame.height)
            // On the letters, as when collapsed, so toggling doesn't nudge the chevron.
            firstLineMidY = headerLabel.frame.minY + headerLabel.firstBaselineOffsetFromTop
                - (headerLabel.font.map(header.opticalRise) ?? 0)
            contentMaxX = headerLabel.frame.maxX
            tapButton.toolTip = "Collapse this note"
        } else {
            headerLabel.isHidden = true
            textView.isHidden = false
            let textWidth = max(1, width - textX - header.trailingInset)
            let fullHeight = textView.configure(attributedText: attributedText, width: textWidth)
            let (lines, hasMoreLines) = textView.lineFrames(limit: Self.maxCollapsedLines)
            isClamped = hasMoreLines
            isExpandable = hasMoreLines || payload.hasMore
            let visibleHeight = (hasMoreLines ? lines.last?.maxY : nil) ?? fullHeight
            textView.selectedRange = selectedRange
            textView.frame = CGRect(x: textX, y: top, width: textWidth, height: ceil(visibleHeight))
            totalHeight = ceil(visibleHeight) + top * 2
            applyFadeMask(lastLine: hasMoreLines ? lines.last : nil)
            let firstLine = lines.first ?? CGRect(x: 0, y: 0, width: textWidth, height: visibleHeight)
            // On the letters, as tool rows hang theirs, not on the line's taller box.
            firstLineMidY = header.textMidY(of: textView) ?? top + firstLine.midY
            contentMaxX = textX + min(textWidth, ceil(lines.map(\.maxX).max() ?? textWidth))
            tapButton.toolTip = nil
        }

        // The chevron hangs in the gutter beside the first line, where tool rows put theirs.
        glyphView.frame = header.glyphFrame(midY: firstLineMidY, within: totalHeight)
        glyphView.configure(
            status: .none,
            canExpand: isExpandable,
            isExpanded: payload.isExpanded,
            hovered: lastHovered,
            theme: theme,
            animated: expansionChanged)
        hugRect = isExpandable
            ? CGRect(
                x: header.hugMinX,
                y: max(0, top - 1),
                width: contentMaxX + header.hugTrailingPad - header.hugMinX,
                height: max(1, totalHeight - 2 * max(0, top - 1)))
            : .zero
        tapButton.frame = hugRect
        tapButton.isHidden = !isExpandable
        tapButton.setAccessibilityLabel(payload.isExpanded ? "Collapse this note" : "Show the whole note")
        applyColors(animated: false)
        return totalHeight
    }

    /// Fade the trailing end of the last visible line, standing in for an ellipsis.
    private func applyFadeMask(lastLine: CGRect?) {
        guard let lastLine, let textLayer = textView.layer else {
            textView.layer?.mask = nil
            return
        }
        let bounds = textView.bounds
        let fadeEnd = min(bounds.width, lastLine.maxX)
        let fadeW = min(Self.fadeWidth, max(0, lastLine.width * 0.5))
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

    private func applyColors(animated: Bool) {
        guard let theme = lastTheme else { return }
        glyphView.configure(
            status: .none,
            canExpand: isExpandable,
            isExpanded: lastIsExpanded,
            hovered: lastHovered,
            theme: theme,
            animated: animated)
        let tint: NSColor? = (lastHovered && isExpandable) ? PCodeToolRowHeader.hoverColor(theme) : nil
        tapButton.setHoverTint(
            tint,
            cornerRadius: PCodeToolRowHeader.hugCornerRadius,
            maskedCorners: PCodeToolRowHeader.allCorners,
            animated: animated)
    }

    @objc private func togglePressed() {
        onToggle?()
    }
}
