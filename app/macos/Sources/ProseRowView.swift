import AppKit
import CoreGraphics
import QuartzCore

// MARK: - Prose Row (TextKit 2 Markdown + Quote Copy / Turn-End Inline Action Row)

final class ProseRowView: NSView, TranscriptRowHosting {
    /// Horizontal inset of the text view in the row (quote bars of split code cards match it).
    static let textInsetX: CGFloat = 4
    static let textInsetY: CGFloat = 2

    var referenceMarkers: Set<URL> {
        textView.textContentStorage.attributedString.map { ReferenceLink.markers(in: $0) } ?? []
    }

    func showReferences(_ confirmed: Set<URL>) {
        textView.confirmedReferences = confirmed
    }

    private static let idleButtonWidth: CGFloat = 24
    private static let buttonHeight: CGFloat = 20
    private static let buttonGap: CGFloat = 2
    private static let buttonRightMargin: CGFloat = 4
    private static let minInlineGap: CGFloat = 10
    private static let quoteHeaderHeight: CGFloat = 22
    private static let quoteIdleMinWidth: CGFloat = 54
    /// Reserved horizontal room when deciding if `Copy` fits beside line 1 without colliding
    /// once it expands to `"Copied"`.
    private static let quoteCopyReservedWidth: CGFloat = 72

    let itemKind: TranscriptItem.Kind = .prose
    let textView = TextKit2BlockView()
    private(set) var imageButtons: [MarkdownImageButton] = []
    let copyButton = BlockActionButton(
        title: "",
        symbol: "doc.on.doc",
        accessibilityTitle: "Copy answer as Markdown",
        symbolPointSize: 11)
    let branchButton = BlockActionButton(
        title: "",
        symbol: "arrow.uturn.backward",
        accessibilityTitle: "Branch from here",
        symbolPointSize: 10.5)
    let forkButton = BlockActionButton(
        title: "",
        symbol: "arrow.triangle.branch",
        accessibilityTitle: "Fork into a new session",
        symbolPointSize: 10.5)
    let moreButton = BlockActionButton(
        title: "",
        symbol: "ellipsis",
        accessibilityTitle: "More actions",
        symbolPointSize: 11)
    let quoteCopyButton = BlockActionButton(
        title: "Copy",
        symbol: "doc.on.doc",
        accessibilityTitle: "Copy quote",
        symbolPointSize: 10)
    private let quoteLabel = NSTextField(labelWithString: "Quote")
    private let quoteHeaderBarLayer = CALayer()
    private var copyPayload: String?
    private var quoteCopyPayload: String?
    private var turnActions: TurnRowActions?
    private var showsCopyButton = false
    private var showsBranchButton = false
    private var showsForkButton = false
    private var showsMoreButton = false
    private var showsQuoteCopyButton = false
    /// Where the button puts the answer or quote; the document view passes its own.
    var pasteboard: NSPasteboard = .general
    private var lastTheme: TranscriptTheme?
    private var lastRowWidth: CGFloat = 0
    private var lastButtonY: CGFloat = 0
    private var isRowHovered = false
    private var isButtonHovered = false
    private var isMoreMenuOpen = false
    private weak var hoveredButton: BlockActionButton?
    private var buttonTrackingAreas: [NSTrackingArea] = []

    var primaryTextView: TextKit2BlockView? { textView }
    var selectableTextLength: Int { textView.textContentStorage.attributedString?.length ?? 0 }
    override var isFlipped: Bool { true }

    /// Alt text an image stands in for has no place on screen: a drag takes all of it or none.
    func selectionOffset(at point: CGPoint) -> Int? {
        textView.isHidden ? nil : textView.utf16Offset(at: textView.convert(point, from: self))
    }

    private var visibleAnswerButtons: [BlockActionButton] {
        var result: [BlockActionButton] = []
        if showsCopyButton { result.append(copyButton) }
        if showsBranchButton { result.append(branchButton) }
        if showsForkButton { result.append(forkButton) }
        if showsMoreButton { result.append(moreButton) }
        return result
    }

