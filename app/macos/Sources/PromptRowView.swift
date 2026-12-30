import AppKit
import CoreGraphics
import QuartzCore

// MARK: - Turn Row Action Payloads

/// Callbacks and state for turn-level hover actions on prompt rows and assistant answers.
struct TurnRowActions {
    let turnID: String
    let promptText: String
    let isActiveHead: Bool
    let isBusy: Bool
    /// Loads the prompt into the composer. Works mid-turn: nothing changes until it is sent.
    let onEdit: (() -> Void)?
    let onBranchFromHere: (() -> Void)?
    var onForkSession: (() -> Void)?
    let onBuildMoreMenu: (() -> NSMenu?)?
    /// Its prompt is in the composer, being changed.
    var isBeingEdited = false
}

/// Sibling-branch switcher state and navigation callback for a branched user prompt row.
struct PromptSiblingActions {
    let info: TurnSiblingInfo
    let isBusy: Bool
    let onSelectTarget: (String) -> Void
}

enum TurnActionTooltips {
    static let busyBranch = "Wait for or cancel the current turn before branching"
    static let busySwitch = "Wait for or cancel the current turn before switching branches"
    static let edit = "Edit prompt"
    static let copyPrompt = "Copy prompt"
    static let copyAnswer = "Copy answer as Markdown"
    static let branchFromHere = "Branch from here (continue after this answer)"
    static let forkSession = "Fork into a new session from here"
    static let moreActions = "More actions"
}

// MARK: - Prompt Row

final class PromptRowView: NSView, TranscriptRowHosting {
    private static let actionButtonWidth: CGFloat = 24
    private static let actionButtonHeight: CGFloat = 20
    private static let actionButtonGap: CGFloat = 2
    /// Over the buttons' own `0.78`, so they come out at an answer's `idleButtonAlpha`.
    private static let restingBarAlpha: CGFloat = 0.7
    private static let actionPillInsetX: CGFloat = 3
    private static let actionPillInsetY: CGFloat = 2
    static let siblingBarGap: CGFloat = 4
    static let siblingBarHeight: CGFloat = 20
    // The pill's shape, shared with the pending prompt that lands as one.
    static let pillPadX: CGFloat = 18
    static let pillPadY: CGFloat = 10
    static let pillCornerRadius: CGFloat = 18

    static func maxPillWidth(rowWidth: CGFloat) -> CGFloat {
        min(rowWidth, max(200, floor(rowWidth * 0.75)))
    }

    let itemKind: TranscriptItem.Kind = .prompt
    let promptLabelView = NSTextField(labelWithString: "")
    let quoteStack = PromptQuoteStack()
    let answerStack = PromptAnswerStack()
    let textView = TextKit2BlockView()
    let imageGrid = ThumbnailGrid()
    let lineCards = LineCardStack()
    private let surfaceLayer = CALayer()
    let topDivider = CALayer()
    let bottomDivider = CALayer()
    private let accentBar = NSView()
    let eventDisclosure = NSButton(title: "", target: nil, action: nil)
    let eventAction = NSButton(title: "", target: nil, action: nil)
    private let eventIcon = NSImageView()
    private var eventTint: NSColor?
    /// A worker exchange on one line: a click anywhere on it opens the worker's thread.
    private(set) var isThreadLink = false
    let threadLabel = NSTextField(labelWithString: "")
    private let threadHint = NSTextField(labelWithString: "")
    private var threadTitleLength = 0
    private var toggleEvent: (() -> Void)?
    private var openEvent: (() -> Void)?

    @objc private func discloseEvent() { isThreadLink ? openEvent?() : toggleEvent?() }
    @objc private func visitEvent() { openEvent?() }

    // Hover action bar (`Edit`, `Copy`, `⋯`)
    private let actionBarView = FlippedContainerView()
    let editButton = BlockActionButton(
        title: "",
        symbol: "square.and.pencil",
        accessibilityTitle: "Edit prompt",
        symbolPointSize: 11)
    let copyButton = BlockActionButton(
        title: "",
        symbol: "doc.on.doc",
        accessibilityTitle: "Copy prompt",
        symbolPointSize: 11)
    let moreButton = BlockActionButton(
        title: "",
        symbol: "ellipsis",
        accessibilityTitle: "More actions",
        symbolPointSize: 11)

    // Inline sibling branch switcher (`‹ 2/3 ›`)
    private let branchSwitcherView = FlippedContainerView()
    let previousBranchButton = BlockActionButton(
        title: "",
        symbol: "chevron.left",
        accessibilityTitle: "Previous branch",
        symbolPointSize: 9.5)
    let branchCountLabel = NSTextField(labelWithString: "")
    let nextBranchButton = BlockActionButton(
        title: "",
        symbol: "chevron.right",
        accessibilityTitle: "Next branch",
        symbolPointSize: 9.5)

    /// Where `Copy` writes the prompt text; the document view passes its own.
    var pasteboard: NSPasteboard = .general

    private var lastTheme: TranscriptTheme?
    private var lastIsSide = false
    private var isRelay = false
    private var lastStyle: PromptStyle = .defaultStyle
    private var lastBandSize: CGSize = .zero
    private var lastHeaderLabelNaturalWidth: CGFloat = 0
    private var promptPayload: String = ""
    private var turnActions: TurnRowActions?
    private var siblingActions: PromptSiblingActions?
    private var isRowHovered = false
    var isBeingEdited: Bool { turnActions?.isBeingEdited == true }
    private var isMoreMenuOpen = false
    private var needsOpaqueActionBackdrop = false
    private weak var hoveredButton: BlockActionButton?
    private var buttonTrackingAreas: [NSTrackingArea] = []

    var primaryTextView: TextKit2BlockView? { textView.isHidden ? nil : textView }
    var selectableTextLength: Int { primaryTextView?.textContentStorage.attributedString?.length ?? 0 }
    var hasVisibleSurface: Bool { !surfaceLayer.isHidden && surfaceLayer.backgroundColor != nil }
    var surfaceFrame: CGRect { surfaceLayer.frame }
    var hasEditOutline: Bool { !surfaceLayer.isHidden && surfaceLayer.borderWidth == 1.5 }
    var actionBarFrame: CGRect { actionBarView.frame }
    var hasOpaqueActionBackdrop: Bool { needsOpaqueActionBackdrop }
    var isActionBarVisible: Bool { !actionBarView.isHidden && actionBarView.alphaValue > 0.5 }
    var isBranchSwitcherVisible: Bool { !branchSwitcherView.isHidden }
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.addSublayer(surfaceLayer)
        layer?.addSublayer(topDivider)
        layer?.addSublayer(bottomDivider)

        accentBar.wantsLayer = true
        accentBar.layer?.cornerRadius = 1.5
        addSubview(accentBar)

        promptLabelView.isEditable = false
        promptLabelView.isSelectable = false
        promptLabelView.drawsBackground = false
        promptLabelView.isBezeled = false
        promptLabelView.lineBreakMode = .byTruncatingTail
        promptLabelView.maximumNumberOfLines = 1
        promptLabelView.usesSingleLineMode = true
        promptLabelView.cell?.truncatesLastVisibleLine = true
        promptLabelView.isHidden = true
        addSubview(promptLabelView)

        quoteStack.isHidden = true
        addSubview(quoteStack)

        answerStack.isHidden = true
        addSubview(answerStack)

        addSubview(textView)
        addSubview(imageGrid)
        addSubview(lineCards)
        eventIcon.isHidden = true
        addSubview(eventIcon)
        for field in [threadLabel, threadHint] {
            field.isHidden = true
            field.setAccessibilityElement(false)
            field.maximumNumberOfLines = 1
            field.lineBreakMode = .byTruncatingTail
            addSubview(field)
        }
        for button in [eventDisclosure, eventAction] {
            button.isBordered = false
            button.isHidden = true
            button.target = self
            button.cell?.lineBreakMode = .byTruncatingTail
            button.alignment = .left
            button.imagePosition = .imageLeading
            addSubview(button)
        }
        eventDisclosure.action = #selector(discloseEvent)
        eventAction.action = #selector(visitEvent)

