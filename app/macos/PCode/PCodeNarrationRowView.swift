import AppKit

/// A demoted assistant message (`.narration`): the message's opening text, dimmed like
/// thinking and clamped to two lines, with a chevron to expand it in place. Once expanded, the
/// same row becomes a small "Show less" header above the message's own rows.
final class PCodeNarrationRowView: NSView, PCodeTranscriptRowHosting {
    /// Same scale and muted colours as `PCodeThinkingCardView`, the transcript's other quiet text.
    static let bodyScale: CGFloat = PCodeThinkingCardView.bodyScale
    static let headerScale: CGFloat = 0.8
    static let maxCollapsedLines = 2
    static let verticalPadding: CGFloat = 2
    /// Matches `PCodeProseRowView`'s left inset so the note lines up with the answer.
    private static let leadingInset: CGFloat = 4
    /// Room kept clear at the trailing edge for the chevron, so it never covers text.
    private static let chevronGutter: CGFloat = 22
    private static let chevronSize: CGFloat = 16
    /// Width of the fade standing in for an ellipsis at the end of the last visible line.
    private static let fadeWidth: CGFloat = 56

    let itemKind: PCodeTranscriptItem.Kind = .narration
    let textView = PCodeTextKit2BlockView()
    private let headerLabel = NSTextField(labelWithString: "Show less")
    private let chevronContainer = NSView()
    private let chevronView = NSImageView()
    private let tapButton = PCodeDisclosureHeaderButton()
    private var onToggle: (() -> Void)?
    private var lastTheme: PCodeTranscriptTheme?
    private var lastHovered = false
    private var lastIsExpanded = false
    private var hasConfigured = false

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

        chevronContainer.wantsLayer = true
        chevronView.imageScaling = .scaleProportionallyDown
        chevronView.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold))
        chevronContainer.addSubview(chevronView)
        addSubview(chevronContainer)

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
        chevronContainer.layer?.removeAllAnimations()
        chevronContainer.layer?.transform = CATransform3DIdentity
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
        let expansionChanged = hasConfigured && lastIsExpanded != payload.isExpanded
        self.onToggle = onToggle
        lastTheme = theme
        lastIsExpanded = payload.isExpanded
        hasConfigured = true

        let inset = Self.leadingInset
        let top = Self.verticalPadding
        let chevSize = Self.chevronSize
        let totalHeight: CGFloat
        let chevronOrigin: CGPoint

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
            let labelX = inset + chevSize + 2
            headerLabel.frame = CGRect(
                x: labelX,
                y: floor((totalHeight - headerLabel.frame.height) * 0.5),
                width: min(headerLabel.frame.width, max(1, width - labelX)),
                height: headerLabel.frame.height)
            chevronOrigin = CGPoint(x: inset, y: floor((totalHeight - chevSize) * 0.5))
            tapButton.frame = CGRect(x: 0, y: 0, width: min(width, headerLabel.frame.maxX + 8), height: totalHeight)
            tapButton.toolTip = "Collapse this note"
        } else {
            headerLabel.isHidden = true
            textView.isHidden = false
            let textWidth = max(1, width - inset - Self.chevronGutter)
            let fullHeight = textView.configure(attributedText: attributedText, width: textWidth)
            let (lines, hasMoreLines) = textView.lineFrames(limit: Self.maxCollapsedLines)
            isClamped = hasMoreLines
            isExpandable = hasMoreLines || payload.hasMore
            let visibleHeight = (hasMoreLines ? lines.last?.maxY : nil) ?? fullHeight
            textView.selectedRange = selectedRange
            textView.frame = CGRect(x: inset, y: top, width: textWidth, height: ceil(visibleHeight))
            totalHeight = ceil(visibleHeight) + top * 2
            applyFadeMask(lastLine: hasMoreLines ? lines.last : nil)
            let anchorLine = lines.last ?? CGRect(x: 0, y: 0, width: textWidth, height: visibleHeight)
            chevronOrigin = CGPoint(
                x: inset + textWidth + 4,
                y: top + floor(anchorLine.midY - chevSize * 0.5))
            tapButton.frame = CGRect(x: 0, y: 0, width: width, height: totalHeight)
            tapButton.toolTip = "Show the whole note"
        }

        tapButton.isHidden = !isExpandable
        tapButton.setAccessibilityLabel(tapButton.toolTip)
        chevronContainer.isHidden = !isExpandable
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        chevronContainer.frame = CGRect(origin: chevronOrigin, size: CGSize(width: chevSize, height: chevSize))
        chevronView.frame = chevronContainer.bounds
        CATransaction.commit()
        updateChevronRotation(isExpanded: payload.isExpanded, animated: expansionChanged)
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

    private func updateChevronRotation(isExpanded: Bool, animated: Bool) {
        guard let chevLayer = chevronContainer.layer else { return }
        let targetAngle: CGFloat = isExpanded ? (.pi / 2) : 0
        let oldFrame = chevLayer.frame
        if chevLayer.anchorPoint != CGPoint(x: 0.5, y: 0.5) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            chevLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            chevLayer.frame = oldFrame
            CATransaction.commit()
        }
        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && window != nil {
            let anim = CABasicAnimation(keyPath: "transform.rotation.z")
            anim.fromValue = isExpanded ? 0 : (CGFloat.pi / 2)
            anim.toValue = targetAngle
            anim.duration = PCodeMotion.scaled(PCodeMotion.chevronDuration)
            anim.timingFunction = PCodeMotion.easeOutCubic
            chevLayer.add(anim, forKey: "pcode.narration.chevron")
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        chevLayer.transform = CATransform3DMakeRotation(targetAngle, 0, 0, 1)
        CATransaction.commit()
    }

    private func applyColors(animated: Bool) {
        guard let theme = lastTheme else { return }
        chevronView.contentTintColor = theme.secondaryForeground.withAlphaComponent(lastHovered ? 0.95 : 0.7)
        let tint: NSColor? = (lastHovered && isExpandable)
            ? theme.foreground.withAlphaComponent(theme.isDark ? 0.05 : 0.04)
            : nil
        tapButton.setHoverTint(tint, cornerRadius: 5, maskedCorners: PCodeToolStackPosition.standalone.maskedCorners, animated: animated)
    }

    @objc private func togglePressed() {
        onToggle?()
    }
}