    private var answerClusterWidth: CGFloat {
        let count = visibleAnswerButtons.count
        guard count > 0 else { return 0 }
        return CGFloat(count) * Self.idleButtonWidth + CGFloat(count - 1) * Self.buttonGap
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        quoteHeaderBarLayer.isHidden = true
        quoteHeaderBarLayer.cornerRadius = 1.5
        quoteHeaderBarLayer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        quoteHeaderBarLayer.actions = ["position": NSNull(), "bounds": NSNull(), "hidden": NSNull()]
        layer?.addSublayer(quoteHeaderBarLayer)

        quoteLabel.isEditable = false
        quoteLabel.isSelectable = false
        quoteLabel.drawsBackground = false
        quoteLabel.isBezeled = false
        quoteLabel.lineBreakMode = .byTruncatingTail
        quoteLabel.isHidden = true
        addSubview(quoteLabel)

        addSubview(textView)

        copyButton.isHidden = true
        copyButton.toolTip = TurnActionTooltips.copyAnswer
        copyButton.target = self
        copyButton.action = #selector(copyMarkdownPressed)
        copyButton.layer?.cornerRadius = 5
        copyButton.onVisualStateChanged = { [weak self] in
            self?.layoutCopyButton()
            self?.applyButtonAppearance()
        }
        addSubview(copyButton)

        branchButton.isHidden = true
        branchButton.toolTip = TurnActionTooltips.branchFromHere
        branchButton.target = self
        branchButton.action = #selector(branchPressed)
        branchButton.layer?.cornerRadius = 5
        addSubview(branchButton)

        forkButton.isHidden = true
        forkButton.toolTip = TurnActionTooltips.forkSession
        forkButton.target = self
        forkButton.action = #selector(forkPressed)
        forkButton.layer?.cornerRadius = 5
        addSubview(forkButton)

        moreButton.isHidden = true
        moreButton.toolTip = TurnActionTooltips.moreActions
        moreButton.target = self
        moreButton.action = #selector(morePressed)
        moreButton.layer?.cornerRadius = 5
        addSubview(moreButton)

        quoteCopyButton.isHidden = true
        quoteCopyButton.toolTip = "Copy quote"
        quoteCopyButton.target = self
        quoteCopyButton.action = #selector(copyQuotePressed)
        quoteCopyButton.layer?.cornerRadius = 5
        quoteCopyButton.onVisualStateChanged = { [weak self] in
            self?.layoutCopyButton()
            self?.applyButtonAppearance()
        }
        addSubview(quoteCopyButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setSelectedRange(_ range: NSRange?) {
        textView.selectedRange = range
    }

    func setHovered(_ hovered: Bool) {
        guard isRowHovered != hovered else { return }
        isRowHovered = hovered
        if !hovered {
            hoveredButton = nil
            isButtonHovered = false
        }
        applyButtonAppearance()
    }

    func setButtonHovered(_ hovered: Bool) {
        guard isButtonHovered != hovered else { return }
        isButtonHovered = hovered
        if !hovered {
            hoveredButton = nil
        }
        applyButtonAppearance()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        clearButtonTrackingAreas()
        let tracked: [BlockActionButton] = showsQuoteCopyButton
            ? [quoteCopyButton]
            : visibleAnswerButtons
        for button in tracked where !button.isHidden && !button.frame.isEmpty {
            let area = NSTrackingArea(
                rect: button.frame,
                options: [.activeInKeyWindow, .mouseEnteredAndExited],
                owner: self,
                userInfo: ["button": button])
            addTrackingArea(area)
            buttonTrackingAreas.append(area)
        }
    }

    private func clearButtonTrackingAreas() {
        for area in buttonTrackingAreas {
            removeTrackingArea(area)
        }
        buttonTrackingAreas.removeAll(keepingCapacity: true)
    }

    override func mouseEntered(with event: NSEvent) {
        if let btn = event.trackingArea?.userInfo?["button"] as? BlockActionButton {
            hoveredButton = btn
        }
        isButtonHovered = true
        applyButtonAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        if let btn = event.trackingArea?.userInfo?["button"] as? BlockActionButton,
           hoveredButton === btn
        {
            hoveredButton = nil
        }
        isButtonHovered = (hoveredButton != nil)
        applyButtonAppearance()
    }

    func resetForTranscriptReuse() {
        isRowHovered = false
        isButtonHovered = false
        isMoreMenuOpen = false
        hoveredButton = nil
        showsCopyButton = false
        showsBranchButton = false
        showsForkButton = false
        showsMoreButton = false
        showsQuoteCopyButton = false
        imageButtons.forEach { $0.removeFromSuperview() }
        imageButtons.removeAll()
        copyPayload = nil
        quoteCopyPayload = nil
        turnActions = nil
        copyButton.isHidden = true
        copyButton.frame = .zero
        copyButton.cancelCopiedFlash()
        branchButton.isHidden = true
        branchButton.frame = .zero
        forkButton.isHidden = true
        forkButton.frame = .zero
        moreButton.isHidden = true
        moreButton.frame = .zero
        quoteCopyButton.isHidden = true
        quoteCopyButton.frame = .zero
        quoteCopyButton.cancelCopiedFlash()
        quoteLabel.isHidden = true
        quoteHeaderBarLayer.isHidden = true
        clearButtonTrackingAreas()
        setSelectedRange(nil)
        setCurtainRevealProgress(nil)
        textView.inkSweepFrontier = nil
        layer?.removeAllAnimations()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyButtonAppearance()
        applyQuoteHeaderBarColor()
    }

    func configure(
        attributedText: NSAttributedString,
        copyMarkdown: String?,
        showCopyButton: Bool,
        quoteCopyText: String? = nil,
        width: CGFloat,
        theme: TranscriptTheme,
        selectedRange: NSRange?,
        turnActions: TurnRowActions? = nil,
        images: [MarkdownImage.Preview] = [],
        imageMaxWidth: CGFloat? = nil,
        showsImages: Bool = true,
        onToggleImage: ((Int) -> Void)? = nil
    ) -> CGFloat {
        let insets = NSEdgeInsets(
            top: Self.textInsetY, left: Self.textInsetX, bottom: Self.textInsetY, right: Self.textInsetX)
        let textWidth = max(1, width - insets.left - insets.right)
        let fullTextHeight = textView.configure(attributedText: attributedText, width: textWidth)
        textView.selectedRange = selectedRange

        // Alt text stands in for an image; it isn't a caption to print above one. It stays in
        // the row's text either way, so copying and searching the answer still find it.
        let hidesText = quoteCopyText?.isEmpty != false
            && MarkdownImage.replacesText(attributedText, with: images)
        textView.isHidden = hidesText
        let textHeight = hidesText ? 0 : fullTextHeight
        if showsImages {
            // One grown in place is still the same picture, and may be playing. So is one that
            // has another written after it.
            let kept = zip(imageButtons, images).prefix { $0.preview.isSameMedia(as: $1) }.count
            imageButtons[kept...].forEach { $0.removeFromSuperview() }
            let added = images[kept...].map { MarkdownImageButton(preview: $0) }
            imageButtons = imageButtons[..<kept] + added
            added.forEach { addSubview($0) }
            for (index, button) in imageButtons.enumerated() {
                button.columnWidth = textWidth
                button.expandedColumnWidth = imageMaxWidth
                button.update(images[index])
                button.onToggleExpanded = onToggleImage.map { toggle in { toggle(index) } }
            }
        }
        /// Put the images under text ending at `textBottom` and return where they end.
        func placeImages(below textBottom: CGFloat) -> CGFloat {
            var y = textBottom
            for (index, image) in images.enumerated() {
                if index > 0 || !hidesText { y += MarkdownImage.gap }
                let size = image.size(fitting: textWidth)
                if showsImages {
                    imageButtons[index].frame = CGRect(origin: CGPoint(x: insets.left, y: y), size: size)
                }
                y += size.height
            }
            return y
        }

        copyPayload = copyMarkdown
        quoteCopyPayload = quoteCopyText
        self.turnActions = turnActions
        lastTheme = theme
        lastRowWidth = width

        let shouldShowQuote = (quoteCopyText?.isEmpty == false)
        let shouldShowAnswer = !shouldShowQuote && showCopyButton && (copyMarkdown?.isEmpty == false)
        let shouldShowBranch = shouldShowAnswer
            && turnActions?.onBranchFromHere != nil
            && turnActions?.isActiveHead == false
        let shouldShowFork = shouldShowAnswer && turnActions?.onForkSession != nil
        let shouldShowMore = shouldShowAnswer && turnActions?.onBuildMoreMenu != nil

        let modeChanged = (showsQuoteCopyButton != shouldShowQuote)
            || (showsCopyButton != shouldShowAnswer)
            || (showsBranchButton != shouldShowBranch)
            || (showsForkButton != shouldShowFork)
            || (showsMoreButton != shouldShowMore)
        if modeChanged {
            isButtonHovered = false
            hoveredButton = nil
        }
        if !shouldShowQuote {
            quoteCopyButton.cancelCopiedFlash()
        }
        if !shouldShowAnswer {
            copyButton.cancelCopiedFlash()
        }
        showsQuoteCopyButton = shouldShowQuote
        showsCopyButton = shouldShowAnswer
        showsBranchButton = shouldShowBranch
        showsForkButton = shouldShowFork
        showsMoreButton = shouldShowMore

        quoteCopyButton.isHidden = !shouldShowQuote
        copyButton.isHidden = !shouldShowAnswer
        branchButton.isHidden = !shouldShowBranch
        forkButton.isHidden = !shouldShowFork
        moreButton.isHidden = !shouldShowMore

        let isBusy = turnActions?.isBusy ?? false
        branchButton.isEnabled = shouldShowBranch && !isBusy
        branchButton.toolTip = isBusy ? TurnActionTooltips.busyBranch : TurnActionTooltips.branchFromHere

        if shouldShowQuote {
            copyButton.frame = .zero
            branchButton.frame = .zero
            forkButton.frame = .zero
            moreButton.frame = .zero
            let firstLine = textView.firstLineFrame
            let firstLineMaxXInRow = insets.left + firstLine.maxX
            let fitsOnFirstLine = !firstLine.isEmpty
                && (firstLineMaxXInRow + Self.minInlineGap + Self.quoteCopyReservedWidth <= width - Self.buttonRightMargin)

            let topExtra: CGFloat
            if fitsOnFirstLine {
                topExtra = 0
                quoteLabel.isHidden = true
                quoteHeaderBarLayer.isHidden = true
                textView.frame = CGRect(x: insets.left, y: insets.top, width: textWidth, height: textHeight)
                lastButtonY = max(0, insets.top + firstLine.midY - Self.buttonHeight * 0.5)
            } else {
                topExtra = Self.quoteHeaderHeight
                textView.frame = CGRect(x: insets.left, y: insets.top + topExtra, width: textWidth, height: textHeight)
                quoteLabel.isHidden = false
                quoteLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
                quoteLabel.textColor = theme.secondaryForeground.withAlphaComponent(0.70)
                quoteLabel.sizeToFit()
                let labelX = firstLine.isEmpty
                    ? (insets.left + MarkdownIndent.quoteStep + MarkdownIndent.quotePadding)
                    : (insets.left + firstLine.minX)
                let maxLabelWidth = max(0, width - labelX - Self.quoteCopyReservedWidth - Self.buttonRightMargin - 8)
                quoteLabel.frame = CGRect(
                    x: labelX,
                    y: insets.top + floor((topExtra - quoteLabel.frame.height) * 0.5),
                    width: min(quoteLabel.frame.width, maxLabelWidth),
                    height: quoteLabel.frame.height)
                quoteHeaderBarLayer.isHidden = false
                quoteHeaderBarLayer.frame = CGRect(x: insets.left, y: insets.top, width: 3, height: topExtra)
                applyQuoteHeaderBarColor()
                lastButtonY = insets.top + floor((topExtra - Self.buttonHeight) * 0.5)
            }

            applyButtonAppearance()
            layoutCopyButton()
            return placeImages(below: insets.top + topExtra + textHeight) + insets.bottom
        }

        quoteCopyButton.frame = .zero
        quoteLabel.isHidden = true
        quoteHeaderBarLayer.isHidden = true
        textView.frame = CGRect(x: insets.left, y: insets.top, width: textWidth, height: textHeight)

        let contentBottom = placeImages(below: insets.top + textHeight)
        guard shouldShowAnswer else {
            copyButton.frame = .zero
            branchButton.frame = .zero
            forkButton.frame = .zero
            moreButton.frame = .zero
            clearButtonTrackingAreas()
            return contentBottom + insets.bottom
        }

        let lastLine = textView.lastLineFrame
        let lastLineMaxXInRow = insets.left + lastLine.maxX
        let fitsOnLastLine = images.isEmpty && !lastLine.isEmpty
            && (lastLineMaxXInRow + Self.minInlineGap + answerClusterWidth <= width - Self.buttonRightMargin)

        let extraHeight: CGFloat
        if fitsOnLastLine {
            lastButtonY = max(0, insets.top + lastLine.midY - Self.buttonHeight * 0.5)
            extraHeight = 0
        } else {
            lastButtonY = contentBottom + 2
            extraHeight = Self.buttonHeight + 2
        }

        applyButtonAppearance()
        layoutCopyButton()
        return contentBottom + insets.bottom + extraHeight
    }

    private func layoutCopyButton() {
        if showsQuoteCopyButton {
            let btnW = max(Self.quoteIdleMinWidth, ceil(quoteCopyButton.fittingSize.width) + 10)
            let btnX = max(4, lastRowWidth - btnW - Self.buttonRightMargin)
            let nextFrame = CGRect(x: btnX, y: lastButtonY, width: btnW, height: Self.buttonHeight)
            if quoteCopyButton.frame != nextFrame || buttonTrackingAreas.isEmpty {
                quoteCopyButton.frame = nextFrame
                updateTrackingAreas()
            }
            return
        }
        guard showsCopyButton else { return }
        let buttons = visibleAnswerButtons
        var cursorX = max(4, lastRowWidth - answerClusterWidth - Self.buttonRightMargin)
        var changed = buttonTrackingAreas.count != buttons.count
        for (idx, button) in buttons.enumerated() {
            if idx > 0 { cursorX += Self.buttonGap }
            let nextFrame = CGRect(x: cursorX, y: lastButtonY, width: Self.idleButtonWidth, height: Self.buttonHeight)
            if button.frame != nextFrame {
                button.frame = nextFrame
                changed = true
            }
            cursorX += Self.idleButtonWidth
        }
        if !showsBranchButton { branchButton.frame = .zero }
        if !showsForkButton { forkButton.frame = .zero }
        if !showsMoreButton { moreButton.frame = .zero }
        if changed {
            updateTrackingAreas()
        }
    }

    private func applyQuoteHeaderBarColor() {
        guard !quoteHeaderBarLayer.isHidden else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let text = textView.textContentStorage.attributedString
            let callout = (text?.length ?? 0) > 0
                ? text?.attribute(.pcodeCalloutColor, at: 0, effectiveRange: nil) as? NSColor : nil
            quoteHeaderBarLayer.backgroundColor = MarkdownCallout.barColor(callout, level: 0).cgColor
        }
    }

    private func applyButtonAppearance() {
        guard let theme = lastTheme else { return }
        if showsQuoteCopyButton {
            let active = isButtonHovered || quoteCopyButton.isFlashingCopied
            effectiveAppearance.performAsCurrentDrawingAppearance {
                let bg: NSColor = isButtonHovered
                    ? theme.foreground.withAlphaComponent(theme.isDark ? 0.08 : 0.06)
                    : .clear
                quoteCopyButton.applyTheme(foreground: theme.secondaryForeground, background: bg)
            }
            quoteCopyButton.alphaValue = active ? 1.0 : 0.65
            return
        }
        guard showsCopyButton else { return }
        let hoverFill = theme.foreground.withAlphaComponent(theme.isDark ? 0.08 : 0.06)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            for button in visibleAnswerButtons {
                let isDirectlyHovered = (hoveredButton === button)
                    || (hoveredButton == nil && isButtonHovered && button === copyButton)
                let isFlashing = (button === copyButton && copyButton.isFlashingCopied)
                let isMenuActive = (button === moreButton && isMoreMenuOpen)
                let bg: NSColor = ((isDirectlyHovered || isMenuActive) && button.isEnabled) ? hoverFill : .clear
                button.applyTheme(foreground: theme.secondaryForeground, background: bg)

                if !button.isEnabled {
                    button.alphaValue = isRowHovered || isButtonHovered ? 0.30 : 0.22
                } else if isDirectlyHovered || isFlashing || isMenuActive {
                    button.alphaValue = 1.0
                } else if isButtonHovered || isMoreMenuOpen {
                    button.alphaValue = AnswerActionsRowView.buttonHoveredAlpha
                } else if isRowHovered {
                    button.alphaValue = AnswerActionsRowView.rowHoveredAlpha
                } else {
                    button.alphaValue = AnswerActionsRowView.idleButtonAlpha
                }
            }
        }
    }