        actionBarView.wantsLayer = true
        actionBarView.layer?.cornerRadius = 6
        actionBarView.isHidden = true
        actionBarView.alphaValue = 0

        editButton.toolTip = TurnActionTooltips.edit
        editButton.target = self
        editButton.action = #selector(editPressed)
        editButton.layer?.cornerRadius = 4
        actionBarView.addSubview(editButton)

        copyButton.toolTip = TurnActionTooltips.copyPrompt
        copyButton.target = self
        copyButton.action = #selector(copyPromptPressed)
        copyButton.layer?.cornerRadius = 4
        copyButton.onVisualStateChanged = { [weak self] in
            self?.applyActionAppearance()
        }
        actionBarView.addSubview(copyButton)

        moreButton.toolTip = TurnActionTooltips.moreActions
        moreButton.target = self
        moreButton.action = #selector(morePressed)
        moreButton.layer?.cornerRadius = 4
        actionBarView.addSubview(moreButton)

        addSubview(actionBarView)

        branchSwitcherView.wantsLayer = true
        branchSwitcherView.isHidden = true

        previousBranchButton.target = self
        previousBranchButton.action = #selector(previousBranchPressed)
        previousBranchButton.layer?.cornerRadius = 4
        branchSwitcherView.addSubview(previousBranchButton)

        branchCountLabel.wantsLayer = true
        branchCountLabel.isEditable = false
        branchCountLabel.isSelectable = false
        branchCountLabel.drawsBackground = false
        branchCountLabel.isBezeled = false
        branchCountLabel.lineBreakMode = .byClipping
        branchCountLabel.alignment = .center
        branchCountLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        branchSwitcherView.addSubview(branchCountLabel)

        nextBranchButton.target = self
        nextBranchButton.action = #selector(nextBranchPressed)
        nextBranchButton.layer?.cornerRadius = 4
        branchSwitcherView.addSubview(nextBranchButton)