    @objc private func copyMarkdownPressed() {
        guard let copyPayload, !copyPayload.isEmpty else { return }
        pasteboard.clearContents()
        pasteboard.setString(copyPayload, forType: .string)
        copyButton.flashCopied()
    }

    @objc private func forkPressed() { turnActions?.onForkSession?() }

    @objc private func branchPressed() {
        guard branchButton.isEnabled else { return }
        turnActions?.onBranchFromHere?()
    }

    @objc private func morePressed() {
        guard let menu = turnActions?.onBuildMoreMenu?() else { return }
        isMoreMenuOpen = true
        applyButtonAppearance()
        defer {
            isMoreMenuOpen = false
            syncHoverAfterModalMenu()
            applyButtonAppearance()
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: moreButton.bounds.maxY + 4), in: moreButton)
    }

    private func syncHoverAfterModalMenu() {
        guard let window else {
            isRowHovered = false
            isButtonHovered = false
            hoveredButton = nil
            return
        }
        let localPt = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        isRowHovered = bounds.contains(localPt)
        hoveredButton = visibleAnswerButtons.first { $0.frame.contains(localPt) }
        isButtonHovered = (hoveredButton != nil)
    }

    @objc private func copyQuotePressed() {
        guard let quoteCopyPayload, !quoteCopyPayload.isEmpty else { return }
        pasteboard.clearContents()
        pasteboard.setString(quoteCopyPayload, forType: .string)
        quoteCopyButton.flashCopied()
    }
}