        addSubview(branchSwitcherView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Settle into place as a prompt that arrived at `start` (`PromptArrivals`).
    func playArrival(startedAt start: CFTimeInterval, reduceMotion: Bool = Motion.appKitReduceMotion) {
        // Grow from the side the bubble hugs. Scaling a full-width row (a band, an event card)
        // reads as a wobble.
        let anchor = CGPoint(x: lastStyle == .rightPill && !isRelay ? bounds.maxX : bounds.minX, y: bounds.maxY)
        let hugsText = lastStyle == .rightPill || lastStyle == .leftWash
        // The top of a long paste would otherwise travel much further than its bottom.
        let scale = max(Motion.promptArrivalScale, 1 - Motion.promptArrivalMaxGrowth / max(1, bounds.height))
        layer?.playPromptArrival(
            startedAt: start, anchor: anchor, scale: hugsText ? scale : 1,
            reduceMotion: reduceMotion)
    }

    func setSelectedRange(_ range: NSRange?) {
        textView.selectedRange = range
    }

    func setMarkedTerms(_ terms: SearchTerms?) {
        primaryTextView?.markedTerms = terms
        quoteStack.setMarkedTerms(terms)
        answerStack.setMarkedTerms(terms)
    }

    func linkURL(at point: CGPoint) -> URL? {
        if !answerStack.isHidden {
            let local = answerStack.convert(point, from: self)
            if answerStack.bounds.contains(local), let url = answerStack.linkURL(at: local) { return url }
        }
        guard let textView = primaryTextView else { return nil }
        return textView.linkURL(at: textView.convert(point, from: self))
    }

    func linkRect(at point: CGPoint) -> CGRect? {
        if !answerStack.isHidden {
            let local = answerStack.convert(point, from: self)
            if answerStack.bounds.contains(local), let rect = answerStack.linkRect(at: local) {
                return convert(rect, from: answerStack)
            }
        }
        guard let textView = primaryTextView else { return nil }
        return textView.linkRect(at: textView.convert(point, from: self)).map { convert($0, from: textView) }
    }

    func setHovered(_ hovered: Bool) {
        guard isRowHovered != hovered else { return }
        isRowHovered = hovered
        if !hovered {
            hoveredButton = nil
        }
        applyActionAppearance()
        if isThreadLink {
            applyLayerColors()
            updateThreadLink()
        }
    }

    func resetForTranscriptReuse() {
        isRowHovered = false
        isMoreMenuOpen = false
        hoveredButton = nil
        toggleEvent = nil
        openEvent = nil
        promptPayload = ""
        turnActions = nil
        siblingActions = nil
        promptLabelView.isHidden = true
        promptLabelView.stringValue = ""
        lastHeaderLabelNaturalWidth = 0
        quoteStack.resetForReuse()
        answerStack.resetForReuse()
        imageGrid.show([], row: "", width: 0, ask: nil)
        lineCards.cards.forEach { $0.open = nil }
        needsOpaqueActionBackdrop = false
        copyButton.cancelCopiedFlash()
        actionBarView.isHidden = true
        actionBarView.alphaValue = 0
        branchSwitcherView.isHidden = true
        clearButtonTrackingAreas()
        setSelectedRange(nil)
        setCurtainRevealProgress(nil)
        textView.inkSweepFrontier = nil
        layer?.removeAllAnimations()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        clearButtonTrackingAreas()
        let trackedButtons = visibleInteractiveButtons()
        for button in trackedButtons {
            let rectInSelf = convert(button.bounds, from: button)
            guard !rectInSelf.isEmpty else { continue }
            let area = NSTrackingArea(
                rect: rectInSelf,
                options: [.activeInKeyWindow, .mouseEnteredAndExited],
                owner: self,
                userInfo: ["button": button])
            addTrackingArea(area)
            buttonTrackingAreas.append(area)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        if let btn = event.trackingArea?.userInfo?["button"] as? BlockActionButton {
            hoveredButton = btn
            applyActionAppearance()
        }
    }

    override func mouseExited(with event: NSEvent) {
        if let btn = event.trackingArea?.userInfo?["button"] as? BlockActionButton,
           hoveredButton === btn
        {
            hoveredButton = nil
            applyActionAppearance()
        }
    }

    private func clearButtonTrackingAreas() {
        for area in buttonTrackingAreas {
            removeTrackingArea(area)
        }
        buttonTrackingAreas.removeAll(keepingCapacity: true)
    }

    private func visibleInteractiveButtons() -> [BlockActionButton] {
        var result: [BlockActionButton] = []
        if !actionBarView.isHidden {
            if !editButton.isHidden { result.append(editButton) }
            if !copyButton.isHidden { result.append(copyButton) }
            if !moreButton.isHidden { result.append(moreButton) }
        }
        if !branchSwitcherView.isHidden {
            result.append(previousBranchButton)
            result.append(nextBranchButton)
        }
        return result
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyLayerColors()
        applyActionAppearance()
        answerStack.applyColors()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if !answerStack.isHidden { answerStack.updateDividerBackingScale() }
        if lastStyle == .rightPill { applyLayerColors() }
        guard lastStyle == .band, lastBandSize.width > 0, lastBandSize.height > 0 else { return }
        let scale = max(1.0, DisplayScale.of(self))
        let hairline = 1.0 / scale
        let bottomY = max(0, ((lastBandSize.height - hairline) * scale).rounded(.down) / scale)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        topDivider.frame = CGRect(x: 0, y: 0, width: lastBandSize.width, height: hairline)
        bottomDivider.frame = CGRect(x: 0, y: bottomY, width: lastBandSize.width, height: hairline)
        CATransaction.commit()
    }

    /// `NSAttributedString.boundingRect` ignores negative `tailIndent` (such as code block
    /// right padding) and strips any shared leading indent when every paragraph is indented,
    /// so shrink-wrapped prompt styles add both back before clamping.
    private static func horizontalIndentPadding(in attributedText: NSAttributedString) -> CGFloat {
        guard attributedText.length > 0 else { return 0 }
        var minHead: CGFloat = .greatestFiniteMagnitude
        var maxTail: CGFloat = 0
        var sawParagraph = false
        attributedText.enumerateAttribute(
            .paragraphStyle,
            in: NSRange(location: 0, length: attributedText.length),
            options: []
        ) { value, _, _ in
            sawParagraph = true
            let style = value as? NSParagraphStyle
            let head = min(style?.firstLineHeadIndent ?? 0, style?.headIndent ?? 0)
            minHead = min(minHead, max(0, head))
            if let tail = style?.tailIndent, tail < 0 {
                maxTail = max(maxTail, -tail)
            }
        }
        return (sawParagraph ? minHead : 0) + maxTail
    }

    func configure(
        attributedText: NSAttributedString,
        isSidePrompt: Bool,
        style: PromptStyle,
        width: CGFloat,
        theme: TranscriptTheme,
        selectedRange: NSRange?,
        bandColumn: (originX: CGFloat, width: CGFloat)? = nil,
        promptText: String? = nil,
        promptLabel: String = "",
        quotes: [ComposerQuote] = [],
        expandedQuotes: Set<Int> = [],
        answers: [AnsweredQuestion] = [],
        typography: TypographySnapshot = Typography.shared.snapshot,
        images: [URL] = [],
        lines: [ReferencedLines] = [],
        rowID: String = "",
        showsImages: Bool = true,
        onToggleQuote: ((Int) -> Void)? = nil,
        onOpenLines: ((LineReference) -> Void)? = nil,
        onAskAbout: ((ComposerQuote) -> Void)? = nil,
        turnActions: TurnRowActions? = nil,
        siblingActions: PromptSiblingActions? = nil,
        event: TranscriptEventCard? = nil,
        onToggleEvent: (() -> Void)? = nil,
        onOpenEvent: (() -> Void)? = nil
    ) -> CGFloat {
        isRelay = event?.isRelay == true
        let style: PromptStyle = event == nil ? style : (isRelay ? .rightPill : .bar)
        toggleEvent = onToggleEvent
        openEvent = onOpenEvent
        eventTint = event.flatMap { $0.neutral ? nil : $0.role.map(theme.palette.color) ?? theme.accent }
        isThreadLink = event?.isThreadLine == true && onOpenEvent != nil
        threadLabel.isHidden = !isThreadLink
        threadHint.isHidden = !isThreadLink
        eventDisclosure.isHidden = event == nil
        eventDisclosure.alignment = .left
        eventAction.isHidden = true
        eventAction.image = nil
        eventAction.toolTip = nil
        eventAction.setAccessibilityLabel(nil)
        eventIcon.isHidden = true
        // Pictures alone have no words above them.
        let hasQuotes = !quotes.isEmpty && event == nil
        let hasAnswers = !answers.isEmpty && event == nil && !hasQuotes
        let hasText = attributedText.length > 0 && !hasAnswers
        let hasHeaderLabel = (hasQuotes || hasAnswers) && !promptLabel.isEmpty
        let hasAboveAttachments = hasText || hasQuotes || hasAnswers
        textView.isHidden = !hasText
        lastTheme = theme
        lastIsSide = isSidePrompt || isRelay
        lastStyle = style
        self.promptPayload = promptText ?? turnActions?.promptText ?? ""
        self.turnActions = turnActions
        self.siblingActions = siblingActions

        let quoteBaseWeight = style.bodyWeight(base: typography.weight)
        let answerCodePillFill: NSColor = style == .bar
            ? theme.inlineCodeFill
            : (theme.isDark
                ? NSColor(srgbRed: 0.50, green: 0.62, blue: 0.86, alpha: 0.18)
                : NSColor(srgbRed: 0.22, green: 0.32, blue: 0.52, alpha: 0.10))
        func clearHeaderAndQuotes() {
            promptLabelView.isHidden = true
            promptLabelView.frame = .zero
            lastHeaderLabelNaturalWidth = 0
            quoteStack.resetForReuse()
            quoteStack.frame = .zero
            answerStack.resetForReuse()
            answerStack.frame = .zero
        }
        func measureAnswers(maxWidth: CGFloat) -> CGSize {
            guard hasAnswers else {
                answerStack.resetForReuse()
                answerStack.frame = .zero
                return .zero
            }
            return answerStack.configure(
                answers: answers,
                width: maxWidth,
                typography: typography,
                theme: theme,
                baseWeight: quoteBaseWeight,
                inlineCodeFill: answerCodePillFill,
                isSide: lastIsSide
            )
        }
        func placeAnswers(x: CGFloat, y: CGFloat, width: CGFloat, maxWidth: CGFloat, measured: CGSize) -> CGFloat {
            guard hasAnswers else { return 0 }
            answerStack.updateDividerWidths(width)
            answerStack.frame = CGRect(x: x, y: y, width: width, height: measured.height)
            return measured.height
        }
        func measureHeaderAndQuotes(maxWidth: CGFloat) -> (labelHeight: CGFloat, quotesSize: CGSize, naturalWidth: CGFloat) {
            var labelHeight: CGFloat = 0
            var labelWidth: CGFloat = 0
            if hasHeaderLabel {
                let font = typography.proseNSFont(scale: 0.82, weight: typography.weight.nsEmphasisWeight)
                promptLabelView.stringValue = promptLabel
                promptLabelView.font = font
                promptLabelView.textColor = lastIsSide ? theme.palette.color(.sideThread) : theme.accent
                promptLabelView.isHidden = false
                labelHeight = ceil(typography.lineHeight(scale: 0.82))
                labelWidth = min(maxWidth, max(0, ceil(promptLabelView.fittingSize.width) - 2))
                lastHeaderLabelNaturalWidth = labelWidth
            } else {
                promptLabelView.isHidden = true
                promptLabelView.frame = .zero
                lastHeaderLabelNaturalWidth = 0
            }
            guard hasQuotes else {
                quoteStack.resetForReuse()
                quoteStack.frame = .zero
                return (0, .zero, 0)
            }
            let quotesSize = quoteStack.configure(
                quotes: quotes,
                expandedIndices: expandedQuotes,
                width: maxWidth,
                typography: typography,
                theme: theme,
                baseWeight: quoteBaseWeight,
                onToggle: onToggleQuote)
            return (labelHeight, quotesSize, max(labelWidth, quotesSize.width))
        }

        /// Place the optional `/btw` label and quote stack at `(x, y)` and return the height
        /// consumed before `textView` (including the gap to `textView` when `hasText`).
        func placeHeaderAndQuotes(
            x: CGFloat, y: CGFloat, width: CGFloat, maxWidth: CGFloat,
            measured: (labelHeight: CGFloat, quotesSize: CGSize, naturalWidth: CGFloat)
        ) -> CGFloat {
            var cursorY = y
            if hasHeaderLabel {
                promptLabelView.frame = CGRect(x: x - 2, y: cursorY, width: width + 2, height: measured.labelHeight)
                cursorY += measured.labelHeight + 2
            }
            if hasQuotes {
                // Re-lay out quotes at the hugged width when narrower than `maxWidth` so child
                // views, RTL alignment, and fade masks never overhang the pill.
                let placedHeight: CGFloat
                if width < maxWidth {
                    placedHeight = quoteStack.configure(
                        quotes: quotes,
                        expandedIndices: expandedQuotes,
                        width: width,
                        typography: typography,
                        theme: theme,
                        baseWeight: quoteBaseWeight,
                        onToggle: onToggleQuote).height
                } else {
                    placedHeight = measured.quotesSize.height
                }
                quoteStack.frame = CGRect(x: x, y: cursorY, width: width, height: placedHeight)
                cursorY += placedHeight
                if hasText { cursorY += PromptQuoteStack.textGap }
            }
            return cursorY - y
        }

        func configureText(width: CGFloat) -> CGFloat {
            guard hasText else { return 0 }
            return textView.configure(attributedText: attributedText, width: width)
        }

        /// The widest thing under the text.
        func widestAttachment(in width: CGFloat) -> CGFloat {
            max(ThumbnailGrid.size(images, row: rowID, width: width).width, LineCardStack.size(lines, width: width).width)
        }

        /// Place the referenced lines, then the pictures, under the text; how much taller they make it.
        func placeAttachments(x: CGFloat, below y: CGFloat, width: CGFloat) -> CGFloat {
            var height: CGFloat = hasAboveAttachments ? 0 : -ThumbnailGrid.gap
            if !lines.isEmpty {
                let size = LineCardStack.size(lines, width: width)
                lineCards.frame = CGRect(origin: CGPoint(x: x, y: y + LineCardView.gap), size: size)
                lineCards.show(lines, theme: theme, open: onOpenLines)
                height += LineCardView.gap + size.height
            }
            if !images.isEmpty {
                let size = ThumbnailGrid.size(images, row: rowID, width: width)
                imageGrid.frame = CGRect(origin: CGPoint(x: x, y: y + height + ThumbnailGrid.gap), size: size)
                // Measuring offscreen needs the space, not the pictures.
                if showsImages { imageGrid.show(images, row: rowID, width: width, ask: onAskAbout) }
                height += ThumbnailGrid.gap + size.height
            }
            return height
        }
        lineCards.isHidden = lines.isEmpty
        if lines.isEmpty { lineCards.show([], theme: theme, open: nil) }
        imageGrid.isHidden = images.isEmpty
        if images.isEmpty { imageGrid.show([], row: "", width: 0, ask: nil) }

        let promptHeight: CGFloat
        var surfaceRect: CGRect = .zero
        var topRuleRect: CGRect = .zero
        var bottomRuleRect: CGRect = .zero
        var contentMinX: CGFloat = 0
        var contentMaxX: CGFloat = width

        let indentPadding = Self.horizontalIndentPadding(in: attributedText)
        switch style {
        case .rightPill:
            let padX: CGFloat = min(Self.pillPadX, floor(width * 0.25))
            let padY = Self.pillPadY
            let maxPillWidth = Self.maxPillWidth(rowWidth: width)
            let maxTextWidth = max(1, maxPillWidth - padX * 2)
            let folded = event?.expanded == false
            if folded { clearHeaderAndQuotes() }
            let quotesMeasured = folded ? (labelHeight: CGFloat(0), quotesSize: CGSize.zero, naturalWidth: CGFloat(0))
                : measureHeaderAndQuotes(maxWidth: maxTextWidth)
            let answersMeasured = folded ? CGSize.zero : measureAnswers(maxWidth: maxTextWidth)
            let naturalWidth = folded || !hasText ? 0 : ceil(attributedText.boundingRect(
                with: CGSize(width: maxTextWidth, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading]).width + indentPadding) + 4
            let textWidth = max(1, min(maxTextWidth, naturalWidth))
            let textHeight = folded ? 0 : configureText(width: textWidth)
            textView.isHidden = folded || !hasText
            textView.selectedRange = folded ? nil : selectedRange
            let attachmentsWidth = widestAttachment(in: maxTextWidth)
            // Hug the text as laid out, not the measured width with its slack, so both sides
            // get the same padding. Indented blocks (fenced code) fill the width they were given.
            let hugWidth = !hasText ? 0 : (indentPadding > 0 ? textWidth : min(textWidth, ceil(textView.visibleTextMaxX)))
            var bodyWidth = max(hugWidth, quotesMeasured.naturalWidth, answersMeasured.width, attachmentsWidth)
            var header: CGFloat = 0
            if let event {
                bodyWidth = layoutRelayHeader(event, theme: theme, inset: padX, bodyWidth: bodyWidth, limit: maxTextWidth)
                header = 24
            }
            let pillWidth = min(width, bodyWidth + padX * 2)
            let pillX = isRelay ? 0 : max(0, width - pillWidth)
            // Line spacing sits above the glyphs, so even padding reads a point low.
            let contentTopY = header + padY - 1
            let aboveTextHeight = folded ? 0
                : placeHeaderAndQuotes(
                    x: pillX + padX, y: contentTopY, width: bodyWidth, maxWidth: maxTextWidth, measured: quotesMeasured)
            let answersHeight = folded ? 0
                : placeAnswers(
                    x: pillX + padX, y: contentTopY + aboveTextHeight, width: bodyWidth, maxWidth: maxTextWidth, measured: answersMeasured)
            textView.frame = CGRect(x: pillX + padX, y: contentTopY + aboveTextHeight + answersHeight, width: textWidth, height: textHeight)
            let stackHeight = aboveTextHeight + answersHeight + textHeight
            promptHeight = header + stackHeight + padY * 2
                + placeAttachments(x: pillX + padX, below: header + padY + stackHeight, width: maxTextWidth)
            accentBar.isHidden = true
            accentBar.frame = .zero
            surfaceRect = CGRect(x: pillX, y: 0, width: pillWidth, height: promptHeight)
            contentMinX = pillX
            contentMaxX = width

        case .leftWash:
            let padX: CGFloat = min(15, floor(width * 0.25))
            let padY: CGFloat = 10
            let maxTextWidth = max(1, width - padX * 2)
            let quotesMeasured = measureHeaderAndQuotes(maxWidth: maxTextWidth)
            let answersMeasured = measureAnswers(maxWidth: maxTextWidth)
            let naturalWidth = !hasText ? 0 : ceil(attributedText.boundingRect(
                with: CGSize(width: maxTextWidth, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading]).width + indentPadding) + 4
            let textWidth = max(1, min(maxTextWidth, naturalWidth))
            let attachmentsWidth = widestAttachment(in: maxTextWidth)
            let bodyWidth = max(hasText ? textWidth : 0, quotesMeasured.naturalWidth, answersMeasured.width, attachmentsWidth)
            let pillWidth = min(width, bodyWidth + padX * 2)
            let textHeight = configureText(width: textWidth)
            textView.selectedRange = selectedRange
            let aboveTextHeight = placeHeaderAndQuotes(
                x: padX, y: padY, width: bodyWidth, maxWidth: maxTextWidth, measured: quotesMeasured)
            let answersHeight = placeAnswers(
                x: padX, y: padY + aboveTextHeight, width: bodyWidth, maxWidth: maxTextWidth, measured: answersMeasured)
            textView.frame = CGRect(x: padX, y: padY + aboveTextHeight + answersHeight, width: textWidth, height: textHeight)
            accentBar.isHidden = true
            accentBar.frame = .zero
            let stackHeight = aboveTextHeight + answersHeight + textHeight
            promptHeight = stackHeight + padY * 2
                + placeAttachments(x: padX, below: padY + stackHeight, width: maxTextWidth)
            surfaceRect = CGRect(x: 0, y: 0, width: pillWidth, height: promptHeight)
            contentMinX = 0
            contentMaxX = width

        case .band:
            let topPad: CGFloat = 11
            let bottomPad: CGFloat = 11
            // Text sits in the transcript's prose column; without one, the full row.
            // Inset like prose rows so the prompt's first glyph lines up with the answer's.
            let inset = ProseRowView.textInsetX
            let columnX = max(0, bandColumn?.originX ?? 0) + inset
            let textWidth = max(1, min((bandColumn?.width ?? width) - inset * 2, width - columnX))
            let quotesMeasured = measureHeaderAndQuotes(maxWidth: textWidth)
            let answersMeasured = measureAnswers(maxWidth: textWidth)
            let aboveTextHeight = placeHeaderAndQuotes(
                x: columnX, y: topPad, width: textWidth, maxWidth: textWidth, measured: quotesMeasured)
            let answersHeight = placeAnswers(
                x: columnX, y: topPad + aboveTextHeight, width: textWidth, maxWidth: textWidth, measured: answersMeasured)
            let textHeight = configureText(width: textWidth)
            textView.selectedRange = selectedRange
            textView.frame = CGRect(x: columnX, y: topPad + aboveTextHeight + answersHeight, width: textWidth, height: textHeight)
            accentBar.isHidden = true
            accentBar.frame = .zero
            let stackHeight = aboveTextHeight + answersHeight + textHeight
            promptHeight = stackHeight + topPad + bottomPad
                + placeAttachments(x: columnX, below: topPad + stackHeight, width: textWidth)
            lastBandSize = CGSize(width: width, height: promptHeight)
            surfaceRect = CGRect(x: 0, y: 0, width: width, height: promptHeight)
            let scale = max(1.0, DisplayScale.of(self))
            let hairline = 1.0 / scale
            let bottomY = max(0, ((promptHeight - hairline) * scale).rounded(.down) / scale)
            topRuleRect = CGRect(x: 0, y: 0, width: width, height: hairline)
            bottomRuleRect = CGRect(x: 0, y: bottomY, width: width, height: hairline)
            contentMinX = columnX
            contentMaxX = columnX + textWidth

        case .bar where isThreadLink:
            clearHeaderAndQuotes()
            let card = event!
            promptHeight = ToolRowHeader.height
            textView.isHidden = true
            accentBar.isHidden = true
            // The icon, the words and the highlight keep the edges of the sub-agent rows above.
            let right = max(ToolRowHeader.textX, width - ToolRowHeader.trailingInset)
            surfaceRect = CGRect(
                x: ToolRowHeader.hugMinX, y: 0, width: right - ToolRowHeader.hugMinX, height: promptHeight)
            let font = ToolRowHeader.labelFont(typography)
            threadTitleLength = card.title.utf16.count
            let label = NSMutableAttributedString(string: card.title, attributes: [
                .font: font, .foregroundColor: theme.palette.color(.sideThread)])
            let detail = [card.target, card.preview].filter { !$0.isEmpty }.joined(separator: " · ")
            if !detail.isEmpty {
                label.append(NSAttributedString(string: " · ", attributes: [
                    .font: font, .foregroundColor: ToolRowHeader.separatorColor(theme)]))
                label.append(NSAttributedString(string: detail, attributes: [
                    .font: font, .foregroundColor: ToolRowHeader.secondaryColor(theme)]))
            }
            threadLabel.attributedStringValue = label
            eventIcon.isHidden = false
            eventIcon.image = NSImage(systemSymbolName: card.symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 10, weight: .medium))
            eventIcon.contentTintColor = ToolRowHeader.secondaryColor(theme)
            eventIcon.frame = ToolRowHeader.glyphFrame(headerHeight: promptHeight, typography: typography)
            // One transparent button spans the icon, truncated preview and navigation cue.
            eventDisclosure.title = ""
            eventDisclosure.image = nil
            eventDisclosure.toolTip = "Open thread"
            eventDisclosure.setAccessibilityLabel("\(card.directionPrefix)\(label.string), open thread")
            eventDisclosure.frame = surfaceRect
            updateThreadLink()
            contentMaxX = right
        case .bar where event != nil:
            clearHeaderAndQuotes()
            let card = event!
            let header: CGFloat = 32
            let hasBody = card.expanded && card.source != "event_group"
            let bodyWidth = max(1, width - 30)
            let bodyHeight = hasBody ? textView.configure(attributedText: attributedText, width: bodyWidth) : 0
            textView.isHidden = !hasBody
            textView.selectedRange = hasBody ? selectedRange : nil
            textView.frame = CGRect(x: 15, y: header, width: bodyWidth, height: bodyHeight)
            promptHeight = header + (hasBody ? bodyHeight + 10 : 0)
            surfaceRect = CGRect(x: 0, y: 0, width: width, height: promptHeight)
            accentBar.isHidden = card.neutral
            accentBar.frame = CGRect(x: 0, y: 4, width: 3, height: promptHeight - 8)
            let target = card.target.isEmpty ? "" : " · " + card.target
            let title = card.title + target
            let disclosure = card.expanded ? "  ▾  " : "  ▸  "
            let label = NSMutableAttributedString(string: disclosure + title, attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: theme.foreground])
            if !card.expanded && !card.preview.isEmpty {
                label.append(NSAttributedString(string: "    " + card.preview, attributes: [
                    .font: NSFont.systemFont(ofSize: 12), .foregroundColor: theme.secondaryForeground]))
            }
            eventDisclosure.attributedTitle = label
            eventDisclosure.image = NSImage(systemSymbolName: card.symbol, accessibilityDescription: nil)
            eventDisclosure.contentTintColor = eventTint ?? theme.secondaryForeground
            eventDisclosure.toolTip = (card.expanded ? "Collapse " : "Expand ") + title + card.spokenOutcome
            eventDisclosure.setAccessibilityLabel(eventDisclosure.toolTip)
            eventAction.attributedTitle = NSAttributedString(string: card.action + " ›", attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: theme.accent])
            let actionWidth = ceil(eventAction.fittingSize.width) + 8
            let right = width - (promptPayload.isEmpty ? 10 : 90)
            eventAction.isHidden = onOpenEvent == nil || card.action.isEmpty || right < actionWidth + 150
            eventAction.frame = CGRect(x: right - actionWidth, y: 3, width: actionWidth, height: 26)
            eventDisclosure.frame = CGRect(x: 10, y: 3, width: max(1, right - 12 - (eventAction.isHidden ? 0 : actionWidth)), height: 26)
            contentMinX = 10
            contentMaxX = width - 6
        case .bar:
            let topPad: CGFloat = 3
            let bottomPad: CGFloat = 3
            let textX: CGFloat = min(15, floor(width * 0.25))
            let textWidth = max(1, width - textX - 4)
            let quotesMeasured = measureHeaderAndQuotes(maxWidth: textWidth)
            let answersMeasured = measureAnswers(maxWidth: textWidth)
            let aboveTextHeight = placeHeaderAndQuotes(
                x: textX, y: topPad, width: textWidth, maxWidth: textWidth, measured: quotesMeasured)
            let answersHeight = placeAnswers(
                x: textX, y: topPad + aboveTextHeight, width: textWidth, maxWidth: textWidth, measured: answersMeasured)
            let textHeight = configureText(width: textWidth)
            textView.selectedRange = selectedRange
            textView.frame = CGRect(x: textX, y: topPad + aboveTextHeight + answersHeight, width: textWidth, height: textHeight)
            accentBar.isHidden = false
            let stackHeight = aboveTextHeight + answersHeight + textHeight
            let attachmentsHeight = placeAttachments(x: textX, below: topPad + stackHeight, width: textWidth)
            accentBar.frame = CGRect(x: 2, y: topPad + 1, width: 3, height: max(14, stackHeight + attachmentsHeight - 2))
            promptHeight = stackHeight + attachmentsHeight + topPad + bottomPad
            contentMinX = textX
            contentMaxX = width - 4
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // The bar style has no surface of its own to outline.
        if style == .bar, isBeingEdited, surfaceRect.isEmpty {
            surfaceRect = CGRect(x: 0, y: 0, width: width, height: promptHeight)
        }
        surfaceLayer.frame = surfaceRect
        surfaceLayer.isHidden = surfaceRect.isEmpty
        topDivider.frame = topRuleRect
        topDivider.isHidden = topRuleRect.isEmpty
        bottomDivider.frame = bottomRuleRect
        bottomDivider.isHidden = bottomRuleRect.isEmpty
        CATransaction.commit()

        let totalHeight = layoutActionsAndBranchSwitcher(
            style: isRelay ? .leftWash : style,
            width: width,
            promptHeight: promptHeight,
            surfaceRect: surfaceRect,
            contentMinX: contentMinX,
            contentMaxX: contentMaxX)

        applyLayerColors()
        applyActionAppearance()
        updateTrackingAreas()
        return totalHeight
    }