// MARK: - Answer Actions Footer Row

final class AnswerActionsRowView: NSView, TranscriptRowHosting {
    static let rowHeight: CGFloat = 22
    /// Turn actions (here and inline on the prose row) at rest: quiet beside the answer
    /// but findable, since over the secondary colour a lower alpha reads as a ghost.
    /// Hovering the row, then a button, brings them up.
    static let idleButtonAlpha: CGFloat = 0.55
    static let rowHoveredAlpha: CGFloat = 0.78
    static let buttonHoveredAlpha: CGFloat = 0.85
    private static let idleButtonWidth: CGFloat = 24
    private static let buttonHeight: CGFloat = 20
    private static let buttonGap: CGFloat = 2

    let itemKind: TranscriptItem.Kind = .answerActions
    let copyButton = BlockActionButton(
        title: "",
        symbol: "doc.on.doc",
        accessibilityTitle: "Copy answer as Markdown",
        symbolPointSize: 11)
    let branchButton = BlockActionButton(
        title: "",
        symbol: "arrow.uturn.backward",
        accessibilityTitle: "Branch from here",
        symbolPointSize: 10.5)
    let forkButton = BlockActionButton(
        title: "",
        symbol: "arrow.triangle.branch",
        accessibilityTitle: "Fork into a new session",
        symbolPointSize: 10.5)
    let moreButton = BlockActionButton(
        title: "",
        symbol: "ellipsis",
        accessibilityTitle: "More actions",
        symbolPointSize: 11)
    private var copyPayload: String = ""
    private var turnActions: TurnRowActions?
    private var showsBranchButton = false
    private var showsForkButton = false
    private var showsMoreButton = false
    /// Where the button puts the answer; the document view passes its own.
    var pasteboard: NSPasteboard = .general
    private var lastTheme: TranscriptTheme?
    private var lastRowWidth: CGFloat = 0
    private var isRowHovered = false
    private var isButtonHovered = false
    private var isMoreMenuOpen = false
    private weak var hoveredButton: BlockActionButton?
    private var buttonTrackingAreas: [NSTrackingArea] = []