    private func updateThreadLink() {
        guard let theme = lastTheme else { return }
        let rect = eventDisclosure.frame
        let accent = theme.palette.color(.sideThread)
        let label = NSMutableAttributedString(attributedString: threadLabel.attributedStringValue)
        label.addAttribute(.underlineStyle, value: isRowHovered ? NSUnderlineStyle.single.rawValue : 0,
                           range: NSRange(location: 0, length: threadTitleLength))
        threadLabel.attributedStringValue = label
        threadHint.stringValue = isRowHovered && rect.width > 260 ? "Open thread  ›" : "›"
        threadHint.font = .systemFont(ofSize: 12, weight: .medium)
        threadHint.textColor = isRowHovered ? accent : ToolRowHeader.secondaryColor(theme)
        let hint = threadHint.intrinsicContentSize
        threadHint.frame = CGRect(x: rect.maxX - hint.width - 4, y: floor(rect.midY - hint.height / 2),
                                  width: hint.width, height: hint.height)
        let height = threadLabel.intrinsicContentSize.height
        threadLabel.frame = CGRect(x: ToolRowHeader.textX, y: floor(rect.midY - height / 2),
                                   width: max(0, threadHint.frame.minX - ToolRowHeader.textX - 6), height: height)
    }

    /// Keep the source link and the fold target separate even in a narrow split.
    private func layoutRelayHeader(
        _ card: TranscriptEventCard, theme: TranscriptTheme, inset: CGFloat, bodyWidth: CGFloat, limit: CGFloat
    ) -> CGFloat {
        let tint = theme.palette.color(.sideThread)
        let linked = openEvent != nil
        let label = linked ? "  \(card.title) ↗" : "  \(card.title)"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: tint]
        let link = linked ? eventAction : eventDisclosure
        link.attributedTitle = NSAttributedString(string: label, attributes: attrs)
        link.image = NSImage(systemSymbolName: card.symbol, accessibilityDescription: nil)
        link.contentTintColor = tint
        link.isHidden = false
        let desired = ceil(link.fittingSize.width) + 6
        let width = card.expanded ? min(limit, max(bodyWidth, desired + 28)) : limit
        var start = inset
        if linked {
            eventAction.toolTip = card.action + (card.target.isEmpty ? "" : ": " + card.target)
            eventAction.setAccessibilityLabel(card.title + ", " + card.action)
            eventAction.frame = CGRect(x: inset, y: 8, width: max(1, min(desired, width - 24)), height: 26)
            start = eventAction.frame.maxX
            if card.expanded { eventDisclosure.alignment = .right }
            eventDisclosure.image = nil
            eventDisclosure.attributedTitle = NSAttributedString(string: "", attributes: attrs)
        }
        let arrow = card.expanded ? "  ⌄" : "  ▸  " + card.preview
        let title = NSMutableAttributedString(attributedString: eventDisclosure.attributedTitle)
        title.append(NSAttributedString(string: arrow, attributes: [
            .font: NSFont.systemFont(ofSize: 12), .foregroundColor: theme.secondaryForeground]))
        eventDisclosure.attributedTitle = title
        eventDisclosure.frame = CGRect(x: start, y: 8, width: max(1, inset + width - start), height: 26)
        eventDisclosure.toolTip = (card.expanded ? "Collapse " : "Expand ") + card.title
        eventDisclosure.setAccessibilityLabel(eventDisclosure.toolTip)
        return width
    }

    private func layoutActionsAndBranchSwitcher(
        style: PromptStyle,
        width: CGFloat,
        promptHeight: CGFloat,
        surfaceRect: CGRect,
        contentMinX: CGFloat,
        contentMaxX: CGFloat
    ) -> CGFloat {
        let canEdit = turnActions?.onEdit != nil && !promptPayload.isEmpty
        let canCopy = !promptPayload.isEmpty
        let canMore = turnActions?.onBuildMoreMenu != nil

        editButton.isHidden = !canEdit
        editButton.isEnabled = canEdit

        copyButton.isHidden = !canCopy
        copyButton.isEnabled = canCopy
        if !canCopy { copyButton.cancelCopiedFlash() }

        moreButton.isHidden = !canMore
        moreButton.isEnabled = canMore

        let orderedActionButtons = [editButton, copyButton, moreButton].filter { !$0.isHidden }
        let hasActionBar = !orderedActionButtons.isEmpty
        // A prompt still waiting for its turn has no menu yet: leave its place, so the other
        // buttons don't step aside when the turn starts.
        let keepsMorePlace = !canMore && turnActions?.turnID.isEmpty == true
        actionBarView.isHidden = !hasActionBar

        func layoutActionButtons(insetY: CGFloat) -> (width: CGFloat, height: CGFloat) {
            var x = Self.actionPillInsetX
            for (idx, btn) in orderedActionButtons.enumerated() {
                if idx > 0 { x += Self.actionButtonGap }
                btn.frame = CGRect(
                    x: x,
                    y: insetY,
                    width: Self.actionButtonWidth,
                    height: Self.actionButtonHeight)
                x += Self.actionButtonWidth
            }
            if keepsMorePlace { x += Self.actionButtonGap + Self.actionButtonWidth }
            return (x + Self.actionPillInsetX, Self.actionButtonHeight + insetY * 2)
        }

        var pillWidth: CGFloat = 0
        var pillHeight: CGFloat = 0
        if hasActionBar {
            let initial = layoutActionButtons(insetY: Self.actionPillInsetY)
            pillWidth = initial.width
            pillHeight = initial.height
        } else {
            actionBarView.frame = .zero
        }

        // Branch switcher footer (`‹ 2/3 ›`) when this turn has sibling branches.
        if let siblingActions {
            let info = siblingActions.info
            let switcherBusy = siblingActions.isBusy
            branchSwitcherView.isHidden = false
            branchCountLabel.stringValue = "\(info.index + 1)/\(info.count)"
            branchCountLabel.sizeToFit()
            let labelW = max(24, ceil(branchCountLabel.frame.width) + 6)
            let navBtnW: CGFloat = 18
            let switcherW = navBtnW + labelW + navBtnW
            let footerY = promptHeight + Self.siblingBarGap

            previousBranchButton.isEnabled = !switcherBusy && info.previousTargetID != nil
            previousBranchButton.toolTip = switcherBusy
                ? TurnActionTooltips.busySwitch
                : (info.previousTargetID != nil ? "Previous branch" : "First branch")
            nextBranchButton.isEnabled = !switcherBusy && info.nextTargetID != nil
            nextBranchButton.toolTip = switcherBusy
                ? TurnActionTooltips.busySwitch
                : (info.nextTargetID != nil ? "Next branch" : "Last branch")

            previousBranchButton.frame = CGRect(x: 0, y: 0, width: navBtnW, height: Self.siblingBarHeight)
            let labelH = ceil(branchCountLabel.frame.height)
            branchCountLabel.frame = CGRect(
                x: navBtnW,
                y: floor((Self.siblingBarHeight - labelH) * 0.5),
                width: labelW,
                height: labelH)
            nextBranchButton.frame = CGRect(x: navBtnW + labelW, y: 0, width: navBtnW, height: Self.siblingBarHeight)

            let switcherX: CGFloat
            switch style {
            case .rightPill:
                switcherX = max(0, width - switcherW - 2)
            case .band:
                switcherX = contentMinX
            case .leftWash:
                switcherX = 2
            case .bar:
                switcherX = contentMinX
            }
            branchSwitcherView.frame = CGRect(x: switcherX, y: footerY, width: switcherW, height: Self.siblingBarHeight)

            needsOpaqueActionBackdrop = false
            if hasActionBar {
                let compact = layoutActionButtons(insetY: 0)
                let actionX: CGFloat
                switch style {
                case .rightPill:
                    actionX = max(0, switcherX - compact.width - 6)
                case .band, .bar:
                    let trailing = contentMaxX - compact.width
                    actionX = trailing >= switcherX + switcherW + 6 ? trailing : min(width - compact.width, switcherX + switcherW + 6)
                case .leftWash:
                    actionX = min(max(0, width - compact.width), switcherX + switcherW + 6)
                }
                actionBarView.frame = CGRect(x: actionX, y: footerY, width: compact.width, height: compact.height)
            }
            return promptHeight + Self.siblingBarGap + Self.siblingBarHeight
        }

        branchSwitcherView.isHidden = true
        branchSwitcherView.frame = .zero

        if hasActionBar {
            let isSingleLine = quoteStack.isHidden && answerStack.isHidden && promptLabelView.isHidden && textView.frame.height <= 28
            let topLineEndX: CGFloat = !promptLabelView.isHidden
                ? contentMinX + lastHeaderLabelNaturalWidth
                : (!quoteStack.isHidden
                    ? quoteStack.frame.minX + quoteStack.firstLineMaxX
                    : (!answerStack.isHidden
                        ? answerStack.frame.minX + answerStack.firstLineMaxX
                        : textView.frame.minX + textView.firstLineFrame.maxX))
            let hasTopLine = !promptLabelView.isHidden || !quoteStack.isHidden || !answerStack.isHidden || !textView.firstLineFrame.isEmpty
            switch style {
            case .rightPill:
                let outsideX = surfaceRect.minX - pillWidth - 6
                needsOpaqueActionBackdrop = false
                let compact = layoutActionButtons(insetY: 0)
                if outsideX >= 0 {
                    let y = max(0, min(promptHeight - compact.height, floor((promptHeight - compact.height) * 0.5)))
                    actionBarView.frame = CGRect(x: surfaceRect.minX - compact.width - 6, y: y, width: compact.width, height: compact.height)
                } else {
                    actionBarView.frame = CGRect(
                        x: max(0, surfaceRect.maxX - compact.width), y: promptHeight,
                        width: compact.width, height: compact.height)
                    return promptHeight + compact.height
                }
            case .leftWash:
                let outsideX = surfaceRect.maxX + 6
                needsOpaqueActionBackdrop = false
                let compact = layoutActionButtons(insetY: 0)
                if outsideX + pillWidth <= width {
                    let y = max(0, min(promptHeight - compact.height, floor((promptHeight - compact.height) * 0.5)))
                    actionBarView.frame = CGRect(x: outsideX, y: y, width: compact.width, height: compact.height)
                } else {
                    actionBarView.frame = CGRect(
                        x: max(0, surfaceRect.maxX - compact.width), y: promptHeight,
                        width: compact.width, height: compact.height)
                    return promptHeight + compact.height
                }
            case .band:
                let x = max(contentMinX, contentMaxX - pillWidth)
                needsOpaqueActionBackdrop = hasTopLine && (topLineEndX + 8 > x)
                let size = needsOpaqueActionBackdrop ? (width: pillWidth, height: pillHeight) : layoutActionButtons(insetY: 0)
                let y = isSingleLine ? max(0, min(promptHeight - size.height, floor((promptHeight - size.height) * 0.5))) : 6
                actionBarView.frame = CGRect(x: max(contentMinX, contentMaxX - size.width), y: y, width: size.width, height: size.height)
            case .bar:
                let x = max(contentMinX, contentMaxX - pillWidth)
                needsOpaqueActionBackdrop = hasTopLine && (topLineEndX + 8 > x)
                let size = needsOpaqueActionBackdrop ? (width: pillWidth, height: pillHeight) : layoutActionButtons(insetY: 0)
                let maxY = max(0, promptHeight - size.height)
                let y = isSingleLine ? max(0, min(maxY, floor((promptHeight - size.height) * 0.5))) : min(2, maxY)
                actionBarView.frame = CGRect(x: max(contentMinX, contentMaxX - size.width), y: y, width: size.width, height: size.height)
            }
        }

        return promptHeight
    }

    private func applyActionAppearance() {
        guard let theme = lastTheme else { return }
        let hoverFill = theme.foreground.withAlphaComponent(theme.isDark ? 0.10 : 0.08)

        let showBar = isRowHovered || copyButton.isFlashingCopied || isMoreMenuOpen || hoveredButton != nil
            || (isBeingEdited && !needsOpaqueActionBackdrop)
        // At rest as quiet as an answer's actions; hidden where they would cover the prompt.
        actionBarView.alphaValue = showBar ? 1.0 : (isRelay || needsOpaqueActionBackdrop) ? 0.0 : Self.restingBarAlpha

        effectiveAppearance.performAsCurrentDrawingAppearance {
            if needsOpaqueActionBackdrop {
                actionBarView.layer?.backgroundColor = theme.background.withAlphaComponent(0.94).cgColor
                actionBarView.layer?.borderWidth = 1
                actionBarView.layer?.borderColor = theme.foreground.withAlphaComponent(theme.isDark ? 0.12 : 0.10).cgColor
            } else {
                actionBarView.layer?.backgroundColor = nil
                actionBarView.layer?.borderWidth = 0
                actionBarView.layer?.borderColor = nil
            }

            for button in [editButton, copyButton, moreButton] where !button.isHidden {
                let isThisHovered = hoveredButton === button
                let bg: NSColor = (isThisHovered && button.isEnabled) ? hoverFill : .clear
                let marked = button === editButton && isBeingEdited
                button.applyTheme(foreground: marked ? theme.accent : theme.secondaryForeground, background: bg)
                if !button.isEnabled {
                    button.alphaValue = 0.35
                } else if marked || isThisHovered || (button === copyButton && copyButton.isFlashingCopied) || (button === moreButton && isMoreMenuOpen) {
                    button.alphaValue = 1.0
                } else {
                    button.alphaValue = 0.78
                }
            }

            if !branchSwitcherView.isHidden {
                branchCountLabel.textColor = theme.secondaryForeground.withAlphaComponent(0.85)
                for button in [previousBranchButton, nextBranchButton] {
                    let isThisHovered = hoveredButton === button
                    let bg: NSColor = (isThisHovered && button.isEnabled) ? hoverFill : .clear
                    button.applyTheme(foreground: theme.secondaryForeground, background: bg)
                    button.alphaValue = button.isEnabled ? (isThisHovered ? 1.0 : 0.78) : 0.30
                }
            }
        }
    }

    @objc private func editPressed() {
        guard editButton.isEnabled else { return }
        turnActions?.onEdit?()
    }

    @objc private func copyPromptPressed() {
        guard !promptPayload.isEmpty else { return }
        pasteboard.clearContents()
        pasteboard.setString(promptPayload, forType: .string)
        copyButton.flashCopied()
    }

    @objc private func morePressed() {
        guard let menu = turnActions?.onBuildMoreMenu?() else { return }
        isMoreMenuOpen = true
        applyActionAppearance()
        defer {
            isMoreMenuOpen = false
            syncHoverAfterModalMenu()
            applyActionAppearance()
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: moreButton.bounds.maxY + 4), in: moreButton)
    }

    private func syncHoverAfterModalMenu() {
        guard let window else {
            isRowHovered = false
            hoveredButton = nil
            return
        }
        let localPt = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        isRowHovered = bounds.contains(localPt)
        if !isRowHovered {
            hoveredButton = nil
        } else {
            hoveredButton = visibleInteractiveButtons().first { btn in
                convert(btn.bounds, from: btn).contains(localPt)
            }
        }
    }

    @objc private func previousBranchPressed() {
        guard let siblingActions, !siblingActions.isBusy, let target = siblingActions.info.previousTargetID else { return }
        siblingActions.onSelectTarget(target)
    }

    @objc private func nextBranchPressed() {
        guard let siblingActions, !siblingActions.isBusy, let target = siblingActions.info.nextTargetID else { return }
        siblingActions.onSelectTarget(target)
    }

    private func applyLayerColors() {
        guard let theme = lastTheme else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let accent = lastIsSide ? theme.palette.color(.sideThread) : theme.accent
            accentBar.layer?.backgroundColor = accent.cgColor

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let hairline = theme.foreground.withAlphaComponent(theme.isDark ? 0.09 : 0.08).cgColor
            topDivider.backgroundColor = hairline
            bottomDivider.backgroundColor = hairline

            layer?.backgroundColor = nil
            layer?.cornerRadius = 0
            layer?.borderWidth = 0
            layer?.borderColor = nil

            switch lastStyle {
            case .rightPill:
                let border = accent.withAlphaComponent(theme.isDark ? 0.20 : 0.14)
                surfaceLayer.backgroundColor = theme.promptFill(lastStyle, accent: accent).cgColor
                surfaceLayer.cornerRadius = min(Self.pillCornerRadius, surfaceLayer.bounds.height * 0.5)
                surfaceLayer.cornerCurve = .continuous
                surfaceLayer.borderWidth = 1.0 / max(1.0, DisplayScale.of(self))
                surfaceLayer.borderColor = border.cgColor
            case .leftWash:
                surfaceLayer.backgroundColor = theme.promptFill(lastStyle, accent: accent).cgColor
                surfaceLayer.cornerRadius = 11
                surfaceLayer.borderWidth = 0
                surfaceLayer.borderColor = nil
            case .band:
                surfaceLayer.backgroundColor = theme.promptFill(lastStyle, accent: accent).cgColor
                surfaceLayer.cornerRadius = 0
                surfaceLayer.borderWidth = 0
                surfaceLayer.borderColor = nil
            case .bar where isThreadLink:
                surfaceLayer.backgroundColor = isRowHovered ? ToolRowHeader.hoverColor(theme).cgColor : nil
                surfaceLayer.cornerRadius = ToolRowHeader.hugCornerRadius
                surfaceLayer.borderWidth = 0
            case .bar:
                if let eventTint {
                    accentBar.layer?.backgroundColor = eventTint.cgColor
                    surfaceLayer.backgroundColor = eventTint.withAlphaComponent(theme.isDark ? 0.10 : 0.055).cgColor
                    surfaceLayer.cornerRadius = 6
                    surfaceLayer.borderWidth = 0
                    break
                }
                surfaceLayer.backgroundColor = nil
                surfaceLayer.cornerRadius = 0
                surfaceLayer.borderWidth = 0
                surfaceLayer.borderColor = nil
            }
            if isBeingEdited {
                surfaceLayer.borderWidth = 1.5
                if lastStyle == .bar { surfaceLayer.cornerRadius = 6 }
                surfaceLayer.borderColor = accent.cgColor
            }
            CATransaction.commit()
        }
    }
}