    var primaryTextView: TextKit2BlockView? { nil }
    var selectableTextLength: Int { 0 }
    override var isFlipped: Bool { true }

    private var visibleButtons: [BlockActionButton] {
        var result: [BlockActionButton] = [copyButton]
        if showsBranchButton { result.append(branchButton) }
        if showsForkButton { result.append(forkButton) }
        if showsMoreButton { result.append(moreButton) }
        return result
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        copyButton.toolTip = TurnActionTooltips.copyAnswer
        copyButton.target = self
        copyButton.action = #selector(copyMarkdownPressed)
        copyButton.layer?.cornerRadius = 5
        copyButton.onVisualStateChanged = { [weak self] in
            self?.layoutCopyButton()
            self?.applyButtonAppearance()
        }
        addSubview(copyButton)

        branchButton.isHidden = true
        branchButton.toolTip = TurnActionTooltips.branchFromHere
        branchButton.target = self
        branchButton.action = #selector(branchPressed)
        branchButton.layer?.cornerRadius = 5
        addSubview(branchButton)

        forkButton.isHidden = true
        forkButton.toolTip = TurnActionTooltips.forkSession
        forkButton.target = self
        forkButton.action = #selector(forkPressed)
        forkButton.layer?.cornerRadius = 5
        addSubview(forkButton)

        moreButton.isHidden = true
        moreButton.toolTip = TurnActionTooltips.moreActions
        moreButton.target = self
        moreButton.action = #selector(morePressed)
        moreButton.layer?.cornerRadius = 5
        addSubview(moreButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setSelectedRange(_ range: NSRange?) {}

    func setHovered(_ hovered: Bool) {
        guard isRowHovered != hovered else { return }
        isRowHovered = hovered
        if !hovered {
            hoveredButton = nil
            isButtonHovered = false
        }
        applyButtonAppearance()
    }

    func setButtonHovered(_ hovered: Bool) {
        guard isButtonHovered != hovered else { return }
        isButtonHovered = hovered
        if !hovered {
            hoveredButton = nil
        }
        applyButtonAppearance()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        clearButtonTrackingAreas()
        for button in visibleButtons where !button.isHidden && !button.frame.isEmpty {
            let area = NSTrackingArea(
                rect: button.frame,
                options: [.activeInKeyWindow, .mouseEnteredAndExited],
                owner: self,
                userInfo: ["button": button])
            addTrackingArea(area)
            buttonTrackingAreas.append(area)
        }
    }

    private func clearButtonTrackingAreas() {
        for area in buttonTrackingAreas {
            removeTrackingArea(area)
        }
        buttonTrackingAreas.removeAll(keepingCapacity: true)
    }

    override func mouseEntered(with event: NSEvent) {
        if let btn = event.trackingArea?.userInfo?["button"] as? BlockActionButton {
            hoveredButton = btn
        }
        isButtonHovered = true
        applyButtonAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        if let btn = event.trackingArea?.userInfo?["button"] as? BlockActionButton,
           hoveredButton === btn
        {
            hoveredButton = nil
        }
        isButtonHovered = (hoveredButton != nil)
        applyButtonAppearance()
    }

    func resetForTranscriptReuse() {
        isRowHovered = false
        isButtonHovered = false
        isMoreMenuOpen = false
        hoveredButton = nil
        showsBranchButton = false
        showsForkButton = false
        showsMoreButton = false
        turnActions = nil
        branchButton.isHidden = true
        branchButton.frame = .zero
        forkButton.isHidden = true
        forkButton.frame = .zero
        moreButton.isHidden = true
        moreButton.frame = .zero
        clearButtonTrackingAreas()
        setCurtainRevealProgress(nil)
        layer?.removeAllAnimations()
        copyPayload = ""
        copyButton.cancelCopiedFlash()
        applyButtonAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyButtonAppearance()
    }

    func configure(
        copyMarkdown: String,
        width: CGFloat,
        theme: TranscriptTheme,
        turnActions: TurnRowActions? = nil
    ) -> CGFloat {
        copyPayload = copyMarkdown
        self.turnActions = turnActions
        lastTheme = theme
        lastRowWidth = width

        showsBranchButton = turnActions?.onBranchFromHere != nil && turnActions?.isActiveHead == false
        showsMoreButton = turnActions?.onBuildMoreMenu != nil
        showsForkButton = turnActions?.onForkSession != nil
        branchButton.isHidden = !showsBranchButton
        forkButton.isHidden = !showsForkButton
        moreButton.isHidden = !showsMoreButton

        let isBusy = turnActions?.isBusy ?? false
        branchButton.isEnabled = showsBranchButton && !isBusy
        branchButton.toolTip = isBusy ? TurnActionTooltips.busyBranch : TurnActionTooltips.branchFromHere

        applyButtonAppearance()
        layoutCopyButton()
        return Self.rowHeight
    }

    private func layoutCopyButton() {
        let buttons = visibleButtons
        let totalW = CGFloat(buttons.count) * Self.idleButtonWidth
            + CGFloat(max(0, buttons.count - 1)) * Self.buttonGap
        var cursorX = max(2, lastRowWidth - totalW - 4)
        var changed = buttonTrackingAreas.count != buttons.count
        for (idx, button) in buttons.enumerated() {
            if idx > 0 { cursorX += Self.buttonGap }
            let nextFrame = CGRect(x: cursorX, y: 1, width: Self.idleButtonWidth, height: Self.buttonHeight)
            if button.frame != nextFrame {
                button.frame = nextFrame
                changed = true
            }
            cursorX += Self.idleButtonWidth
        }
        if !showsBranchButton { branchButton.frame = .zero }
        if !showsForkButton { forkButton.frame = .zero }
        if !showsMoreButton { moreButton.frame = .zero }
        if changed {
            updateTrackingAreas()
        }
    }

    private func applyButtonAppearance() {
        guard let theme = lastTheme else { return }
        let hoverFill = theme.foreground.withAlphaComponent(theme.isDark ? 0.08 : 0.06)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            for button in visibleButtons {
                let isDirectlyHovered = (hoveredButton === button)
                    || (hoveredButton == nil && isButtonHovered && button === copyButton)
                let isFlashing = (button === copyButton && copyButton.isFlashingCopied)
                let isMenuActive = (button === moreButton && isMoreMenuOpen)
                let bg: NSColor = ((isDirectlyHovered || isMenuActive) && button.isEnabled) ? hoverFill : .clear
                button.applyTheme(foreground: theme.secondaryForeground, background: bg)

                if !button.isEnabled {
                    button.alphaValue = isRowHovered || isButtonHovered ? 0.30 : 0.22
                } else if isDirectlyHovered || isFlashing || isMenuActive {
                    button.alphaValue = 1.0
                } else if isButtonHovered || isMoreMenuOpen {
                    button.alphaValue = AnswerActionsRowView.buttonHoveredAlpha
                } else if isRowHovered {
                    button.alphaValue = AnswerActionsRowView.rowHoveredAlpha
                } else {
                    button.alphaValue = AnswerActionsRowView.idleButtonAlpha
                }
            }
        }
    }

    @objc private func copyMarkdownPressed() {
        guard !copyPayload.isEmpty else { return }
        pasteboard.clearContents()
        pasteboard.setString(copyPayload, forType: .string)
        copyButton.flashCopied()
    }

    @objc private func forkPressed() { turnActions?.onForkSession?() }

    @objc private func branchPressed() {
        guard branchButton.isEnabled else { return }
        turnActions?.onBranchFromHere?()
    }

    @objc private func morePressed() {
        guard let menu = turnActions?.onBuildMoreMenu?() else { return }
        isMoreMenuOpen = true
        applyButtonAppearance()
        defer {
            isMoreMenuOpen = false
            syncHoverAfterModalMenu()
            applyButtonAppearance()
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: moreButton.bounds.maxY + 4), in: moreButton)
    }

    private func syncHoverAfterModalMenu() {
        guard let window else {
            isRowHovered = false
            isButtonHovered = false
            hoveredButton = nil
            return
        }
        let localPt = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        isRowHovered = bounds.contains(localPt)
        hoveredButton = visibleButtons.first { $0.frame.contains(localPt) }
        isButtonHovered = (hoveredButton != nil)
    }
}