// MARK: - TranscriptDocumentView prompt helpers

extension TranscriptDocumentView {
    /// Mark the prompt that is back in the composer to be changed, until the edit is over.
    func setEditingTurn(_ turnID: String?) {
        guard menus.editingTurnID != turnID else { return }
        menus.editingTurnID = turnID
        invalidateTurnActionRowStates()
    }

    func togglePromptQuote(itemID: String, quoteIndex: Int) {
        guard let idx = indexOfItem(id: itemID) else { return }
        let nowExpanded = folding.togglePromptQuote(quoteIndex, in: itemID)
        if nowExpanded { unpinFromBottom() }
        shrinkHolds.readerResized(itemID)
        appliedStates.removeValue(forKey: itemID)
        mountViews(in: pcodeClipViewportRect)
        if let proxy = accessibilityRowProxies[itemID] {
            proxy.setAccessibilityCustomActions(rowAccessibilityActions(at: idx))
        }
        NSAccessibility.post(element: self, notification: .layoutChanged)
    }

    func cachedPromptAttributedString(
        for id: String,
        label: String,
        text: String,
        isSide: Bool,
        promptSource: String = ""
    ) -> NSAttributedString {
        if let cached = attributedCache.value(for: id) {
            return cached
        }
        // The event header already owns the source label and worker ID.
        let event = promptSource.isEmpty ? nil : TranscriptEventCard(source: promptSource, text: text)
        let label = event == nil ? label : ""
        let usesMarkdown = TranscriptItem.usesMarkdown(forSource: promptSource)
        let labelStyle = NSMutableParagraphStyle()
        let labelLineHeight = typography.lineHeight(scale: 0.82)
        labelStyle.minimumLineHeight = labelLineHeight
        labelStyle.maximumLineHeight = labelLineHeight
        labelStyle.paragraphSpacing = usesMarkdown ? 4 : 2

        var trimmedText = text
        if promptSource.hasPrefix("worker"), let split = text.firstIndex(of: "\n") {
            trimmedText = String(text[text.index(after: split)...])
        }
        while trimmedText.last?.isNewline == true {
            trimmedText.removeLast()
        }

        let out = NSMutableAttributedString()
        let labelAttrs: [NSAttributedString.Key: Any] = [
            .font: typography.proseNSFont(scale: 0.82, weight: typography.weight.nsEmphasisWeight),
            .foregroundColor: isSide ? theme.palette.color(.sideThread) : theme.accent,
            .paragraphStyle: labelStyle,
        ]
        // Main prompts carry no label: the card and accent bar already say
        // whose turn it is. A `/btw` inline or agent-authored handoff keeps one
        // to set it apart; the /btw drawer's own prompts drop it.
        if trimmedText.isEmpty {
            out.append(NSAttributedString(string: label, attributes: labelAttrs))
        } else {
            let baseWeight = promptStyle.bodyWeight(base: typography.weight)
            // Slightly stronger slate pill fill on tinted prompt bubbles/bands so inline code stays crisp.
            let codePillFill: NSColor = promptStyle == .bar
                ? theme.inlineCodeFill
                : (theme.isDark
                    ? NSColor(srgbRed: 0.50, green: 0.62, blue: 0.86, alpha: 0.18)
                    : NSColor(srgbRed: 0.22, green: 0.32, blue: 0.52, alpha: 0.10))
            if usesMarkdown {
                if !label.isEmpty {
                    out.append(NSAttributedString(string: label + "\n", attributes: labelAttrs))
                }
                out.append(TranscriptMarkdown.attributedString(
                    forPromptMarkdown: trimmedText,
                    typography: typography,
                    theme: theme,
                    baseWeight: baseWeight,
                    inlineCodeFill: codePillFill))
            } else if event == nil, let split = QuotedPrompt.split(of: trimmedText) {
                // Quotes and any `/btw` header sit in `PromptRowView`'s own quote stack above
                // `textView`, so `textView` holds only what the user typed.
                let body = NSMutableAttributedString(attributedString: TranscriptMarkdown.attributedString(
                    forHumanPrompt: split.text,
                    typography: typography,
                    theme: theme,
                    baseWeight: baseWeight,
                    inlineCodeFill: codePillFill))
                PromptImages.label(body, of: trimmedText, color: theme.accent, picturesShown: promptSource.isEmpty)
                LineReference.label(body, of: trimmedText, color: theme.accent)
                out.append(body)
            } else {
                if !label.isEmpty {
                    out.append(NSAttributedString(string: label + "\n", attributes: labelAttrs))
                }
                let body = NSMutableAttributedString(attributedString: TranscriptMarkdown.attributedString(
                    forHumanPrompt: trimmedText,
                    typography: typography,
                    theme: theme,
                    baseWeight: baseWeight,
                    inlineCodeFill: codePillFill))
                // The pictures show below only for a prompt with no source of its own.
                PromptImages.label(body, of: trimmedText, color: theme.accent, picturesShown: promptSource.isEmpty)
                LineReference.label(body, of: trimmedText, color: theme.accent)
                if body.length == 0, !label.isEmpty { out.deleteCharacters(in: NSRange(location: out.length - 1, length: 1)) }
                out.append(body)
            }
        }
        attributedCache.store(out, for: id)
        return out
    }
}
