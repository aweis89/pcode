import AppKit
import CoreGraphics
import QuartzCore

/// Common interface for virtualized block views pooled by `PCodeTranscriptDocumentView`.
protocol PCodeTranscriptRowHosting: NSView {
    var itemKind: PCodeTranscriptItem.Kind { get }
    /// Primary text view for selection/link hit-testing (if applicable).
    var primaryTextView: PCodeTextKit2BlockView? { get }
    /// Set selection range in this item's local UTF-16 coordinates.
    func setSelectedRange(_ range: NSRange?)
    /// Current selectable text UTF-16 length.
    var selectableTextLength: Int { get }
    /// UTF-16 caret offset into the selectable text for `point` (this row's coordinates), or
    /// `nil` when the row has no text layout to hit-test.
    func selectionOffset(at point: CGPoint) -> Int?
    /// The allowed link URL strictly under `point` (this row's coordinates).
    func linkURL(at point: CGPoint) -> URL?
    /// Update hover state (managed centrally by the document view's single `NSTrackingArea`).
    func setHovered(_ hovered: Bool)
    /// Reset transient state (scroll offsets, in-flight tasks, copy flash, selection) before pooling.
    func resetForTranscriptReuse()
    /// Apply a compositor-only top-to-bottom curtain reveal mask (`nil` = fully revealed, `0...1` = revealing).
    func setCurtainRevealProgress(_ progress: CGFloat?)
}

extension PCodeTranscriptRowHosting {
    func setHovered(_ hovered: Bool) {}

    func selectionOffset(at point: CGPoint) -> Int? {
        guard let textView = primaryTextView else { return nil }
        return textView.utf16Offset(at: textView.convert(point, from: self))
    }

    func linkURL(at point: CGPoint) -> URL? {
        guard let textView = primaryTextView else { return nil }
        return textView.linkURL(at: textView.convert(point, from: self))
    }

    func resetForTranscriptReuse() {
        setHovered(false)
        setSelectedRange(nil)
        setCurtainRevealProgress(nil)
        primaryTextView?.inkSweepFrontier = nil
        layer?.removeAllAnimations()
    }

    func setCurtainRevealProgress(_ progress: CGFloat?) {
        guard let layer else { return }
        guard let progress else {
            if layer.mask != nil {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layer.mask = nil
                CATransaction.commit()
            }
            return
        }

        let clamped = min(max(0, progress), 1)
        if clamped >= 1 {
            setCurtainRevealProgress(nil)
            return
        }

        let maskLayer: CAGradientLayer
        if let existing = layer.mask as? CAGradientLayer {
            maskLayer = existing
        } else {
            let created = CAGradientLayer()
            created.colors = [
                NSColor.white.withAlphaComponent(1.0).cgColor,
                NSColor.white.withAlphaComponent(1.0).cgColor,
                NSColor.white.withAlphaComponent(0.0).cgColor,
            ]
            created.startPoint = CGPoint(x: 0.5, y: 0.0)
            created.endPoint = CGPoint(x: 0.5, y: 1.0)
            layer.mask = created
            maskLayer = created
        }

        let h = max(1, bounds.height)
        // Soft 1.5-row (~30pt) feather matching Ghostty Smooth's curtain reveal.
        let featherFrac = min(0.45, 30.0 / h)
        let lead = min(1.0, clamped * (1.0 + featherFrac))
        let solidEnd = max(0.0, lead - featherFrac)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        maskLayer.frame = bounds
        maskLayer.locations = [
            NSNumber(value: 0.0),
            NSNumber(value: Double(solidEnd)),
            NSNumber(value: Double(lead)),
        ]
        CATransaction.commit()
    }
}

/// Inner horizontal `NSScrollView` for code blocks and wide tables.
///
/// - Forces `.overlay` scroller style so legacy scrollers never alter row heights.
/// - Latches gesture axis across finger lift + momentum phase and forwards vertical-dominant
///   scrolls to the outer `PCodeTranscriptScrollView` so vertical scrolling never gets trapped.
/// - Forwards mouse selection drags to `transcriptDocumentView` so cross-item selection
///   survives even if this row recycles offscreen during autoscroll.
final class PCodeHorizontalBlockScrollView: NSScrollView {
    weak var transcriptDocumentView: PCodeTranscriptDocumentView?

    private enum GestureAxis {
        case undecided
        case horizontal
        case vertical
    }

    private var gestureAxis: GestureAxis = .undecided

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        scrollerStyle = .overlay
        hasHorizontalScroller = true
        hasVerticalScroller = false
        autohidesScrollers = true
        drawsBackground = false
        borderType = .noBorder
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var scrollerStyle: NSScroller.Style {
        get { .overlay }
        set { super.scrollerStyle = .overlay }
    }

    private var canScrollHorizontally: Bool {
        guard let doc = documentView else { return false }
        return doc.frame.width > contentView.bounds.width + 1
    }

    func resetScrollOrigin() {
        gestureAxis = .undecided
        if contentView.bounds.origin != .zero {
            contentView.scroll(to: .zero)
            reflectScrolledClipView(contentView)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let phase = event.phase
        let momentum = event.momentumPhase

        if !canScrollHorizontally {
            gestureAxis = .undecided
            forwardScrollToOuter(event)
            return
        }

        // Wait for real deltas on `.mayBegin` instead of prematurely forwarding to outer.
        if phase == .mayBegin {
            gestureAxis = .undecided
            return
        }

        if phase == .began || (phase == [] && momentum == []) {
            gestureAxis = classifyAxis(dx: event.scrollingDeltaX, dy: event.scrollingDeltaY)
        } else if gestureAxis == .undecided {
            gestureAxis = classifyAxis(dx: event.scrollingDeltaX, dy: event.scrollingDeltaY)
        }

        let currentAxis = gestureAxis
        // Keep axis latched across `phase == .ended` so horizontal trackpad momentum stays horizontal.
        if momentum == .ended || momentum == .cancelled || phase == .cancelled {
            gestureAxis = .undecided
        }

        if currentAxis == .horizontal {
            super.scrollWheel(with: event)
        } else if currentAxis == .vertical {
            forwardScrollToOuter(event)
        }
    }

    private func classifyAxis(dx: CGFloat, dy: CGFloat) -> GestureAxis {
        let adx = abs(dx)
        let ady = abs(dy)
        if adx > ady * 1.15 && adx > 0.1 {
            return .horizontal
        }
        if ady > 0.1 {
            return .vertical
        }
        return .undecided
    }

    private func forwardScrollToOuter(_ event: NSEvent) {
        if let outer = transcriptDocumentView?.enclosingScrollView {
            outer.scrollWheel(with: event)
        } else {
            nextResponder?.scrollWheel(with: event)
        }
    }

    override func mouseDown(with event: NSEvent) {
        transcriptDocumentView?.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        transcriptDocumentView?.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        transcriptDocumentView?.mouseUp(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        transcriptDocumentView?.menu(for: event)
    }
}

/// Small, borderless action button used for "Copy" / "Copy Markdown" inside transcript blocks.
final class PCodeBlockActionButton: NSButton {
    private var resetWork: DispatchWorkItem?
    private var idleTitle: String
    private var idleSymbol: String
    private var idleAccessibilityTitle: String
    private var symbolPointSize: CGFloat
    private var isShowingCopied = false
    var onVisualStateChanged: (() -> Void)?

    init(
        title: String,
        symbol: String,
        accessibilityTitle: String? = nil,
        symbolPointSize: CGFloat = 10
    ) {
        self.idleTitle = title
        self.idleSymbol = symbol
        self.idleAccessibilityTitle = accessibilityTitle ?? title
        self.symbolPointSize = symbolPointSize
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .inline
        imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        wantsLayer = true
        layer?.cornerRadius = 4
        applyIdleState()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var isFlashingCopied: Bool { isShowingCopied }

    func applyTheme(foreground: NSColor, background: NSColor) {
        contentTintColor = foreground
        layer?.backgroundColor = background.cgColor
        if !isShowingCopied {
            applyIdleState()
        }
    }

    func flashCopied() {
        resetWork?.cancel()
        isShowingCopied = true
        let flashText = idleTitle.isEmpty ? "" : "Copied"
        setTitle(flashText, symbol: "checkmark", accessibilityTitle: "Copied", color: .systemGreen)
        onVisualStateChanged?()
        let work = DispatchWorkItem { [weak self] in
            self?.isShowingCopied = false
            self?.applyIdleState()
            self?.onVisualStateChanged?()
        }
        resetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    func cancelCopiedFlash() {
        resetWork?.cancel()
        resetWork = nil
        if isShowingCopied {
            isShowingCopied = false
            applyIdleState()
            onVisualStateChanged?()
        }
    }

    private func applyIdleState() {
        setTitle(
            idleTitle,
            symbol: idleSymbol,
            accessibilityTitle: idleAccessibilityTitle,
            color: contentTintColor ?? .secondaryLabelColor)
    }

    private func setTitle(_ text: String, symbol: String, accessibilityTitle: String, color: NSColor) {
        let cfg = NSImage.SymbolConfiguration(pointSize: symbolPointSize, weight: .medium)
        imagePosition = text.isEmpty ? .imageOnly : .imageLeading
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: accessibilityTitle)?
            .withSymbolConfiguration(cfg)
        attributedTitle = NSAttributedString(
            string: text.isEmpty ? "" : " " + text,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                .foregroundColor: color,
            ])
        if !text.isEmpty || !idleTitle.isEmpty {
            sizeToFit()
        }
    }
}

private final class PCodeFlippedContainerView: NSView {
    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0.01 else { return nil }
        return super.hitTest(point)
    }
}

/// Position of a settled, collapsed tool row inside a run of consecutive settled tool rows.
/// Consecutive settled rows share one continuous outer silhouette instead of stacking
/// separate rounded pills.
enum PCodeToolStackPosition: Equatable {
    case standalone
    case top
    case middle
    case bottom

    /// Corners to round on a flipped (`isFlipped == true`) NSView's backing CALayer.
    var maskedCorners: CACornerMask {
        switch self {
        case .standalone:
            return [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        case .top:
            return [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        case .middle:
            return []
        case .bottom:
            return [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        }
    }
}

// MARK: - Turn Row Action Payloads

/// Callbacks and state for turn-level hover actions on prompt rows and assistant answers.
struct PCodeTurnRowActions {
    let turnID: String
    let promptText: String
    let isActiveHead: Bool
    let isBusy: Bool
    let onEditAndFork: (() -> Void)?
    let onBranchFromHere: (() -> Void)?
    let onBuildMoreMenu: (() -> NSMenu?)?
}

/// Sibling-branch switcher state and navigation callback for a branched user prompt row.
struct PCodePromptSiblingActions {
    let info: PCodeTurnSiblingInfo
    let isBusy: Bool
    let onSelectTarget: (String) -> Void
}

private enum PCodeTurnActionTooltips {
    static let busyBranch = "Wait for or cancel the current turn before branching"
    static let busySwitch = "Wait for or cancel the current turn before switching branches"
    static let editAndFork = "Edit prompt"
    static let copyPrompt = "Copy prompt"
    static let copyAnswer = "Copy answer as Markdown"
    static let branchFromHere = "Branch from here (continue after this answer)"
    static let moreActions = "More actions"
}

// MARK: - Prompt Row

final class PCodePromptRowView: NSView, PCodeTranscriptRowHosting {
    private static let actionButtonWidth: CGFloat = 24
    private static let actionButtonHeight: CGFloat = 20
    private static let actionButtonGap: CGFloat = 2
    private static let actionPillInsetX: CGFloat = 3
    private static let actionPillInsetY: CGFloat = 2
    static let siblingBarGap: CGFloat = 4
    static let siblingBarHeight: CGFloat = 20

    let itemKind: PCodeTranscriptItem.Kind = .prompt
    let textView = PCodeTextKit2BlockView()
    private let surfaceLayer = CALayer()
    let topDivider = CALayer()
    let bottomDivider = CALayer()
    private let accentBar = NSView()

    // Hover action bar (`Edit`, `Copy`, `⋯`)
    private let actionBarView = PCodeFlippedContainerView()
    let editButton = PCodeBlockActionButton(
        title: "",
        symbol: "square.and.pencil",
        accessibilityTitle: "Edit prompt",
        symbolPointSize: 11)
    let copyButton = PCodeBlockActionButton(
        title: "",
        symbol: "doc.on.doc",
        accessibilityTitle: "Copy prompt",
        symbolPointSize: 11)
    let moreButton = PCodeBlockActionButton(
        title: "",
        symbol: "ellipsis",
        accessibilityTitle: "More actions",
        symbolPointSize: 11)

    // Inline sibling branch switcher (`‹ 2/3 ›`)
    private let branchSwitcherView = PCodeFlippedContainerView()
    let previousBranchButton = PCodeBlockActionButton(
        title: "",
        symbol: "chevron.left",
        accessibilityTitle: "Previous branch",
        symbolPointSize: 9.5)
    let branchCountLabel = NSTextField(labelWithString: "")
    let nextBranchButton = PCodeBlockActionButton(
        title: "",
        symbol: "chevron.right",
        accessibilityTitle: "Next branch",
        symbolPointSize: 9.5)

    /// Where `Copy` writes the prompt text; the document view passes its own.
    var pasteboard: NSPasteboard = .general

    private var lastTheme: PCodeTranscriptTheme?
    private var lastIsSide = false
    private var lastStyle: PCodePromptStyle = .defaultStyle
    private var lastBandSize: CGSize = .zero
    private var promptPayload: String = ""
    private var turnActions: PCodeTurnRowActions?
    private var siblingActions: PCodePromptSiblingActions?
    private var isRowHovered = false
    private var isMoreMenuOpen = false
    private var needsOpaqueActionBackdrop = false
    private weak var hoveredButton: PCodeBlockActionButton?
    private var buttonTrackingAreas: [NSTrackingArea] = []

    var primaryTextView: PCodeTextKit2BlockView? { textView }
    var selectableTextLength: Int { textView.textContentStorage.attributedString?.length ?? 0 }
    var hasVisibleSurface: Bool { !surfaceLayer.isHidden && surfaceLayer.backgroundColor != nil }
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

        addSubview(textView)

        actionBarView.wantsLayer = true
        actionBarView.layer?.cornerRadius = 6
        actionBarView.isHidden = true
        actionBarView.alphaValue = 0

        editButton.toolTip = PCodeTurnActionTooltips.editAndFork
        editButton.target = self
        editButton.action = #selector(editPressed)
        editButton.layer?.cornerRadius = 4
        actionBarView.addSubview(editButton)

        copyButton.toolTip = PCodeTurnActionTooltips.copyPrompt
        copyButton.target = self
        copyButton.action = #selector(copyPromptPressed)
        copyButton.layer?.cornerRadius = 4
        copyButton.onVisualStateChanged = { [weak self] in
            self?.applyActionAppearance()
        }
        actionBarView.addSubview(copyButton)

        moreButton.toolTip = PCodeTurnActionTooltips.moreActions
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

    func setSelectedRange(_ range: NSRange?) {
        textView.selectedRange = range
    }

    func setHovered(_ hovered: Bool) {
        guard isRowHovered != hovered else { return }
        isRowHovered = hovered
        if !hovered {
            hoveredButton = nil
        }
        applyActionAppearance()
    }

    func resetForTranscriptReuse() {
        isRowHovered = false
        isMoreMenuOpen = false
        hoveredButton = nil
        promptPayload = ""
        turnActions = nil
        siblingActions = nil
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
        if let btn = event.trackingArea?.userInfo?["button"] as? PCodeBlockActionButton {
            hoveredButton = btn
            applyActionAppearance()
        }
    }

    override func mouseExited(with event: NSEvent) {
        if let btn = event.trackingArea?.userInfo?["button"] as? PCodeBlockActionButton,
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

    private func visibleInteractiveButtons() -> [PCodeBlockActionButton] {
        var result: [PCodeBlockActionButton] = []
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
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard lastStyle == .band, lastBandSize.width > 0, lastBandSize.height > 0 else { return }
        let scale = max(1.0, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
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
        style: PCodePromptStyle,
        width: CGFloat,
        theme: PCodeTranscriptTheme,
        selectedRange: NSRange?,
        bandColumn: (originX: CGFloat, width: CGFloat)? = nil,
        promptText: String? = nil,
        turnActions: PCodeTurnRowActions? = nil,
        siblingActions: PCodePromptSiblingActions? = nil
    ) -> CGFloat {
        lastTheme = theme
        lastIsSide = isSidePrompt
        lastStyle = style
        self.promptPayload = promptText ?? turnActions?.promptText ?? ""
        self.turnActions = turnActions
        self.siblingActions = siblingActions

        let promptHeight: CGFloat
        var surfaceRect: CGRect = .zero
        var topRuleRect: CGRect = .zero
        var bottomRuleRect: CGRect = .zero
        var contentMinX: CGFloat = 0
        var contentMaxX: CGFloat = width

        let indentPadding = Self.horizontalIndentPadding(in: attributedText)
        switch style {
        case .rightPill:
            let padX: CGFloat = min(15, floor(width * 0.25))
            let padY: CGFloat = 10
            let maxPillWidth = min(width, max(200, floor(width * 0.72)))
            let maxTextWidth = max(1, maxPillWidth - padX * 2)
            let naturalWidth = ceil(attributedText.boundingRect(
                with: CGSize(width: maxTextWidth, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading]).width + indentPadding) + 4
            let textWidth = max(1, min(maxTextWidth, naturalWidth))
            let pillWidth = min(width, textWidth + padX * 2)
            let pillX = max(0, width - pillWidth)
            let textHeight = textView.configure(attributedText: attributedText, width: textWidth)
            textView.selectedRange = selectedRange
            textView.frame = CGRect(x: pillX + padX, y: padY, width: textWidth, height: textHeight)
            accentBar.isHidden = true
            accentBar.frame = .zero
            promptHeight = textHeight + padY * 2
            surfaceRect = CGRect(x: pillX, y: 0, width: pillWidth, height: promptHeight)
            contentMinX = pillX
            contentMaxX = width

        case .leftWash:
            let padX: CGFloat = min(15, floor(width * 0.25))
            let padY: CGFloat = 10
            let maxTextWidth = max(1, width - padX * 2)
            let naturalWidth = ceil(attributedText.boundingRect(
                with: CGSize(width: maxTextWidth, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading]).width + indentPadding) + 4
            let textWidth = max(1, min(maxTextWidth, naturalWidth))
            let pillWidth = min(width, textWidth + padX * 2)
            let textHeight = textView.configure(attributedText: attributedText, width: textWidth)
            textView.selectedRange = selectedRange
            textView.frame = CGRect(x: padX, y: padY, width: textWidth, height: textHeight)
            accentBar.isHidden = true
            accentBar.frame = .zero
            promptHeight = textHeight + padY * 2
            surfaceRect = CGRect(x: 0, y: 0, width: pillWidth, height: promptHeight)
            contentMinX = 0
            contentMaxX = width

        case .band:
            let topPad: CGFloat = 11
            let bottomPad: CGFloat = 11
            // Text sits in the transcript's prose column; without one, the full row.
            // Inset like prose rows so the prompt's first glyph lines up with the answer's.
            let inset = PCodeProseRowView.textInsetX
            let columnX = max(0, bandColumn?.originX ?? 0) + inset
            let textWidth = max(1, min((bandColumn?.width ?? width) - inset * 2, width - columnX))
            let textHeight = textView.configure(attributedText: attributedText, width: textWidth)
            textView.selectedRange = selectedRange
            textView.frame = CGRect(x: columnX, y: topPad, width: textWidth, height: textHeight)
            accentBar.isHidden = true
            accentBar.frame = .zero
            promptHeight = textHeight + topPad + bottomPad
            lastBandSize = CGSize(width: width, height: promptHeight)
            surfaceRect = CGRect(x: 0, y: 0, width: width, height: promptHeight)
            let scale = max(1.0, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
            let hairline = 1.0 / scale
            let bottomY = max(0, ((promptHeight - hairline) * scale).rounded(.down) / scale)
            topRuleRect = CGRect(x: 0, y: 0, width: width, height: hairline)
            bottomRuleRect = CGRect(x: 0, y: bottomY, width: width, height: hairline)
            contentMinX = columnX
            contentMaxX = columnX + textWidth

        case .bar:
            let topPad: CGFloat = 3
            let bottomPad: CGFloat = 3
            let textX: CGFloat = min(15, floor(width * 0.25))
            let textWidth = max(1, width - textX - 4)
            let textHeight = textView.configure(attributedText: attributedText, width: textWidth)
            textView.selectedRange = selectedRange
            textView.frame = CGRect(x: textX, y: topPad, width: textWidth, height: textHeight)
            accentBar.isHidden = false
            accentBar.frame = CGRect(x: 2, y: topPad + 1, width: 3, height: max(14, textHeight - 2))
            promptHeight = textHeight + topPad + bottomPad
            contentMinX = textX
            contentMaxX = width - 4
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        surfaceLayer.frame = surfaceRect
        surfaceLayer.isHidden = surfaceRect.isEmpty
        topDivider.frame = topRuleRect
        topDivider.isHidden = topRuleRect.isEmpty
        bottomDivider.frame = bottomRuleRect
        bottomDivider.isHidden = bottomRuleRect.isEmpty
        CATransaction.commit()

        let totalHeight = layoutActionsAndBranchSwitcher(
            style: style,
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

    private func layoutActionsAndBranchSwitcher(
        style: PCodePromptStyle,
        width: CGFloat,
        promptHeight: CGFloat,
        surfaceRect: CGRect,
        contentMinX: CGFloat,
        contentMaxX: CGFloat
    ) -> CGFloat {
        let canEdit = turnActions?.onEditAndFork != nil && !promptPayload.isEmpty
        let canCopy = !promptPayload.isEmpty
        let canMore = turnActions?.onBuildMoreMenu != nil
        let isBusy = turnActions?.isBusy ?? false

        editButton.isHidden = !canEdit
        editButton.isEnabled = canEdit && !isBusy
        editButton.toolTip = isBusy ? PCodeTurnActionTooltips.busyBranch : PCodeTurnActionTooltips.editAndFork

        copyButton.isHidden = !canCopy
        copyButton.isEnabled = canCopy
        if !canCopy { copyButton.cancelCopiedFlash() }

        moreButton.isHidden = !canMore
        moreButton.isEnabled = canMore

        let orderedActionButtons = [editButton, copyButton, moreButton].filter { !$0.isHidden }
        let hasActionBar = !orderedActionButtons.isEmpty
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
                ? PCodeTurnActionTooltips.busySwitch
                : (info.previousTargetID != nil ? "Previous branch" : "First branch")
            nextBranchButton.isEnabled = !switcherBusy && info.nextTargetID != nil
            nextBranchButton.toolTip = switcherBusy
                ? PCodeTurnActionTooltips.busySwitch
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
            let isSingleLine = textView.frame.height <= 28
            switch style {
            case .rightPill:
                let outsideX = surfaceRect.minX - pillWidth - 6
                if outsideX >= 0 {
                    needsOpaqueActionBackdrop = false
                    let compact = layoutActionButtons(insetY: 0)
                    let y = max(0, min(promptHeight - compact.height, floor((promptHeight - compact.height) * 0.5)))
                    actionBarView.frame = CGRect(x: surfaceRect.minX - compact.width - 6, y: y, width: compact.width, height: compact.height)
                } else {
                    needsOpaqueActionBackdrop = true
                    let x = max(0, surfaceRect.maxX - pillWidth - 4)
                    actionBarView.frame = CGRect(x: x, y: 4, width: pillWidth, height: pillHeight)
                }
            case .leftWash:
                let outsideX = surfaceRect.maxX + 6
                if outsideX + pillWidth <= width {
                    needsOpaqueActionBackdrop = false
                    let compact = layoutActionButtons(insetY: 0)
                    let y = max(0, min(promptHeight - compact.height, floor((promptHeight - compact.height) * 0.5)))
                    actionBarView.frame = CGRect(x: outsideX, y: y, width: compact.width, height: compact.height)
                } else {
                    needsOpaqueActionBackdrop = true
                    let x = max(0, surfaceRect.maxX - pillWidth - 4)
                    actionBarView.frame = CGRect(x: x, y: 4, width: pillWidth, height: pillHeight)
                }
            case .band:
                let x = max(contentMinX, contentMaxX - pillWidth)
                let firstLineEndX = textView.frame.minX + textView.firstLineFrame.maxX
                needsOpaqueActionBackdrop = !textView.firstLineFrame.isEmpty && (firstLineEndX + 8 > x)
                let size = needsOpaqueActionBackdrop ? (width: pillWidth, height: pillHeight) : layoutActionButtons(insetY: 0)
                let y = isSingleLine ? max(0, min(promptHeight - size.height, floor((promptHeight - size.height) * 0.5))) : 6
                actionBarView.frame = CGRect(x: max(contentMinX, contentMaxX - size.width), y: y, width: size.width, height: size.height)
            case .bar:
                let x = max(contentMinX, contentMaxX - pillWidth)
                let firstLineEndX = textView.frame.minX + textView.firstLineFrame.maxX
                needsOpaqueActionBackdrop = !textView.firstLineFrame.isEmpty && (firstLineEndX + 8 > x)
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
        actionBarView.alphaValue = showBar ? 1.0 : 0.0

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
                button.applyTheme(foreground: theme.secondaryForeground, background: bg)
                if !button.isEnabled {
                    button.alphaValue = 0.35
                } else if isThisHovered || (button === copyButton && copyButton.isFlashingCopied) || (button === moreButton && isMoreMenuOpen) {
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
        turnActions?.onEditAndFork?()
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
            let accent = lastIsSide ? NSColor.systemOrange : theme.accent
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
                let fill: NSColor = lastIsSide
                    ? NSColor.systemOrange.withAlphaComponent(theme.isDark ? 0.14 : 0.09)
                    : theme.foreground.withAlphaComponent(theme.isDark ? 0.085 : 0.058)
                surfaceLayer.backgroundColor = fill.cgColor
                surfaceLayer.cornerRadius = 14
                surfaceLayer.borderWidth = 0
                surfaceLayer.borderColor = nil
            case .leftWash:
                let fill: NSColor = lastIsSide
                    ? NSColor.systemOrange.withAlphaComponent(theme.isDark ? 0.14 : 0.09)
                    : theme.foreground.withAlphaComponent(theme.isDark ? 0.075 : 0.062)
                surfaceLayer.backgroundColor = fill.cgColor
                surfaceLayer.cornerRadius = 11
                surfaceLayer.borderWidth = 0
                surfaceLayer.borderColor = nil
            case .band:
                let fill: NSColor = lastIsSide
                    ? NSColor.systemOrange.withAlphaComponent(theme.isDark ? 0.11 : 0.075)
                    : theme.foreground.withAlphaComponent(theme.isDark ? 0.035 : 0.036)
                surfaceLayer.backgroundColor = fill.cgColor
                surfaceLayer.cornerRadius = 0
                surfaceLayer.borderWidth = 0
                surfaceLayer.borderColor = nil
            case .bar:
                surfaceLayer.backgroundColor = nil
                surfaceLayer.cornerRadius = 0
                surfaceLayer.borderWidth = 0
                surfaceLayer.borderColor = nil
            }
            CATransaction.commit()
        }
    }
}

// MARK: - Prose Row (TextKit 2 Markdown + Quote Copy / Turn-End Inline Action Row)

final class PCodeProseRowView: NSView, PCodeTranscriptRowHosting {
    /// Horizontal inset of the text view in the row (quote bars of split code cards match it).
    static let textInsetX: CGFloat = 4
    static let textInsetY: CGFloat = 2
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

    let itemKind: PCodeTranscriptItem.Kind = .prose
    let textView = PCodeTextKit2BlockView()
    let copyButton = PCodeBlockActionButton(
        title: "",
        symbol: "doc.on.doc",
        accessibilityTitle: "Copy answer as Markdown",
        symbolPointSize: 11)
    let branchButton = PCodeBlockActionButton(
        title: "",
        symbol: "arrow.triangle.branch",
        accessibilityTitle: "Branch from here",
        symbolPointSize: 10.5)
    let moreButton = PCodeBlockActionButton(
        title: "",
        symbol: "ellipsis",
        accessibilityTitle: "More actions",
        symbolPointSize: 11)
    let quoteCopyButton = PCodeBlockActionButton(
        title: "Copy",
        symbol: "doc.on.doc",
        accessibilityTitle: "Copy quote",
        symbolPointSize: 10)
    private let quoteLabel = NSTextField(labelWithString: "Quote")
    private let quoteHeaderBarLayer = CALayer()
    private var copyPayload: String?
    private var quoteCopyPayload: String?
    private var turnActions: PCodeTurnRowActions?
    private var showsCopyButton = false
    private var showsBranchButton = false
    private var showsMoreButton = false
    private var showsQuoteCopyButton = false
    /// Where the button puts the answer or quote; the document view passes its own.
    var pasteboard: NSPasteboard = .general
    private var lastTheme: PCodeTranscriptTheme?
    private var lastRowWidth: CGFloat = 0
    private var lastButtonY: CGFloat = 0
    private var isRowHovered = false
    private var isButtonHovered = false
    private var isMoreMenuOpen = false
    private weak var hoveredButton: PCodeBlockActionButton?
    private var buttonTrackingAreas: [NSTrackingArea] = []

    var primaryTextView: PCodeTextKit2BlockView? { textView }
    var selectableTextLength: Int { textView.textContentStorage.attributedString?.length ?? 0 }
    override var isFlipped: Bool { true }

    private var visibleAnswerButtons: [PCodeBlockActionButton] {
        var result: [PCodeBlockActionButton] = []
        if showsCopyButton { result.append(copyButton) }
        if showsBranchButton { result.append(branchButton) }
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
        copyButton.toolTip = PCodeTurnActionTooltips.copyAnswer
        copyButton.target = self
        copyButton.action = #selector(copyMarkdownPressed)
        copyButton.layer?.cornerRadius = 5
        copyButton.onVisualStateChanged = { [weak self] in
            self?.layoutCopyButton()
            self?.applyButtonAppearance()
        }
        addSubview(copyButton)

        branchButton.isHidden = true
        branchButton.toolTip = PCodeTurnActionTooltips.branchFromHere
        branchButton.target = self
        branchButton.action = #selector(branchPressed)
        branchButton.layer?.cornerRadius = 5
        addSubview(branchButton)

        moreButton.isHidden = true
        moreButton.toolTip = PCodeTurnActionTooltips.moreActions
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
        let tracked: [PCodeBlockActionButton] = showsQuoteCopyButton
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
        if let btn = event.trackingArea?.userInfo?["button"] as? PCodeBlockActionButton {
            hoveredButton = btn
        }
        isButtonHovered = true
        applyButtonAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        if let btn = event.trackingArea?.userInfo?["button"] as? PCodeBlockActionButton,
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
        showsMoreButton = false
        showsQuoteCopyButton = false
        copyPayload = nil
        quoteCopyPayload = nil
        turnActions = nil
        copyButton.isHidden = true
        copyButton.frame = .zero
        copyButton.cancelCopiedFlash()
        branchButton.isHidden = true
        branchButton.frame = .zero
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
        theme: PCodeTranscriptTheme,
        selectedRange: NSRange?,
        turnActions: PCodeTurnRowActions? = nil
    ) -> CGFloat {
        let insets = NSEdgeInsets(
            top: Self.textInsetY, left: Self.textInsetX, bottom: Self.textInsetY, right: Self.textInsetX)
        let textWidth = max(1, width - insets.left - insets.right)
        let textHeight = textView.configure(attributedText: attributedText, width: textWidth)
        textView.selectedRange = selectedRange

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
        let shouldShowMore = shouldShowAnswer && turnActions?.onBuildMoreMenu != nil

        let modeChanged = (showsQuoteCopyButton != shouldShowQuote)
            || (showsCopyButton != shouldShowAnswer)
            || (showsBranchButton != shouldShowBranch)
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
        showsMoreButton = shouldShowMore

        quoteCopyButton.isHidden = !shouldShowQuote
        copyButton.isHidden = !shouldShowAnswer
        branchButton.isHidden = !shouldShowBranch
        moreButton.isHidden = !shouldShowMore

        let isBusy = turnActions?.isBusy ?? false
        branchButton.isEnabled = shouldShowBranch && !isBusy
        branchButton.toolTip = isBusy ? PCodeTurnActionTooltips.busyBranch : PCodeTurnActionTooltips.branchFromHere

        if shouldShowQuote {
            copyButton.frame = .zero
            branchButton.frame = .zero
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
                    ? (insets.left + PCodeMarkdownIndent.quoteStep + PCodeMarkdownIndent.quotePadding)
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
            return topExtra + textHeight + insets.top + insets.bottom
        }

        quoteCopyButton.frame = .zero
        quoteLabel.isHidden = true
        quoteHeaderBarLayer.isHidden = true
        textView.frame = CGRect(x: insets.left, y: insets.top, width: textWidth, height: textHeight)

        guard shouldShowAnswer else {
            copyButton.frame = .zero
            branchButton.frame = .zero
            moreButton.frame = .zero
            clearButtonTrackingAreas()
            return textHeight + insets.top + insets.bottom
        }

        let lastLine = textView.lastLineFrame
        let lastLineMaxXInRow = insets.left + lastLine.maxX
        let fitsOnLastLine = !lastLine.isEmpty
            && (lastLineMaxXInRow + Self.minInlineGap + answerClusterWidth <= width - Self.buttonRightMargin)

        let extraHeight: CGFloat
        if fitsOnLastLine {
            lastButtonY = max(0, insets.top + lastLine.midY - Self.buttonHeight * 0.5)
            extraHeight = 0
        } else {
            lastButtonY = insets.top + textHeight + 2
            extraHeight = Self.buttonHeight + 2
        }

        applyButtonAppearance()
        layoutCopyButton()
        return textHeight + insets.top + insets.bottom + extraHeight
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
        if !showsMoreButton { moreButton.frame = .zero }
        if changed {
            updateTrackingAreas()
        }
    }

    private func applyQuoteHeaderBarColor() {
        guard !quoteHeaderBarLayer.isHidden else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            quoteHeaderBarLayer.backgroundColor = NSColor.labelColor.withAlphaComponent(0.20).cgColor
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
                    button.alphaValue = 0.78
                } else if isRowHovered {
                    button.alphaValue = 0.72
                } else {
                    button.alphaValue = 0.35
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

final class PCodeAnswerActionsRowView: NSView, PCodeTranscriptRowHosting {
    static let rowHeight: CGFloat = 22
    private static let idleButtonWidth: CGFloat = 24
    private static let buttonHeight: CGFloat = 20
    private static let buttonGap: CGFloat = 2

    let itemKind: PCodeTranscriptItem.Kind = .answerActions
    let copyButton = PCodeBlockActionButton(
        title: "",
        symbol: "doc.on.doc",
        accessibilityTitle: "Copy answer as Markdown",
        symbolPointSize: 11)
    let branchButton = PCodeBlockActionButton(
        title: "",
        symbol: "arrow.triangle.branch",
        accessibilityTitle: "Branch from here",
        symbolPointSize: 10.5)
    let moreButton = PCodeBlockActionButton(
        title: "",
        symbol: "ellipsis",
        accessibilityTitle: "More actions",
        symbolPointSize: 11)
    private var copyPayload: String = ""
    private var turnActions: PCodeTurnRowActions?
    private var showsBranchButton = false
    private var showsMoreButton = false
    /// Where the button puts the answer; the document view passes its own.
    var pasteboard: NSPasteboard = .general
    private var lastTheme: PCodeTranscriptTheme?
    private var lastRowWidth: CGFloat = 0
    private var isRowHovered = false
    private var isButtonHovered = false
    private var isMoreMenuOpen = false
    private weak var hoveredButton: PCodeBlockActionButton?
    private var buttonTrackingAreas: [NSTrackingArea] = []

    var primaryTextView: PCodeTextKit2BlockView? { nil }
    var selectableTextLength: Int { 0 }
    override var isFlipped: Bool { true }

    private var visibleButtons: [PCodeBlockActionButton] {
        var result: [PCodeBlockActionButton] = [copyButton]
        if showsBranchButton { result.append(branchButton) }
        if showsMoreButton { result.append(moreButton) }
        return result
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        copyButton.toolTip = PCodeTurnActionTooltips.copyAnswer
        copyButton.target = self
        copyButton.action = #selector(copyMarkdownPressed)
        copyButton.layer?.cornerRadius = 5
        copyButton.onVisualStateChanged = { [weak self] in
            self?.layoutCopyButton()
            self?.applyButtonAppearance()
        }
        addSubview(copyButton)

        branchButton.isHidden = true
        branchButton.toolTip = PCodeTurnActionTooltips.branchFromHere
        branchButton.target = self
        branchButton.action = #selector(branchPressed)
        branchButton.layer?.cornerRadius = 5
        addSubview(branchButton)

        moreButton.isHidden = true
        moreButton.toolTip = PCodeTurnActionTooltips.moreActions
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
        if let btn = event.trackingArea?.userInfo?["button"] as? PCodeBlockActionButton {
            hoveredButton = btn
        }
        isButtonHovered = true
        applyButtonAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        if let btn = event.trackingArea?.userInfo?["button"] as? PCodeBlockActionButton,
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
        showsMoreButton = false
        turnActions = nil
        branchButton.isHidden = true
        branchButton.frame = .zero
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
        theme: PCodeTranscriptTheme,
        turnActions: PCodeTurnRowActions? = nil
    ) -> CGFloat {
        copyPayload = copyMarkdown
        self.turnActions = turnActions
        lastTheme = theme
        lastRowWidth = width

        showsBranchButton = turnActions?.onBranchFromHere != nil && turnActions?.isActiveHead == false
        showsMoreButton = turnActions?.onBuildMoreMenu != nil
        branchButton.isHidden = !showsBranchButton
        moreButton.isHidden = !showsMoreButton

        let isBusy = turnActions?.isBusy ?? false
        branchButton.isEnabled = showsBranchButton && !isBusy
        branchButton.toolTip = isBusy ? PCodeTurnActionTooltips.busyBranch : PCodeTurnActionTooltips.branchFromHere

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
                    button.alphaValue = 0.78
                } else if isRowHovered {
                    button.alphaValue = 0.72
                } else {
                    button.alphaValue = 0.35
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

// MARK: - Code Block Row (Header + Copy + Horizontal Scroll + Async Prism Highlighting)

final class PCodeCodeBlockView: NSView, PCodeTranscriptRowHosting {
    let itemKind: PCodeTranscriptItem.Kind = .codeBlock
    let scrollView = PCodeHorizontalBlockScrollView()
    let textView = PCodeTextKit2BlockView()
    private let headerView = NSView()
    private let languageLabel = NSTextField(labelWithString: "")
    private let copyButton = PCodeBlockActionButton(title: "Copy", symbol: "doc.on.doc")
    private let dividerLayer = CALayer()
    /// Blockquote bars for a card split out of a quote, drawn left of the card (outside its
    /// bounds) at the column edge, like `PCodeTextLayoutFragment`'s prose quote bars.
    private var quoteBarLayers: [CALayer] = []

    private var copyCode: String = ""
    private var highlightGeneration: UInt64 = 0
    private var highlightTask: Task<Void, Never>?
    private var lastTheme: PCodeTranscriptTheme?
    private var lastHighlightedCode: String?
    private var lastHighlightedLanguage: String?
    private var lastHighlightedAttr: NSAttributedString?
    private var lastHighlightedPalette: PCodeSyntaxPalette?

    var primaryTextView: PCodeTextKit2BlockView? { textView }
    var selectableTextLength: Int { textView.textContentStorage.attributedString?.length ?? 0 }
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

        copyButton.target = self
        copyButton.action = #selector(copyCodePressed)

        headerView.addSubview(languageLabel)
        headerView.addSubview(copyButton)
        addSubview(headerView)

        scrollView.documentView = textView
        addSubview(scrollView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        highlightTask?.cancel()
    }

    func setSelectedRange(_ range: NSRange?) {
        textView.selectedRange = range
    }

    func resetForTranscriptReuse() {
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
        scrollView.resetScrollOrigin()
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
    func setQuoteBars(depth: Int, columnOffset: CGFloat, extendAbove: CGFloat, extendBelow: CGFloat) {
        guard let layer else { return }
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
                x: -columnOffset + CGFloat(level) * PCodeMarkdownIndent.quoteStep,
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
            let color = NSColor.labelColor.withAlphaComponent(0.20).cgColor
            for bar in quoteBarLayers {
                bar.backgroundColor = color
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
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme,
        highlighter: any PCodeSyntaxHighlighter,
        documentView: PCodeTranscriptDocumentView?,
        selectedRange: NSRange?
    ) -> CGFloat {
        scrollView.transcriptDocumentView = documentView
        copyCode = fullCopyCode
        lastTheme = theme
        highlightTask?.cancel()
        highlightGeneration &+= 1
        let gen = highlightGeneration

        let codeFont = typography.codeNSFont(scale: typography.codeBlockScale)
        let lineHeight = typography.lineHeight(scale: typography.codeBlockScale)
        let palette = PCodeSyntaxPalette.make(background: theme.codeBackground, foreground: theme.foreground)

        let initialAttr: NSAttributedString
        let needsAsyncHighlight: Bool
        let isStreamingExtension: Bool
        if let cached = highlighter.cachedTokens(code: code, language: language) {
            let styled = PCodePrismSyntaxHighlighter.attributedString(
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
            combined.append(PCodePrismSyntaxHighlighter.plainAttributedString(
                code: suffix,
                font: codeFont,
                foreground: theme.foreground,
                lineHeight: lineHeight))
            initialAttr = combined
            needsAsyncHighlight = true
            isStreamingExtension = true
        } else {
            initialAttr = PCodePrismSyntaxHighlighter.plainAttributedString(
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
            languageLabel.stringValue = (language?.isEmpty == false) ? (language ?? "") : "code"
            languageLabel.font = typography.codeNSFont(scale: 0.78, weight: .medium)
            languageLabel.textColor = theme.secondaryForeground
            languageLabel.sizeToFit()
            languageLabel.frame = CGRect(
                x: horizontalPad,
                y: floor((headerH - languageLabel.frame.height) * 0.5),
                width: max(40, width - 90),
                height: languageLabel.frame.height)

            effectiveAppearance.performAsCurrentDrawingAppearance {
                copyButton.applyTheme(foreground: theme.secondaryForeground, background: .clear)
            }
            let btnW = max(54, copyButton.frame.width + 8)
            copyButton.frame = CGRect(
                x: max(horizontalPad, width - btnW - 8),
                y: floor((headerH - 20) * 0.5),
                width: btnW,
                height: 20)
            dividerLayer.frame = CGRect(x: 0, y: headerH - 1, width: width, height: 1)
        }

        scrollView.frame = CGRect(
            x: horizontalPad,
            y: headerH + verticalPad,
            width: contentWidth,
            height: textHeight)

        let totalHeight = headerH + textHeight + verticalPad * 2
        applyLayerColors()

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
                    let styled = PCodePrismSyntaxHighlighter.attributedString(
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
    }

    /// Horizontal padding inside a code card around its text.
    static let textInsetX: CGFloat = 12
    /// Room past the widest line, so the last glyph never sits on the card's scroll edge.
    static let lineSlack: CGFloat = 12

    /// Card width that shows every line of `code` without scrolling sideways. Diff cards
    /// share the same insets, so they size their patch text with this too.
    static func naturalWidth(code: String, typography: PCodeTypographySnapshot) -> CGFloat {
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
}

// MARK: - Table Block Row (Horizontal Scroll + 1px Hairline Grid)

private final class PCodeTableGridView: NSView {
    struct CellLayout {
        let attributed: NSAttributedString
        let alignment: PCodeMarkdownTable.Alignment
    }

    /// One cell laid out with TextKit at its drawn width, so clicks and drags can be mapped to
    /// characters, and where its text sits in the table's `plainText` (the selection space).
    final class CellText {
        let storage: NSTextStorage
        let layoutManager = NSLayoutManager()
        let container: NSTextContainer
        let plainStart: Int
        let plainLength: Int

        init(_ attributed: NSAttributedString, width: CGFloat, plainStart: Int, plainLength: Int) {
            storage = NSTextStorage(attributedString: attributed)
            container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
            container.lineFragmentPadding = 0
            layoutManager.addTextContainer(container)
            storage.addLayoutManager(layoutManager)
            self.plainStart = plainStart
            self.plainLength = plainLength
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

        /// The allowed link strictly under `point` relative to the text's origin.
        func linkURL(at point: CGPoint) -> URL? {
            guard storage.length > 0 else { return nil }
            let glyph = layoutManager.glyphIndex(for: point, in: container, fractionOfDistanceThroughGlyph: nil)
            let glyphRect = layoutManager.boundingRect(
                forGlyphRange: NSRange(location: glyph, length: 1), in: container)
            guard glyphRect.contains(point) else { return nil }
            let index = layoutManager.characterIndexForGlyph(at: glyph)
            guard index < storage.length else { return nil }
            let raw = storage.attribute(.link, at: index, effectiveRange: nil)
            let url = (raw as? URL) ?? (raw as? String).flatMap(URL.init(string:))
            guard let url, PCodeTranscriptMarkdown.isAllowedLinkURL(url) || PCodePathLink.isMarker(url)
            else { return nil }
            return url
        }
    }

    var columnWidths: [CGFloat] = []
    var rowHeights: [CGFloat] = []
    var cells: [[CellText]] = []
    var hasHeader = false
    var headerFill: NSColor = .clear
    var gridColor: NSColor = .separatorColor
    var selectedRange: NSRange?

    static let cellPadX: CGFloat = 10
    static let cellPadY: CGFloat = 7

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, !rowHeights.isEmpty else { return }
        ctx.saveGState()
        defer { ctx.restoreGState() }

        let totalWidth = columnWidths.reduce(0, +)
        let totalHeight = rowHeights.reduce(0, +)

        if hasHeader, let firstH = rowHeights.first {
            ctx.setFillColor(headerFill.cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: totalWidth, height: firstH))
        }

        var y: CGFloat = 0
        for (rowIdx, row) in cells.enumerated() {
            let h = rowHeights[rowIdx]
            var x: CGFloat = 0
            for (colIdx, width) in columnWidths.enumerated() {
                if colIdx < row.count {
                    let cell = row[colIdx]
                    let drawRect = CGRect(
                        x: x + Self.cellPadX,
                        y: y + Self.cellPadY,
                        width: max(1, width - Self.cellPadX * 2),
                        height: max(1, h - Self.cellPadY * 2))
                    if drawRect.intersects(dirtyRect) {
                        draw(cell, at: drawRect.origin, in: ctx)
                    }
                }
                x += width
            }
            y += h
        }

        ctx.setFillColor(gridColor.cgColor)
        let px: CGFloat = 1.0 / (window?.backingScaleFactor ?? 2.0)

        var rowY: CGFloat = 0
        for (idx, h) in rowHeights.enumerated() {
            rowY += h
            if idx < rowHeights.count - 1 {
                ctx.fill(CGRect(x: 0, y: rowY - px, width: totalWidth, height: px))
            }
        }
        var colX: CGFloat = 0
        for (idx, w) in columnWidths.enumerated() {
            colX += w
            if idx < columnWidths.count - 1 {
                ctx.fill(CGRect(x: colX - px, y: 0, width: px, height: totalHeight))
            }
        }
    }

    private func draw(_ cell: CellText, at origin: CGPoint, in ctx: CGContext) {
        let layoutManager = cell.layoutManager
        if let range = selectedRange, let local = cell.localRange(of: range) {
            ctx.setFillColor(NSColor.selectedTextBackgroundColor.cgColor)
            let glyphs = layoutManager.glyphRange(forCharacterRange: local, actualCharacterRange: nil)
            layoutManager.enumerateEnclosingRects(
                forGlyphRange: glyphs,
                withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                in: cell.container
            ) { rect, _ in
                ctx.fill(rect.offsetBy(dx: origin.x, dy: origin.y))
            }
        }
        let all = layoutManager.glyphRange(for: cell.container)
        layoutManager.drawGlyphs(forGlyphRange: all, at: origin)
    }

    /// The cell under `point`, clamped to the nearest row and column, and its text origin.
    private func cell(near point: CGPoint) -> (cell: CellText, origin: CGPoint)? {
        guard !cells.isEmpty, !columnWidths.isEmpty else { return nil }
        let (row, y) = Self.span(containing: point.y, in: rowHeights)
        let (col, x) = Self.span(containing: point.x, in: columnWidths)
        guard row < cells.count, col < cells[row].count else { return nil }
        return (cells[row][col], CGPoint(x: x + Self.cellPadX, y: y + Self.cellPadY))
    }

    /// The index of the span holding `position` among consecutive `sizes` (clamped to the
    /// last), and where that span starts.
    private static func span(containing position: CGFloat, in sizes: [CGFloat]) -> (index: Int, start: CGFloat) {
        var start: CGFloat = 0
        for (idx, size) in sizes.enumerated() {
            if position < start + size || idx == sizes.count - 1 { return (idx, start) }
            start += size
        }
        return (0, 0)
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
        return PCodePathLink.resolvedLinkURL(url, in: self)
    }
}

final class PCodeTableBlockView: NSView, PCodeTranscriptRowHosting {
    let itemKind: PCodeTranscriptItem.Kind = .table
    let scrollView = PCodeHorizontalBlockScrollView()
    private let gridView = PCodeTableGridView()
    private var plainLength: Int = 0
    private var lastTheme: PCodeTranscriptTheme?

    var primaryTextView: PCodeTextKit2BlockView? { nil }
    var selectableTextLength: Int { plainLength }
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        scrollView.documentView = gridView
        addSubview(scrollView)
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
        }
    }

    func selectionOffset(at point: CGPoint) -> Int? {
        gridView.plainOffset(at: gridView.convert(point, from: self), plainLength: plainLength)
    }

    func linkURL(at point: CGPoint) -> URL? {
        gridView.linkURL(at: gridView.convert(point, from: self))
    }

    func resetForTranscriptReuse() {
        setHovered(false)
        setSelectedRange(nil)
        setCurtainRevealProgress(nil)
        layer?.removeAllAnimations()
        scrollView.resetScrollOrigin()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyLayerColors()
    }

    /// `naturalColumnWidths` is `Self.naturalColumnWidths(table:typography:theme:)`, which
    /// the transcript caches per revision; it is recomputed here only if it doesn't fit.
    func configure(
        table: PCodeMarkdownTable,
        width: CGFloat,
        naturalColumnWidths: [CGFloat],
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme,
        documentView: PCodeTranscriptDocumentView?,
        selectedRange: NSRange?
    ) -> CGFloat {
        scrollView.transcriptDocumentView = documentView
        lastTheme = theme
        plainLength = (table.plainText as NSString).length

        let colCount = max(table.headers.count, table.rows.map(\.count).max() ?? 0)
        guard colCount > 0 else { return 0 }

        let hasHeader = !table.headers.isEmpty
        let allRows = Self.cellRows(table, colCount: colCount, typography: typography, theme: theme)
        var colWidths = naturalColumnWidths.count == colCount
            ? naturalColumnWidths
            : Self.naturalColumnWidths(allRows, colCount: colCount)
        let naturalTotal = colWidths.reduce(0, +)
        if naturalTotal < width && naturalTotal > 0 {
            let scale = width / naturalTotal
            colWidths = colWidths.map { floor($0 * scale) }
            if let last = colWidths.indices.last {
                colWidths[last] += width - colWidths.reduce(0, +)
            }
        }

        var rowHeights: [CGFloat] = []
        rowHeights.reserveCapacity(allRows.count)
        for row in allRows {
            var maxH: CGFloat = ceil(typography.lineHeight(scale: 0.92))
            for (c, cell) in row.enumerated() {
                let textW = max(1, colWidths[c] - PCodeTableGridView.cellPadX * 2)
                let h = cell.attributed.boundingRect(
                    with: CGSize(width: textW, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading]).height
                if h > maxH { maxH = ceil(h) }
            }
            rowHeights.append(maxH + PCodeTableGridView.cellPadY * 2)
        }

        let totalW = colWidths.reduce(0, +)
        let totalH = rowHeights.reduce(0, +)

        gridView.columnWidths = colWidths
        gridView.rowHeights = rowHeights
        gridView.cells = Self.cellTexts(table, rows: allRows, columnWidths: colWidths)
        gridView.hasHeader = hasHeader
        gridView.selectedRange = (selectedRange?.length ?? 0) > 0 ? selectedRange : nil
        gridView.frame = CGRect(x: 0, y: 0, width: totalW, height: totalH)

        applyLayerColors()
        gridView.needsDisplay = true
        scrollView.frame = CGRect(x: 0, y: 0, width: width, height: totalH)
        return totalH
    }

    /// Column widths before the table stretches to fill its row: each column fits its
    /// widest cell, between 68pt and 320pt (longer cells wrap). Their sum is the table's
    /// natural width.
    static func naturalColumnWidths(
        table: PCodeMarkdownTable,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme
    ) -> [CGFloat] {
        let colCount = max(table.headers.count, table.rows.map(\.count).max() ?? 0)
        guard colCount > 0 else { return [] }
        let rows = cellRows(table, colCount: colCount, typography: typography, theme: theme)
        return naturalColumnWidths(rows, colCount: colCount)
    }

    /// The header row (if any) and body rows, each padded to `colCount` cells.
    private static func cellRows(
        _ table: PCodeMarkdownTable,
        colCount: Int,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme
    ) -> [[PCodeTableGridView.CellLayout]] {
        let header = table.headers.isEmpty ? [] : [(table.headers, true)]
        return (header + table.rows.map { ($0, false) }).map { cells, isHeader in
            buildRow(
                cells, alignments: table.alignments, colCount: colCount,
                isHeader: isHeader, typography: typography, theme: theme)
        }
    }

    /// Lays out each rendered cell at its column's text width, recording where its text sits
    /// in `table.plainText` (cells joined by tabs, rows by newlines), so a point in the grid
    /// maps to a selection offset. Padding cells past a short row's end sit at that row's end.
    private static func cellTexts(
        _ table: PCodeMarkdownTable,
        rows: [[PCodeTableGridView.CellLayout]],
        columnWidths: [CGFloat]
    ) -> [[PCodeTableGridView.CellText]] {
        let sourceRows = (table.headers.isEmpty ? [] : [table.headers]) + table.rows
        var lineStart = 0
        return zip(sourceRows, rows).map { source, rendered in
            let lengths = source.map { ($0.plainText as NSString).length }
            let lineLength = lengths.reduce(0, +) + max(0, lengths.count - 1)
            var start = lineStart
            let texts = rendered.enumerated().map { col, layout in
                let width = max(1, columnWidths[col] - PCodeTableGridView.cellPadX * 2)
                let length = col < lengths.count ? lengths[col] : 0
                let cellStart = col < lengths.count ? start : lineStart + lineLength
                if col < lengths.count { start += length + 1 }
                return PCodeTableGridView.CellText(
                    layout.attributed, width: width, plainStart: cellStart, plainLength: length)
            }
            lineStart += lineLength + 1
            return texts
        }
    }

    private static func naturalColumnWidths(
        _ rows: [[PCodeTableGridView.CellLayout]],
        colCount: Int
    ) -> [CGFloat] {
        var colWidths = Array(repeating: CGFloat(68), count: colCount)
        for row in rows {
            for (c, cell) in row.enumerated() {
                let measured = cell.attributed.boundingRect(
                    with: CGSize(width: 320 - PCodeTableGridView.cellPadX * 2, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading]).width
                let w = min(320, max(68, ceil(measured) + PCodeTableGridView.cellPadX * 2 + 4))
                if w > colWidths[c] { colWidths[c] = w }
            }
        }
        return colWidths
    }

    private func applyLayerColors() {
        guard let theme = lastTheme else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            gridView.headerFill = theme.toolBackground
            gridView.gridColor = theme.foreground.withAlphaComponent(theme.isDark ? 0.14 : 0.16)
            layer?.backgroundColor = theme.background.cgColor
            layer?.cornerRadius = 8
            layer?.borderWidth = 1
            layer?.borderColor = theme.foreground.withAlphaComponent(theme.isDark ? 0.14 : 0.16).cgColor
            layer?.masksToBounds = true
        }
    }

    private static func buildRow(
        _ cells: [PCodeMarkdownTableCell],
        alignments: [PCodeMarkdownTable.Alignment],
        colCount: Int,
        isHeader: Bool,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme
    ) -> [PCodeTableGridView.CellLayout] {
        (0..<colCount).map { idx in
            let raw = idx < cells.count ? cells[idx].markdown : ""
            let align = idx < alignments.count ? alignments[idx] : .left
            let attr = NSMutableAttributedString(attributedString: PCodeTranscriptMarkdown.attributedString(
                forInlineCell: raw,
                typography: typography,
                theme: theme,
                scale: 0.92,
                weight: isHeader ? typography.weight.nsEmphasisWeight : nil))
            let style = NSMutableParagraphStyle()
            style.minimumLineHeight = typography.lineHeight(scale: 0.92)
            style.maximumLineHeight = typography.lineHeight(scale: 0.92)
            switch align {
            case .left: style.alignment = .left
            case .center: style.alignment = .center
            case .right: style.alignment = .right
            }
            if attr.length > 0 {
                attr.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: attr.length))
            }
            return PCodeTableGridView.CellLayout(attributed: attr, alignment: align)
        }
    }
}

// MARK: - Native Swift Running Spinner (CoreAnimation GPU Arc)

/// Crisp 12x12pt CoreAnimation spinning arc indicator for running tool calls and
/// live edit previews. Animates smoothly on the GPU without timers or Kitty spinners.
final class PCodeRunningSpinnerView: NSView {
    private static let animationKey = "pcode.spinner.rotation"
    private let spinnerContainer = CALayer()
    private let trackLayer = CAShapeLayer()
    private let arcLayer = CAShapeLayer()
    private var lastAccentColor: NSColor = .controlAccentColor
    private var animationController: PCodeRepeatingAnimationController?
    private var isAnimating = false

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        trackLayer.fillColor = nil
        trackLayer.lineWidth = 1.6
        arcLayer.fillColor = nil
        arcLayer.lineWidth = 1.6
        arcLayer.lineCap = .round
        arcLayer.strokeStart = 0
        arcLayer.strokeEnd = 0.68
        spinnerContainer.addSublayer(trackLayer)
        spinnerContainer.addSublayer(arcLayer)
        layer?.addSublayer(spinnerContainer)

        animationController = PCodeRepeatingAnimationController(
            layer: spinnerContainer,
            key: Self.animationKey,
            activeFrameRate: CAFrameRateRange(minimum: 10, maximum: 30, preferred: 30),
            inactiveFrameRate: CAFrameRateRange(minimum: 5, maximum: 10, preferred: 10),
            respectsReduceMotion: false,
            makeAnimation: { _ in
                let spin = CABasicAnimation(keyPath: "transform.rotation.z")
                spin.fromValue = 0
                spin.toValue = Double.pi * 2
                spin.duration = 0.85
                spin.repeatCount = .infinity
                spin.isRemovedOnCompletion = false
                spin.beginTime = 0
                spin.timeOffset = CACurrentMediaTime().truncatingRemainder(dividingBy: 0.85)
                return spin
            }
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        let controller = animationController
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                controller?.detach()
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateBackingScale()
        animationController?.attach(to: window)
    }

    override func layout() {
        super.layout()
        updatePaths()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateBackingScale()
    }

    private func updateBackingScale() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        spinnerContainer.contentsScale = scale
        trackLayer.contentsScale = scale
        arcLayer.contentsScale = scale
        CATransaction.commit()
    }

    func startAnimating(color: NSColor) {
        lastAccentColor = color
        applyColors()
        updatePaths()
        isAnimating = true
        animationController?.setRequested(true)
    }

    func stopAnimating() {
        isAnimating = false
        animationController?.setRequested(false)
    }

    private func updatePaths() {
        updateBackingScale()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        spinnerContainer.frame = bounds
        let side = min(bounds.width, bounds.height)
        let radius = max(1, (side - 2.0) * 0.5)
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let path = CGMutablePath()
        path.addArc(center: center, radius: radius, startAngle: -.pi / 2, endAngle: .pi * 1.5, clockwise: false)
        trackLayer.frame = bounds
        trackLayer.path = path
        arcLayer.frame = bounds
        arcLayer.path = path
        CATransaction.commit()
    }

    private func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            trackLayer.strokeColor = lastAccentColor.withAlphaComponent(0.20).cgColor
            arcLayer.strokeColor = lastAccentColor.cgColor
            CATransaction.commit()
        }
    }
}

// MARK: - Tool Card Row (Compact Pill + Optional Expandable Detail)

final class PCodeToolCardView: NSView, PCodeTranscriptRowHosting {
    let itemKind: PCodeTranscriptItem.Kind = .tool
    let textView = PCodeTextKit2BlockView()
    private let iconView = NSImageView()
    private let spinnerView = PCodeRunningSpinnerView()
    let headerTapButton = PCodeDisclosureHeaderButton()
    let elapsedLabel = NSTextField(labelWithString: "")
    private let copyButton = PCodeBlockActionButton(title: "Copy", symbol: "doc.on.doc")
    private let inspectButton = NSButton()
    private let toggleButton = NSButton()
    private let bottomCollapseButton = NSButton()
    private let bottomDivider = CALayer()
    let delegateAccentRail = CALayer()
    private var onToggle: (() -> Void)?
    private var onInspect: (() -> Void)?
    private var lastTheme: PCodeTranscriptTheme?
    private var lastIsExpanded = false
    private var lastHovered = false
    private var lastStackPosition: PCodeToolStackPosition = .standalone
    private var currentCall: PCodePeekToolCall?
    private var textToCopy = ""

    var primaryTextView: PCodeTextKit2BlockView? { textView }
    var selectableTextLength: Int { textView.textContentStorage.attributedString?.length ?? 0 }
    override var isFlipped: Bool { true }

    private static let headerHeight: CGFloat = 26
    /// An expanded card's header takes clicks only on its first text line, so line 2 (the
    /// command) starts selections normally.
    private static let expandedHeaderHitHeight: CGFloat = 18
    private static let bottomCollapseBarHeight: CGFloat = 24

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        delegateAccentRail.isHidden = true
        delegateAccentRail.zPosition = 5
        layer?.addSublayer(delegateAccentRail)
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)
        spinnerView.isHidden = true
        addSubview(spinnerView)
        addSubview(textView)

        elapsedLabel.isEditable = false
        elapsedLabel.isSelectable = false
        elapsedLabel.drawsBackground = false
        elapsedLabel.isBezeled = false
        elapsedLabel.alignment = .right
        elapsedLabel.isHidden = true
        addSubview(elapsedLabel)

        // Above the text and duration, below the copy/inspect/chevron buttons.
        headerTapButton.target = self
        headerTapButton.action = #selector(togglePressed)
        addSubview(headerTapButton)

        copyButton.target = self
        copyButton.action = #selector(copyPressed)
        copyButton.isHidden = true
        addSubview(copyButton)

        inspectButton.isBordered = false
        inspectButton.title = ""
        inspectButton.target = self
        inspectButton.action = #selector(inspectPressed)
        inspectButton.toolTip = "Open in Inspector"
        inspectButton.isHidden = true
        addSubview(inspectButton)

        toggleButton.isBordered = false
        toggleButton.title = ""
        toggleButton.target = self
        toggleButton.action = #selector(togglePressed)
        addSubview(toggleButton)

        layer?.addSublayer(bottomDivider)
        bottomDivider.isHidden = true

        bottomCollapseButton.isBordered = false
        bottomCollapseButton.bezelStyle = .inline
        bottomCollapseButton.imagePosition = .imageLeading
        bottomCollapseButton.target = self
        bottomCollapseButton.action = #selector(togglePressed)
        bottomCollapseButton.isHidden = true
        addSubview(bottomCollapseButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setSelectedRange(_ range: NSRange?) {
        textView.selectedRange = range
    }

    func setHovered(_ hovered: Bool) {
        guard lastHovered != hovered else { return }
        lastHovered = hovered
        applyLayerColors(animated: true)
    }

    func resetForTranscriptReuse() {
        lastHovered = false
        lastStackPosition = .standalone
        setSelectedRange(nil)
        setCurtainRevealProgress(nil)
        primaryTextView?.inkSweepFrontier = nil
        layer?.removeAllAnimations()
        spinnerView.stopAnimating()
        spinnerView.isHidden = true
        iconView.isHidden = false
        elapsedLabel.isHidden = true
        elapsedLabel.stringValue = ""
        copyButton.cancelCopiedFlash()
        copyButton.isHidden = true
        inspectButton.isHidden = true
        onToggle = nil
        onInspect = nil
        currentCall = nil
        lastIsExpanded = false
        textToCopy = ""
        bottomCollapseButton.isHidden = true
        bottomDivider.isHidden = true
        delegateAccentRail.removeAllAnimations()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        delegateAccentRail.isHidden = true
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyLayerColors(animated: false)
    }

    /// Update the live elapsed clock in-place while a command is running (no document relayout).
    func updateLiveElapsed(now: Date = Date()) {
        guard let call = currentCall, call.isRunning else { return }
        if let text = call.liveElapsedText(now: now) {
            elapsedLabel.stringValue = text
            elapsedLabel.isHidden = false
        } else {
            elapsedLabel.stringValue = ""
            elapsedLabel.isHidden = true
        }
    }

    /// Number of lines in the expandable payload (output if present, otherwise multiline summary).
    static func expandableLineCount(for call: PCodePeekToolCall) -> Int {
        func countLines(_ raw: String) -> Int {
            var s = raw[...]
            if s.last?.isNewline == true {
                s = s.dropLast()
            }
            guard !s.isEmpty else { return 0 }
            return s.split(separator: "\n", omittingEmptySubsequences: false).count
        }
        if !call.output.isEmpty {
            return countLines(call.output)
        }
        let summary = call.summaryText
        if summary.contains("\n") {
            return countLines(summary)
        }
        return 0
    }

    /// A sub-agent stays visually active while either it or any of its nested calls is running.
    static func isEffectivelyRunning(_ call: PCodePeekToolCall) -> Bool {
        call.isRunning || (call.isDelegate && (call.nestedSummary?.runningCount ?? 0) > 0)
    }

    /// Settled, collapsed sub-agents and background shell jobs share the quiet visual weight
    /// of collapsed tool pills: no card fill at rest, muted outline mark, lighter regular text,
    /// while keeping the same single-line height as their running state.
    static func isQuiet(_ call: PCodePeekToolCall, isExpanded: Bool) -> Bool {
        !isExpanded && !isEffectivelyRunning(call) && (call.isDelegate || call.isBackgroundJob)
    }

    /// The last non-blank line a running shell-like call has printed, bounded for one row;
    /// nil for delegates, background jobs (whose height must stay a fixed single line), any
    /// other call, before output, or before the call has run long enough to be worth a
    /// second line (`PCodePeekToolCall.showsLiveOutput`).
    static func latestOutputLine(for call: PCodePeekToolCall, now: Date = Date()) -> String? {
        guard call.isRunning, call.isShellLike, !call.isDelegate, !call.isBackgroundJob,
              call.showsLiveOutput(now: now)
        else { return nil }
        guard let line = call.output.split(separator: "\n").last(where: {
            !$0.trimmingCharacters(in: .whitespaces).isEmpty
        }) else { return nil }
        let text = String(line).trimmingCharacters(in: .whitespaces)
        return text.count > 200 ? String(text.prefix(200)) + "…" : text
    }

    /// The settled row's mark: a muted outline check for settled sub-agents and background
    /// jobs (matching quiet tool pills), a filled check for regular tools, a delicate outline
    /// cross for a tool failure, or an outline exclamation for a non-zero exit.
    static func settledMark(for call: PCodePeekToolCall) -> (symbol: String, label: String, pointSize: CGFloat, weight: NSFont.Weight) {
        if call.failed { return ("xmark.circle", "Failed", 10, .regular) }
        if call.exitedNonZero { return ("exclamationmark.circle", "Exited \(call.exitCode ?? 0)", 10, .regular) }
        if call.isDelegate || call.isBackgroundJob {
            return ("checkmark.circle", call.isDelegate ? "Sub-agent completed" : "Succeeded", 9.5, .regular)
        }
        return ("checkmark.circle.fill", "Succeeded", 10, .medium)
    }

    /// Single source of truth for rendered tool card text (shared by drawing and copy).
    static func attributedText(
        for call: PCodePeekToolCall,
        isExpanded: Bool,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme,
        now: Date = Date()
    ) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let lineHeight = typography.lineHeight(scale: 0.84)
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = lineHeight
        style.maximumLineHeight = lineHeight
        style.lineBreakMode = isExpanded ? .byWordWrapping : .byTruncatingTail

        let summary = call.isJobWait ? call.jobSubjectText : call.summaryText
        let running = Self.isEffectivelyRunning(call)
        let quiet = Self.isQuiet(call, isExpanded: isExpanded)

        // Sub-agents render as one steady line when collapsed: live ticker while running,
        // quiet weight + tool count once settled (duration sits in the right-aligned column).
        if call.isDelegate && !isExpanded {
            let bodyFont = typography.codeNSFont(scale: 0.80)
            let headFont = quiet
                ? bodyFont
                : typography.codeNSFont(scale: 0.84, weight: typography.weight.nsEmphasisWeight)
            let headColor: NSColor
            if running {
                headColor = theme.accent
            } else if call.failed {
                headColor = theme.toolFailureForeground
            } else {
                headColor = theme.secondaryForeground.withAlphaComponent(0.92)
            }
            let sepAttrs: [NSAttributedString.Key: Any] = [
                .font: bodyFont,
                .foregroundColor: theme.secondaryForeground.withAlphaComponent(0.42),
                .paragraphStyle: style,
            ]
            out.append(NSAttributedString(
                string: call.displayName,
                attributes: [
                    .font: headFont,
                    .foregroundColor: headColor,
                    .paragraphStyle: style,
                ]))
            if !summary.isEmpty {
                let firstLine = summary.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? summary
                let clipped = firstLine.count > 120 ? String(firstLine.prefix(120)) + "…" : firstLine
                out.append(NSAttributedString(string: " · ", attributes: sepAttrs))
                out.append(NSAttributedString(
                    string: clipped,
                    attributes: [
                        .font: quiet ? bodyFont : typography.codeNSFont(scale: 0.84),
                        .foregroundColor: running
                            ? theme.foreground.withAlphaComponent(0.92)
                            : theme.secondaryForeground.withAlphaComponent(0.84),
                        .paragraphStyle: style,
                    ]))
            }
            if let nested = call.nestedSummary, nested.totalCount > 0 {
                if running {
                    if let ticker = nested.activeTicker, !ticker.isEmpty {
                        out.append(NSAttributedString(string: " · ", attributes: sepAttrs))
                        out.append(NSAttributedString(
                            string: ticker,
                            attributes: [
                                .font: bodyFont,
                                .foregroundColor: theme.secondaryForeground.withAlphaComponent(0.88),
                                .paragraphStyle: style,
                            ]))
                    }
                } else {
                    let countLabel = nested.totalCount == 1 ? "1 tool" : "\(nested.totalCount) tools"
                    out.append(NSAttributedString(string: " · ", attributes: sepAttrs))
                    out.append(NSAttributedString(
                        string: countLabel,
                        attributes: [
                            .font: bodyFont,
                            .foregroundColor: theme.secondaryForeground.withAlphaComponent(0.72),
                            .paragraphStyle: style,
                        ]))
                    if nested.failedCount > 0 {
                        out.append(NSAttributedString(string: " · ", attributes: sepAttrs))
                        out.append(NSAttributedString(
                            string: "\(nested.failedCount) failed",
                            attributes: [
                                .font: bodyFont,
                                .foregroundColor: theme.toolFailureForeground,
                                .paragraphStyle: style,
                            ]))
                    }
                }
            }
            return out
        }

        let rawDisplayName = call.displayName
        let isShellPrompt = rawDisplayName == "$"
        // Keep `"$"` for compact one-line commands; use `"shell"` when expanded (line 1 sits
        // above the command) or when no command/badge text is present yet.
        let displayName = (isShellPrompt && (isExpanded || (summary.isEmpty && call.asyncBadgeText == nil)))
            ? "shell"
            : rawDisplayName
        let nameColor: NSColor
        if running {
            nameColor = theme.accent
        } else if call.isDelegate {
            nameColor = call.failed
                ? theme.toolFailureForeground
                : theme.linkColor.withAlphaComponent(theme.isDark ? 0.92 : 0.88)
        } else if quiet {
            nameColor = call.failed
                ? theme.toolFailureForeground
                : theme.secondaryForeground.withAlphaComponent(0.92)
        } else {
            nameColor = theme.secondaryForeground
        }
        let nameFont = quiet
            ? typography.codeNSFont(scale: 0.80)
            : typography.codeNSFont(scale: 0.84, weight: typography.weight.nsEmphasisWeight)
        out.append(NSAttributedString(
            string: displayName,
            attributes: [
                .font: nameFont,
                .foregroundColor: nameColor,
                .paragraphStyle: style,
            ]))

        let leadSeparator = displayName == "$" ? " " : "  "
        if let badge = call.asyncBadgeText {
            let badgeColor = running
                ? theme.accent.withAlphaComponent(0.78)
                : theme.secondaryForeground.withAlphaComponent(0.68)
            out.append(NSAttributedString(
                string: leadSeparator + badge,
                attributes: [
                    .font: typography.codeNSFont(scale: 0.78, weight: .medium),
                    .foregroundColor: badgeColor,
                    .paragraphStyle: style,
                ]))
        }

        if isExpanded, call.isDelegate, let nested = call.nestedSummary, nested.totalCount > 0 {
            let countLabel = nested.totalCount == 1 ? "1 tool" : "\(nested.totalCount) tools"
            out.append(NSAttributedString(
                string: "  · \(countLabel)",
                attributes: [
                    .font: typography.codeNSFont(scale: 0.78),
                    .foregroundColor: theme.secondaryForeground.withAlphaComponent(0.72),
                    .paragraphStyle: style,
                ]))
            if nested.failedCount > 0 {
                out.append(NSAttributedString(
                    string: " · \(nested.failedCount) failed",
                    attributes: [
                        .font: typography.codeNSFont(scale: 0.78),
                        .foregroundColor: theme.toolFailureForeground,
                        .paragraphStyle: style,
                    ]))
            }
        }

        if !summary.isEmpty {
            let displaySummary: String
            if isExpanded {
                displaySummary = "\n" + summary
            } else {
                let firstLine = summary.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? summary
                let sep = call.asyncBadgeText != nil ? "  " : leadSeparator
                displaySummary = sep + (firstLine.count > 120 ? String(firstLine.prefix(120)) + "…" : firstLine)
            }
            let summaryColor: NSColor = call.isDelegate
                ? theme.foreground.withAlphaComponent(running ? 0.92 : 0.84)
                : theme.secondaryForeground.withAlphaComponent(running ? 0.95 : (quiet ? 0.78 : 0.85))
            out.append(NSAttributedString(
                string: displaySummary,
                attributes: [
                    .font: typography.codeNSFont(scale: quiet ? 0.80 : 0.84),
                    .foregroundColor: summaryColor,
                    .paragraphStyle: style,
                ]))
        }

        let exitTagCode: Int? = {
            guard !call.isRunning, let code = call.exitCode, code != 0 else { return nil }
            let marker = "exit \(code)"
            if summary.contains(marker) || (call.asyncBadgeText?.contains(marker) == true) {
                return nil
            }
            return code
        }()

        if isExpanded, !call.isRunning {
            if let code = exitTagCode {
                let exitColor = call.failed
                    ? theme.toolFailureForeground
                    : theme.secondaryForeground.withAlphaComponent(0.72)
                out.append(NSAttributedString(
                    string: "  · exit \(code)",
                    attributes: [
                        .font: typography.codeNSFont(scale: 0.78),
                        .foregroundColor: exitColor,
                        .paragraphStyle: style,
                    ]))
            }
        }

        if !isExpanded {
            let lineCount = expandableLineCount(for: call)
            if call.isRunning {
                let lines = lineCount == 1 ? "1 line" : "\(lineCount) lines"
                if let latest = latestOutputLine(for: call, now: now) {
                    // A running command's newest line, on a line of its own so a long
                    // command on the header can't push it (or the count) out of view:
                    // the stream is visible without expanding the card.
                    let liveStyle = (style.mutableCopy() as? NSMutableParagraphStyle) ?? style
                    liveStyle.paragraphSpacingBefore = 2
                    out.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: style]))
                    out.append(NSAttributedString(
                        string: "live · \(lines)  ",
                        attributes: [
                            .font: typography.codeNSFont(scale: 0.78),
                            .foregroundColor: theme.accent.withAlphaComponent(0.85),
                            .paragraphStyle: liveStyle,
                        ]))
                    out.append(NSAttributedString(
                        string: latest,
                        attributes: [
                            .font: typography.codeNSFont(scale: 0.80),
                            .foregroundColor: theme.foreground.withAlphaComponent(0.84),
                            .paragraphStyle: liveStyle,
                        ]))
                } else if lineCount > 0 {
                    out.append(NSAttributedString(
                        string: "  · \(lines)",
                        attributes: [
                            .font: typography.codeNSFont(scale: 0.78),
                            .foregroundColor: theme.accent.withAlphaComponent(0.85),
                            .paragraphStyle: style,
                        ]))
                }
            } else {
                if let code = exitTagCode {
                    let exitColor = call.failed
                        ? theme.toolFailureForeground
                        : theme.secondaryForeground.withAlphaComponent(0.72)
                    out.append(NSAttributedString(
                        string: "  · exit \(code)",
                        attributes: [
                            .font: typography.codeNSFont(scale: 0.78),
                            .foregroundColor: exitColor,
                            .paragraphStyle: style,
                        ]))
                }
                if lineCount > 0 {
                    let label = lineCount == 1 ? "1 line" : "\(lineCount) lines"
                    out.append(NSAttributedString(
                        string: "  · \(label)",
                        attributes: [
                            .font: typography.codeNSFont(scale: 0.78),
                            .foregroundColor: theme.secondaryForeground.withAlphaComponent(0.62),
                            .paragraphStyle: style,
                        ]))
                }
            }
        }

        // Lazy tool output rendering: only format/append output when expanded.
        if isExpanded {
            if !call.output.isEmpty && call.isDelegate {
                // A sub-agent's report is Markdown written for a reader, not tool output.
                out.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: style]))
                out.append(PCodeTranscriptMarkdown.attributedString(
                    forProse: call.output, typography: typography, theme: theme, scale: 0.92))
            } else if !call.output.isEmpty {
                out.append(NSAttributedString(
                    string: "\n" + call.output,
                    attributes: [
                        .font: typography.codeNSFont(scale: 0.80),
                        .foregroundColor: theme.foreground.withAlphaComponent(0.84),
                        .paragraphStyle: style,
                    ]))
            } else if call.isRunning {
                out.append(NSAttributedString(
                    string: "\nWaiting for output…",
                    attributes: [
                        .font: typography.codeNSFont(scale: 0.80),
                        .foregroundColor: theme.secondaryForeground.withAlphaComponent(0.58),
                        .paragraphStyle: style,
                    ]))
            }
        }
        return out
    }

    func configure(
        call: PCodePeekToolCall,
        isExpanded: Bool,
        attributedText: NSAttributedString,
        width: CGFloat,
        theme: PCodeTranscriptTheme,
        selectedRange: NSRange?,
        stackPosition: PCodeToolStackPosition = .standalone,
        onToggle: @escaping () -> Void,
        onInspect: (() -> Void)? = nil
    ) -> CGFloat {
        self.onToggle = onToggle
        self.onInspect = onInspect
        self.lastTheme = theme
        self.lastIsExpanded = isExpanded
        self.lastStackPosition = stackPosition
        // The same call going from running to settled: fade between the two looks.
        let settlesInPlace = currentCall.map { $0.id == call.id && Self.isEffectivelyRunning($0) } ?? false
        self.currentCall = call
        self.textToCopy = !call.output.isEmpty ? call.output : call.summaryText

        let canExpand = call.canExpand
        let showCopy = isExpanded && !textToCopy.isEmpty
        let showInspect = onInspect != nil

        let running = Self.isEffectivelyRunning(call)
        let quiet = Self.isQuiet(call, isExpanded: isExpanded)
        if settlesInPlace && !running {
            PCodeMotion.crossfadeSettle(self)
        }
        if running {
            iconView.isHidden = true
            spinnerView.isHidden = false
            spinnerView.startAnimating(color: theme.accent)
        } else {
            spinnerView.stopAnimating()
            spinnerView.isHidden = true
            iconView.isHidden = false
            let mark = Self.settledMark(for: call)
            let cfg = NSImage.SymbolConfiguration(pointSize: mark.pointSize, weight: mark.weight)
            iconView.image = NSImage(systemSymbolName: mark.symbol, accessibilityDescription: mark.label)?
                .withSymbolConfiguration(cfg)
            if call.failed {
                iconView.contentTintColor = theme.toolFailureForeground
            } else if call.exitedNonZero {
                iconView.contentTintColor = theme.secondaryForeground.withAlphaComponent(0.72)
            } else if quiet || call.isDelegate || call.isBackgroundJob {
                iconView.contentTintColor = theme.secondaryForeground.withAlphaComponent(0.60)
            } else {
                iconView.contentTintColor = theme.secondaryForeground.withAlphaComponent(0.8)
            }
        }

        // A call held in its running look after it finished shows the time it took.
        let showLiveElapsed = running && call.startedAt != nil && !call.isClockFrozen
        let settledElapsedText: String? = (running && !call.isClockFrozen) ? nil : call.formattedElapsed
        let showsElapsed = showLiveElapsed || settledElapsedText != nil
        let copyWidth: CGFloat = showCopy ? max(64, ceil(copyButton.frame.width)) : 0
        let inspectWidth: CGFloat = showInspect ? 20 : 0
        let headerHeight = Self.headerHeight

        // Secondary controls sit left of the shared duration column (see `PCodeToolRowColumns`).
        // Sub-agent cards reserve room for the 2.5pt left accent rail and wider `person.2` glyph.
        let leftPad: CGFloat = call.isDelegate ? 29 : 26
        let controlsMaxX = PCodeToolRowColumns.controlsMaxX(width: width, showsElapsed: showsElapsed)
        let inspectX = controlsMaxX - inspectWidth
        let copyX = inspectX - (showInspect ? 2 : 0) - copyWidth
        let textMaxX = copyX - (showCopy ? 4 : 0)
        let topPad: CGFloat = 5
        let bottomPad: CGFloat = 5
        let textWidth = max(1, textMaxX - leftPad)
        let textHeight = textView.configure(attributedText: attributedText, width: textWidth)
        textView.selectedRange = selectedRange
        textView.frame = CGRect(x: leftPad, y: topPad, width: textWidth, height: textHeight)

        let showBottomCollapse = canExpand && isExpanded
        let contentHeight = max(26, textHeight + topPad + bottomPad)
        let totalHeight = contentHeight + (showBottomCollapse ? Self.bottomCollapseBarHeight : 0)
        let iconX: CGFloat = call.isDelegate ? 10 : 9
        let iconWidth: CGFloat = call.isDelegate ? 13 : 12
        iconView.frame = CGRect(x: iconX, y: floor((headerHeight - 12) * 0.5), width: iconWidth, height: 12)
        spinnerView.frame = CGRect(x: iconX, y: floor((headerHeight - 12) * 0.5), width: 12, height: 12)
        let showRail = call.isDelegate && (running || isExpanded)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        delegateAccentRail.isHidden = !showRail
        if showRail {
            delegateAccentRail.frame = CGRect(x: 0, y: 0, width: 2.5, height: totalHeight)
        }
        CATransaction.commit()

        // Clicking anywhere on a collapsed pill (or the first header line of an expanded card)
        // toggles it; line 2+ (command & output body) stays plain text. A drag still selects.
        headerTapButton.isHidden = !canExpand
        if canExpand {
            // Expanded: the full 26pt band tints on hover, but only the top line takes clicks.
            headerTapButton.frame = CGRect(x: 0, y: 0, width: width, height: isExpanded ? headerHeight : contentHeight)
            headerTapButton.hitHeight = isExpanded ? Self.expandedHeaderHitHeight : nil
            headerTapButton.setAccessibilityLabel("\(isExpanded ? "Collapse" : "Expand") \(call.displayName)")
        }

        toggleButton.isHidden = !canExpand
        if canExpand {
            let chevron = isExpanded ? "chevron.down" : "chevron.right"
            toggleButton.image = NSImage(systemSymbolName: chevron, accessibilityDescription: isExpanded ? "Collapse" : "Expand")?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold))
            toggleButton.contentTintColor = theme.secondaryForeground
            toggleButton.frame = CGRect(x: width - 22, y: 3, width: 18, height: 20)
        }

        inspectButton.isHidden = !showInspect
        if showInspect {
            let symCfg = NSImage.SymbolConfiguration(pointSize: 10, weight: .medium)
            inspectButton.image = NSImage(systemSymbolName: "sidebar.right", accessibilityDescription: "Open in Inspector")?
                .withSymbolConfiguration(symCfg)
            inspectButton.toolTip = call.isDelegate
                ? "Open agent in Inspector"
                : (PCodeReadFileReference.isInspectableFileTool(call.name)
                    ? "Open file in Inspector"
                    : (call.isShellLike ? "Open command in Inspector" : "Open tool in Inspector"))
            inspectButton.contentTintColor = theme.secondaryForeground
            inspectButton.frame = CGRect(x: max(leftPad, inspectX), y: 3, width: inspectWidth, height: 20)
        }
        copyButton.isHidden = !showCopy
        if showCopy {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                copyButton.applyTheme(foreground: theme.secondaryForeground, background: .clear)
            }
            copyButton.frame = CGRect(x: max(leftPad, copyX), y: 3, width: copyWidth, height: 20)
        }

        let elapsedFrame = PCodeToolRowColumns.elapsedFrame(width: width, headerHeight: headerHeight)
        if showLiveElapsed {
            PCodeToolRowColumns.styleElapsedLabel(elapsedLabel, color: theme.accent.withAlphaComponent(0.85))
            elapsedLabel.frame = elapsedFrame
            updateLiveElapsed()
        } else if let settledElapsedText {
            elapsedLabel.stringValue = settledElapsedText
            PCodeToolRowColumns.styleElapsedLabel(
                elapsedLabel,
                color: running ? theme.accent.withAlphaComponent(0.85) : PCodeToolRowColumns.settledElapsedColor(theme))
            elapsedLabel.isHidden = false
            elapsedLabel.frame = elapsedFrame
        } else {
            elapsedLabel.isHidden = true
            elapsedLabel.stringValue = ""
        }

        bottomCollapseButton.isHidden = !showBottomCollapse
        bottomDivider.isHidden = !showBottomCollapse
        if showBottomCollapse {
            let lineCount = Self.expandableLineCount(for: call)
            let title: String
            if call.isRunning {
                title = lineCount > 1 ? " Collapse (streaming · \(lineCount) lines)" : " Collapse (streaming)"
            } else {
                title = lineCount > 1 ? " Collapse (\(lineCount) lines)" : " Collapse"
            }
            let symCfg = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
            bottomCollapseButton.image = NSImage(systemSymbolName: "chevron.up", accessibilityDescription: "Collapse")?
                .withSymbolConfiguration(symCfg)
            bottomCollapseButton.contentTintColor = theme.secondaryForeground
            bottomCollapseButton.attributedTitle = NSAttributedString(
                string: title,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                    .foregroundColor: theme.secondaryForeground,
                ])
            bottomCollapseButton.frame = CGRect(
                x: 8,
                y: contentHeight + 1,
                width: max(1, width - 16),
                height: Self.bottomCollapseBarHeight - 2)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            bottomDivider.frame = CGRect(x: 8, y: contentHeight, width: max(0, width - 16), height: 1)
            CATransaction.commit()
        }

        applyLayerColors(animated: false)
        return totalHeight
    }

    private func applyLayerColors(animated: Bool = false) {
        guard let theme = lastTheme else { return }
        let isDelegate = currentCall?.isDelegate == true
        let isFailed = currentCall?.failed == true
        let isRunning = currentCall.map(Self.isEffectivelyRunning) ?? false
        let isQuietRow = currentCall.map { Self.isQuiet($0, isExpanded: lastIsExpanded) } ?? false
        let bgColor: NSColor?
        let borderWidth: CGFloat
        let borderColor: NSColor?
        let railColor: NSColor?
        if isQuietRow {
            // Settled sub-agents and background shell jobs rest borderless with no card fill,
            // matching quiet tool pills while still lighting up on hover.
            railColor = nil
            bgColor = lastHovered ? theme.foreground.withAlphaComponent(theme.isDark ? 0.088 : 0.068) : nil
            borderWidth = 0
            borderColor = nil
        } else if isDelegate {
            let tintBase = isFailed ? theme.toolFailureForeground : theme.accent
            railColor = isFailed
                ? theme.toolFailureForeground.withAlphaComponent(0.82)
                : theme.accent.withAlphaComponent(isRunning
                    ? (theme.isDark ? 0.90 : 0.85)
                    : (theme.isDark ? 0.62 : 0.56))
            if lastIsExpanded {
                bgColor = tintBase.withAlphaComponent(theme.isDark ? 0.08 : 0.055)
                borderWidth = 1
                borderColor = tintBase.withAlphaComponent(theme.isDark ? 0.22 : 0.18)
            } else if lastHovered {
                bgColor = tintBase.withAlphaComponent(theme.isDark ? 0.145 : 0.105)
                borderWidth = 0
                borderColor = nil
            } else {
                bgColor = tintBase.withAlphaComponent(theme.isDark ? 0.095 : 0.068)
                borderWidth = 0
                borderColor = nil
            }
        } else {
            railColor = nil
            if lastIsExpanded {
                bgColor = theme.toolBackground
                borderWidth = 1
                borderColor = theme.foreground.withAlphaComponent(theme.isDark ? 0.09 : 0.08)
            } else if lastHovered {
                bgColor = theme.foreground.withAlphaComponent(theme.isDark ? 0.088 : 0.068)
                borderWidth = 0
                borderColor = nil
            } else {
                // Collapsed tool rows (running, settled, non-zero, or failed) share the same
                // soft borderless fill so transitioning from running to settled causes no border
                // flash or container shift, and non-zero/failed outcomes stay calm like Activity.
                bgColor = theme.foreground.withAlphaComponent(0.052)
                borderWidth = 0
                borderColor = nil
            }
        }

        // A collapsed row's whole fill already brightens on hover; an expanded card marks
        // just its clickable header line.
        let expandedHoverTint: NSColor?
        if lastIsExpanded && lastHovered {
            let tintBase = isFailed ? theme.toolFailureForeground : theme.accent
            expandedHoverTint = isDelegate
                ? tintBase.withAlphaComponent(theme.isDark ? 0.09 : 0.065)
                : theme.foreground.withAlphaComponent(theme.isDark ? 0.05 : 0.04)
        } else {
            expandedHoverTint = nil
        }
        headerTapButton.setHoverTint(
            expandedHoverTint,
            maskedCorners: [.layerMinXMinYCorner, .layerMaxXMinYCorner],
            animated: animated)

        let isBackgroundJob = currentCall?.isBackgroundJob == true
        let effectiveStack: PCodeToolStackPosition = (lastIsExpanded || isDelegate || isBackgroundJob || isQuietRow) ? .standalone : lastStackPosition
        effectiveAppearance.performAsCurrentDrawingAppearance {
            PCodeMotion.runLayerTransaction(animated: animated) {
                layer?.backgroundColor = bgColor?.cgColor
                layer?.cornerRadius = 6
                layer?.maskedCorners = effectiveStack.maskedCorners
                layer?.borderWidth = borderWidth
                layer?.borderColor = borderColor?.cgColor
                delegateAccentRail.backgroundColor = railColor?.cgColor
                bottomDivider.backgroundColor = theme.foreground.withAlphaComponent(theme.isDark ? 0.10 : 0.12).cgColor
            }
        }
    }

    @objc private func inspectPressed() {
        onInspect?()
    }

    @objc private func togglePressed() {
        onToggle?()
    }

    @objc private func copyPressed() {
        guard !textToCopy.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(textToCopy, forType: .string)
        copyButton.flashCopied()
    }
}

// MARK: - Tool Group Summary Row (Folded Consecutive Settled Tools & Edits)

/// Shared right-edge geometry for tool, diff and tool-group rows, so stacked rows put
/// their durations in one straight column whatever other controls a row shows.
/// The chevron slot is always reserved; the duration sits flush against it, and
/// secondary controls (copy, inspect, open file) go to the left of the duration.
enum PCodeToolRowColumns {
    static let chevronSlotWidth: CGFloat = 26
    static let elapsedWidth: CGFloat = 54
    static let elapsedHeight: CGFloat = 15
    static let elapsedGap: CGFloat = 4

    /// Duration label frame, vertically centred in a header of `headerHeight`.
    static func elapsedFrame(width: CGFloat, headerHeight: CGFloat) -> CGRect {
        CGRect(
            x: width - chevronSlotWidth - elapsedWidth,
            y: floor((headerHeight - elapsedHeight) * 0.5),
            width: elapsedWidth,
            height: elapsedHeight)
    }

    /// Right edge available to secondary controls (and the leading content beyond them).
    static func controlsMaxX(width: CGFloat, showsElapsed: Bool) -> CGFloat {
        width - chevronSlotWidth - (showsElapsed ? elapsedWidth + elapsedGap : 0)
    }

    static func styleElapsedLabel(_ label: NSTextField, color: NSColor) {
        label.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        label.textColor = color
        label.alignment = .right
    }

    static func settledElapsedColor(_ theme: PCodeTranscriptTheme) -> NSColor {
        theme.secondaryForeground.withAlphaComponent(0.58)
    }
}

/// Invisible hit target over a disclosure row's header: a click without a drag toggles
/// the row, as native disclosure rows do; the second click of a double-click doesn't
/// toggle it again, and a click on a link opens the link instead. Mouse events are forwarded to the transcript
/// document view, so a drag that starts on the header still makes a model-owned text
/// selection, and right-clicks get the transcript's context menu. Without a document
/// view (standalone or in tests) it behaves as a plain button. Being an `NSButton` keeps
/// it in the document view's hit-test pass-through list and gives it a button role and
/// press action for accessibility.
final class PCodeDisclosureHeaderButton: NSButton {
    /// Movement (in points) beyond which a press counts as a drag rather than a click.
    static let clickSlop: CGFloat = 3

    private var mouseDownLocation: NSPoint?
    private var isDragging = false
    private var isMultiClick = false
    /// The document view that took this press's mouseDown. Held for the whole gesture so a
    /// row unmounted mid-press still finishes the document's drag state on mouseUp.
    private weak var gestureDocument: PCodeTranscriptDocumentView?
    /// When set, only the top `hitHeight` points take clicks; the rest of the frame (still
    /// tinted on hover) passes clicks through to the text below.
    var hitHeight: CGFloat?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        title = ""
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private var transcriptDocumentView: PCodeTranscriptDocumentView? {
        var ancestor = superview
        while let current = ancestor {
            if let doc = current as? PCodeTranscriptDocumentView { return doc }
            ancestor = current.superview
        }
        return nil
    }

    /// The link under `point` (in this button's coordinates) in the enclosing row's text,
    /// using the same lookup the document view uses to open links on click.
    func linkURL(at point: NSPoint) -> URL? {
        var ancestor = superview
        while let current = ancestor {
            if let row = current as? PCodeTranscriptRowHosting {
                return row.linkURL(at: row.convert(point, from: self))
            }
            ancestor = current.superview
        }
        return nil
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        guard hit === self, let hitHeight else { return hit }
        let local = convert(point, from: superview)
        let fromTop = isFlipped ? local.y : bounds.height - local.y
        return fromTop <= hitHeight ? self : nil
    }

    /// Whether a press from `start` to `end` with `clickCount` is a toggle click.
    static func isToggleClick(from start: NSPoint, to end: NSPoint, clickCount: Int) -> Bool {
        clickCount <= 1 && hypot(end.x - start.x, end.y - start.y) <= clickSlop
    }

    /// Subtle header highlight; `nil` clears it.
    func setHoverTint(
        _ color: NSColor?,
        cornerRadius: CGFloat = 6,
        maskedCorners: CACornerMask = [],
        animated: Bool = false
    ) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            PCodeMotion.runLayerTransaction(animated: animated) {
                layer?.backgroundColor = color?.cgColor
                layer?.cornerRadius = cornerRadius
                layer?.maskedCorners = maskedCorners
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        gestureDocument = transcriptDocumentView
        guard let doc = gestureDocument else {
            super.mouseDown(with: event)
            return
        }
        mouseDownLocation = event.locationInWindow
        isDragging = false
        isMultiClick = event.clickCount > 1
        doc.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let doc = gestureDocument else {
            if mouseDownLocation == nil { super.mouseDragged(with: event) }
            return
        }
        if !isDragging, let start = mouseDownLocation,
           !Self.isToggleClick(from: start, to: event.locationInWindow, clickCount: 1) {
            isDragging = true
        }
        // Small jitter inside the slop is still a click: don't let it start a selection.
        if isDragging {
            doc.mouseDragged(with: event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let doc = gestureDocument else {
            if mouseDownLocation == nil { super.mouseUp(with: event) }
            mouseDownLocation = nil
            return
        }
        let start = mouseDownLocation
        // Toggle only if the row is still mounted in the same document (not recycled
        // mid-press). A click on a link opens it (the document view's mouseUp does that)
        // instead of toggling.
        let shouldToggle = !isDragging && !isMultiClick && transcriptDocumentView === doc && start.map {
            Self.isToggleClick(from: $0, to: event.locationInWindow, clickCount: event.clickCount)
        } == true && linkURL(at: convert(event.locationInWindow, from: nil)) == nil
        mouseDownLocation = nil
        isDragging = false
        isMultiClick = false
        gestureDocument = nil
        doc.mouseUp(with: event)
        if shouldToggle, let action {
            NSApp.sendAction(action, to: target, from: self)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        transcriptDocumentView?.menu(for: event) ?? super.menu(for: event)
    }
}

final class PCodeToolGroupCardView: NSView, PCodeTranscriptRowHosting {
    let itemKind: PCodeTranscriptItem.Kind = .toolGroup
    let textView = PCodeTextKit2BlockView()
    private let iconView = NSImageView()
    private let elapsedLabel = NSTextField(labelWithString: "")
    private let inspectButton = NSButton()
    private let chevronContainer = NSView()
    private let chevronView = NSImageView()
    private let tapButton = PCodeDisclosureHeaderButton()
    private let pulseLayer = CALayer()
    private var onToggle: (() -> Void)?
    private var onInspect: (() -> Void)?
    private var lastTheme: PCodeTranscriptTheme?
    private var lastIsExpanded = false
    private var lastHovered = false
    private var lastIsQuiet = false
    private var lastStackPosition: PCodeToolStackPosition = .standalone
    private var lastConfiguredGroupID: String?
    private var lastAbsorbPulse: UInt64 = 0
    private var hasConfigured = false

    var primaryTextView: PCodeTextKit2BlockView? { textView }
    var selectableTextLength: Int { textView.textContentStorage.attributedString?.length ?? 0 }
    override var isFlipped: Bool { true }

    static let rowHeight: CGFloat = 28
    /// Height of a quiet collapsed pill (`isQuiet`): a faint one-line marker, not a card.
    static let quietRowHeight: CGFloat = 22

    /// A collapsed group of finished calls (with no live preview row) draws as a faint
    /// marker: no fill at rest, lighter text and a muted icon. Failures keep their error
    /// tint, and active, windowed, or expanded groups keep the card look.
    static func isQuiet(_ payload: PCodeToolGroupPayload) -> Bool {
        !payload.isExpanded && payload.runningCount == 0 && payload.windowEntries.isEmpty
    }

    /// Top-level quiet pills compress to `quietRowHeight`. Settled nested groups keep
    /// `rowHeight` so restyling from card to quiet never alters their single-line height
    /// beneath already-settled content.
    static func usesQuietHeight(_ payload: PCodeToolGroupPayload) -> Bool {
        isQuiet(payload) && !payload.isNestedGroup
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true

        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)
        addSubview(textView)

        elapsedLabel.isEditable = false
        elapsedLabel.isSelectable = false
        elapsedLabel.drawsBackground = false
        elapsedLabel.isBezeled = false
        elapsedLabel.alignment = .right
        elapsedLabel.isHidden = true
        addSubview(elapsedLabel)

        chevronContainer.wantsLayer = true
        chevronView.imageScaling = .scaleProportionallyDown
        chevronView.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: "Toggle tool group")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold))
        chevronContainer.addSubview(chevronView)
        addSubview(chevronContainer)

        tapButton.target = self
        tapButton.action = #selector(togglePressed)
        addSubview(tapButton)

        inspectButton.isBordered = false
        inspectButton.title = ""
        inspectButton.imagePosition = .imageOnly
        inspectButton.target = self
        inspectButton.action = #selector(inspectPressed)
        inspectButton.isHidden = true
        addSubview(inspectButton)

        pulseLayer.opacity = 0
        pulseLayer.zPosition = 10
        layer?.addSublayer(pulseLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setSelectedRange(_ range: NSRange?) {
        textView.selectedRange = range
    }

    func setHovered(_ hovered: Bool) {
        guard lastHovered != hovered else { return }
        lastHovered = hovered
        inspectButton.isHidden = (onInspect == nil) || !hovered
        applyLayerColors(animated: true)
    }

    func resetForTranscriptReuse() {
        lastHovered = false
        lastStackPosition = .standalone
        lastConfiguredGroupID = nil
        lastAbsorbPulse = 0
        setSelectedRange(nil)
        setCurtainRevealProgress(nil)
        primaryTextView?.inkSweepFrontier = nil
        layer?.removeAllAnimations()
        pulseLayer.removeAllAnimations()
        pulseLayer.opacity = 0
        chevronContainer.layer?.removeAllAnimations()
        chevronContainer.layer?.transform = CATransform3DIdentity
        elapsedLabel.isHidden = true
        elapsedLabel.stringValue = ""
        inspectButton.isHidden = true
        onToggle = nil
        onInspect = nil
        lastIsExpanded = false
        hasConfigured = false
    }

    var hasInspectAction: Bool { onInspect != nil }

    func triggerInspect() {
        onInspect?()
    }

    @objc private func inspectPressed() {
        onInspect?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyLayerColors(animated: false)
    }

    /// Single source of truth for rendered tool group summary text (shared by drawing, copy, and Find).
    static func attributedText(
        for payload: PCodeToolGroupPayload,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme
    ) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let lineHeight = Self.lineHeight(typography)
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = lineHeight
        style.maximumLineHeight = lineHeight
        style.lineBreakMode = .byTruncatingTail

        let quiet = Self.isQuiet(payload)
        let headFont = quiet
            ? typography.codeNSFont(scale: 0.80)
            : typography.codeNSFont(scale: 0.82, weight: typography.weight.nsEmphasisWeight)
        let headColor = quiet
            ? theme.secondaryForeground.withAlphaComponent(0.92)
            : theme.foreground.withAlphaComponent(0.74)
        let categoryColor = theme.secondaryForeground.withAlphaComponent(quiet ? 0.72 : 0.88)
        let bodyFont = typography.codeNSFont(scale: 0.80)
        let sepAttrs: [NSAttributedString.Key: Any] = [
            .font: bodyFont,
            .foregroundColor: theme.secondaryForeground.withAlphaComponent(0.42),
            .paragraphStyle: style,
        ]

        let categories = payload.categoryCounts
        if categories.count == 1 {
            let cat = categories[0]
            out.append(NSAttributedString(
                string: "\(cat.count) \(cat.label)",
                attributes: [
                    .font: headFont,
                    .foregroundColor: headColor,
                    .paragraphStyle: style,
                ]))
            if payload.runningCount > 0 {
                out.append(NSAttributedString(string: " · ", attributes: sepAttrs))
                out.append(NSAttributedString(
                    string: "\(payload.runningCount) running",
                    attributes: [
                        .font: headFont,
                        .foregroundColor: theme.accent,
                        .paragraphStyle: style,
                    ]))
            }
        } else {
            let head = payload.totalCount == 1 ? "1 tool" : "\(payload.totalCount) tools"
            out.append(NSAttributedString(
                string: head,
                attributes: [
                    .font: headFont,
                    .foregroundColor: headColor,
                    .paragraphStyle: style,
                ]))
            if payload.runningCount > 0 {
                out.append(NSAttributedString(string: " · ", attributes: sepAttrs))
                out.append(NSAttributedString(
                    string: "\(payload.runningCount) running",
                    attributes: [
                        .font: headFont,
                        .foregroundColor: theme.accent,
                        .paragraphStyle: style,
                    ]))
            }

            if !categories.isEmpty {
                out.append(NSAttributedString(string: " · ", attributes: sepAttrs))
                for (idx, cat) in categories.enumerated() {
                    if idx > 0 {
                        out.append(NSAttributedString(string: " · ", attributes: sepAttrs))
                    }
                    out.append(NSAttributedString(
                        string: "\(cat.count) \(cat.label)",
                        attributes: [
                            .font: bodyFont,
                            .foregroundColor: categoryColor,
                            .paragraphStyle: style,
                        ]))
                }
            }
        }
        if payload.failedCount > 0 {
            out.append(NSAttributedString(string: " · ", attributes: sepAttrs))
            out.append(NSAttributedString(
                string: "\(payload.failedCount) failed",
                attributes: [
                    .font: bodyFont,
                    .foregroundColor: theme.toolFailureForeground,
                    .paragraphStyle: style,
                ]))
        }
        for entry in payload.windowEntries {
            out.append(NSAttributedString(string: "\n", attributes: sepAttrs))
            appendWindowRow(entry, to: out, font: bodyFont, style: style, theme: theme)
        }
        return out
    }

    /// Leading status icon for a tool group card: running, all-failed (subtle outline),
    /// mixed with retried/partial failures (calm neutral check), or all succeeded.
    static func iconSpec(
        for payload: PCodeToolGroupPayload,
        theme: PCodeTranscriptTheme
    ) -> (symbol: String, label: String, weight: NSFont.Weight, tint: NSColor) {
        if payload.runningCount > 0 {
            return ("circle.dotted", "Tools running", .medium, theme.accent)
        }
        if payload.failedCount > 0 {
            if payload.succeededCount == 0 {
                return ("xmark.circle", "Tools failed", .regular, theme.toolFailureForeground)
            }
            if isQuiet(payload) {
                return (
                    "checkmark.circle",
                    "Tools completed with failures",
                    .regular,
                    theme.secondaryForeground.withAlphaComponent(0.65)
                )
            }
            return (
                "checkmark.circle.fill",
                "Tools completed with failures",
                .medium,
                theme.secondaryForeground.withAlphaComponent(0.72)
            )
        }
        if isQuiet(payload) {
            return ("checkmark.circle", "Tools completed", .regular, theme.secondaryForeground.withAlphaComponent(0.6))
        }
        return (
            "checkmark.circle.fill",
            "Tools completed",
            .medium,
            NSColor.systemGreen.withAlphaComponent(theme.isDark ? 0.80 : 0.75)
        )
    }

    /// A window row's status glyph: running, failed, ran but exited non-zero, or ok.
    /// Tool failures and non-zero exits stay muted so nested calls read calmly.
    static func windowGlyph(for entry: PCodeToolGroupEntry, theme: PCodeTranscriptTheme) -> (String, NSColor) {
        if entry.isRunning { return ("◌", theme.accent) }
        if entry.failed { return ("✗", theme.toolFailureForeground) }
        if entry.exitedNonZero { return ("•", theme.secondaryForeground.withAlphaComponent(0.68)) }
        return ("✓", NSColor.systemGreen.withAlphaComponent(theme.isDark ? 0.80 : 0.75))
    }

    /// One window row: a status glyph, then the call on a single line. Every row must stay
    /// exactly one line, or the window's fixed height would clip it.
    private static func appendWindowRow(
        _ entry: PCodeToolGroupEntry,
        to out: NSMutableAttributedString,
        font: NSFont,
        style: NSParagraphStyle,
        theme: PCodeTranscriptTheme
    ) {
        let (glyph, glyphColor) = windowGlyph(for: entry, theme: theme)
        let name: String
        var detail: String
        switch entry.content {
        case .tool(let call):
            name = call.displayName
            detail = call.summaryText
            // Durations stay inline here on purpose: window rows share one text view, so
            // they can't use the right-aligned `PCodeToolRowColumns` label.
            if let elapsed = call.formattedElapsed { detail += "  \(elapsed)" }
        case .diff(let diff):
            name = diff.displayToolName
            detail = PCodeDiffCardView.summaryLine(for: diff)
            if detail.hasPrefix(name) { detail = String(detail.dropFirst(name.count)) }
            if let elapsed = diff.formattedElapsed { detail += "  \(elapsed)" }
        }
        let oneLine = detail
            .split(whereSeparator: \.isNewline)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        out.append(NSAttributedString(
            string: "\(glyph) ",
            attributes: [.font: font, .foregroundColor: glyphColor, .paragraphStyle: style]))
        out.append(NSAttributedString(
            string: name,
            attributes: [
                .font: font,
                .foregroundColor: theme.foreground.withAlphaComponent(0.84),
                .paragraphStyle: style,
            ]))
        if !oneLine.isEmpty {
            out.append(NSAttributedString(
                string: " \(oneLine)",
                attributes: [
                    .font: font,
                    .foregroundColor: theme.secondaryForeground.withAlphaComponent(0.88),
                    .paragraphStyle: style,
                ]))
        }
    }

    /// Height of a collapsed nested-call group showing `rowCount` live preview rows
    /// below the summary (`1` while active; settled groups use `rowHeight`).
    static func windowHeight(rowCount: Int, lineHeight: CGFloat) -> CGFloat {
        rowHeight + CGFloat(rowCount) * lineHeight + windowBottomPad
    }

    private static let windowBottomPad: CGFloat = 4

    /// Every line's height, clamped in `attributedText`; the window's fixed height relies on it.
    static func lineHeight(_ typography: PCodeTypographySnapshot) -> CGFloat {
        typography.lineHeight(scale: 0.84)
    }

    func configure(
        payload: PCodeToolGroupPayload,
        groupID: String = "",
        attributedText: NSAttributedString,
        width: CGFloat,
        lineHeight: CGFloat,
        theme: PCodeTranscriptTheme,
        selectedRange: NSRange?,
        stackPosition: PCodeToolStackPosition = .standalone,
        onToggle: @escaping () -> Void,
        onInspect: (() -> Void)? = nil,
        inspectTooltip: String? = nil
    ) -> CGFloat {
        let wasConfigured = hasConfigured
        let expansionChanged = wasConfigured && (lastIsExpanded != payload.isExpanded)
        let groupIdentity = groupID.isEmpty ? (payload.entries.first?.id ?? "") : groupID
        let shouldPulseAbsorb = wasConfigured
            && lastConfiguredGroupID == groupIdentity
            && payload.absorbPulse > lastAbsorbPulse
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        self.onToggle = onToggle
        self.onInspect = onInspect
        self.lastTheme = theme
        self.lastIsExpanded = payload.isExpanded
        self.lastStackPosition = stackPosition
        self.lastConfiguredGroupID = groupIdentity
        self.lastAbsorbPulse = payload.absorbPulse
        self.hasConfigured = true
        let quiet = Self.isQuiet(payload)
        self.lastIsQuiet = quiet

        let icon = Self.iconSpec(for: payload, theme: theme)
        let cfg = NSImage.SymbolConfiguration(pointSize: quiet ? 9.5 : 10.5, weight: icon.weight)
        iconView.image = NSImage(systemSymbolName: icon.symbol, accessibilityDescription: icon.label)?
            .withSymbolConfiguration(cfg)
        iconView.contentTintColor = icon.tint

        let elapsedText = payload.formattedTotalElapsed
        let inspectWidth: CGFloat = onInspect != nil ? 20 : 0
        let controlsMaxX = PCodeToolRowColumns.controlsMaxX(width: width, showsElapsed: elapsedText != nil)
        let inspectX = controlsMaxX - inspectWidth

        let leftPad: CGFloat = 26
        let compactHeight = Self.usesQuietHeight(payload)
        let topPad: CGFloat = compactHeight ? 3 : 5
        let bottomPad: CGFloat = compactHeight ? 3 : 5
        let textWidth = max(1, inspectX - (inspectWidth > 0 ? 2 : 0) - leftPad)
        let measuredHeight = textView.configure(attributedText: attributedText, width: textWidth)
        textView.selectedRange = selectedRange
        let windowRowCount = payload.windowEntries.count
        let totalHeight: CGFloat
        let textHeight: CGFloat
        let textY: CGFloat
        if windowRowCount > 0 {
            // Fixed by row count, never by measured text, so a long call can't resize it.
            totalHeight = Self.windowHeight(rowCount: windowRowCount, lineHeight: lineHeight)
            textHeight = CGFloat(windowRowCount + 1) * lineHeight
            textY = floor((Self.rowHeight - lineHeight) * 0.5)
        } else {
            totalHeight = max(compactHeight ? Self.quietRowHeight : Self.rowHeight, measuredHeight + topPad + bottomPad)
            textHeight = measuredHeight
            textY = floor((totalHeight - textHeight) * 0.5)
        }
        textView.frame = CGRect(x: leftPad, y: textY, width: textWidth, height: textHeight)
        // Controls line up with the summary row, which is the whole card unless windowed.
        let headerHeight = windowRowCount > 0 ? Self.rowHeight : totalHeight

        iconView.frame = CGRect(x: 9, y: floor((headerHeight - 12) * 0.5), width: 12, height: 12)

        if onInspect != nil {
            let symCfg = NSImage.SymbolConfiguration(pointSize: 10, weight: .medium)
            inspectButton.image = NSImage(systemSymbolName: "sidebar.right", accessibilityDescription: "Show in Activity")?
                .withSymbolConfiguration(symCfg)
            inspectButton.toolTip = inspectTooltip ?? "Show in Activity"
            inspectButton.contentTintColor = theme.secondaryForeground
            inspectButton.frame = CGRect(
                x: max(leftPad, inspectX),
                y: floor((headerHeight - 20) * 0.5),
                width: inspectWidth,
                height: 20)
            inspectButton.isHidden = !lastHovered
        } else {
            inspectButton.isHidden = true
        }

        if let elapsedText {
            elapsedLabel.stringValue = elapsedText
            PCodeToolRowColumns.styleElapsedLabel(elapsedLabel, color: PCodeToolRowColumns.settledElapsedColor(theme))
            elapsedLabel.isHidden = false
            elapsedLabel.frame = PCodeToolRowColumns.elapsedFrame(width: width, headerHeight: headerHeight)
        } else {
            elapsedLabel.isHidden = true
            elapsedLabel.stringValue = ""
        }

        chevronView.contentTintColor = theme.secondaryForeground.withAlphaComponent(quiet ? 0.6 : 0.85)
        let chevSize: CGFloat = 16
        let chevOrigin = CGPoint(x: width - 22, y: floor((headerHeight - chevSize) * 0.5))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        chevronContainer.frame = CGRect(origin: chevOrigin, size: CGSize(width: chevSize, height: chevSize))
        chevronView.frame = chevronContainer.bounds
        pulseLayer.frame = CGRect(x: 0, y: 0, width: width, height: totalHeight)
        CATransaction.commit()
        updateChevronRotation(isExpanded: payload.isExpanded, animated: expansionChanged)

        tapButton.frame = CGRect(x: 0, y: 0, width: width, height: totalHeight)
        tapButton.toolTip = payload.isExpanded ? "Collapse tool group" : "Expand \(payload.totalCount) tool calls"
        tapButton.setAccessibilityLabel(tapButton.toolTip)

        applyLayerColors(animated: false)
        if shouldPulseAbsorb {
            runAbsorbPulse(theme: theme)
        }
        return totalHeight
    }

    private func runAbsorbPulse(theme: PCodeTranscriptTheme) {
        pulseLayer.removeAllAnimations()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            pulseLayer.backgroundColor = theme.accent.withAlphaComponent(theme.isDark ? 0.14 : 0.10).cgColor
        }
        pulseLayer.opacity = 0
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = 1.0
        anim.toValue = 0.0
        anim.duration = PCodeMotion.scaled(0.22)
        anim.timingFunction = PCodeMotion.easeOut
        pulseLayer.add(anim, forKey: "pcode.group.absorbPulse")
    }

    private func updateChevronRotation(isExpanded: Bool, animated: Bool) {
        guard let chevLayer = chevronContainer.layer else { return }
        let targetAngle: CGFloat = isExpanded ? (.pi / 2) : 0
        let targetTransform = CATransform3DMakeRotation(targetAngle, 0, 0, 1)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        // Keep anchorPoint centered while preserving frame origin.
        let oldFrame = chevLayer.frame
        if chevLayer.anchorPoint != CGPoint(x: 0.5, y: 0.5) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            chevLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            chevLayer.frame = oldFrame
            CATransaction.commit()
        }

        if animated && !reduceMotion && window != nil {
            let anim = CABasicAnimation(keyPath: "transform.rotation.z")
            anim.fromValue = isExpanded ? 0 : (CGFloat.pi / 2)
            anim.toValue = targetAngle
            anim.duration = PCodeMotion.scaled(PCodeMotion.chevronDuration)
            anim.timingFunction = PCodeMotion.easeOutCubic
            chevLayer.add(anim, forKey: "pcode.group.chevron")
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        chevLayer.transform = targetTransform
        CATransaction.commit()
    }

    private func applyLayerColors(animated: Bool) {
        guard let theme = lastTheme else { return }
        let bgColor: NSColor?
        let borderWidth: CGFloat
        let borderColor: NSColor?
        if lastIsExpanded {
            bgColor = theme.foreground.withAlphaComponent(
                lastHovered ? (theme.isDark ? 0.085 : 0.062) : (theme.isDark ? 0.055 : 0.042))
            borderWidth = 1
            borderColor = theme.foreground.withAlphaComponent(theme.isDark ? 0.10 : 0.09)
        } else if lastHovered {
            bgColor = theme.foreground.withAlphaComponent(theme.isDark ? 0.088 : 0.068)
            borderWidth = 0
            borderColor = nil
        } else if lastIsQuiet {
            // A quiet pill is just a line of muted text at rest; hover still lights it up.
            bgColor = nil
            borderWidth = 0
            borderColor = nil
        } else {
            // Collapsed tool groups use a soft borderless fill at rest so they stack
            // seamlessly with adjacent running or settled tool rows without border flashes.
            bgColor = theme.foreground.withAlphaComponent(0.052)
            borderWidth = 0
            borderColor = nil
        }

        let effectiveStack: PCodeToolStackPosition = lastIsExpanded ? .standalone : lastStackPosition
        effectiveAppearance.performAsCurrentDrawingAppearance {
            PCodeMotion.runLayerTransaction(animated: animated) {
                layer?.backgroundColor = bgColor?.cgColor
                layer?.cornerRadius = 6
                layer?.maskedCorners = effectiveStack.maskedCorners
                layer?.borderWidth = borderWidth
                layer?.borderColor = borderColor?.cgColor
            }
        }
    }

    @objc private func togglePressed() {
        onToggle?()
    }
}

// MARK: - System / Housekeeping Note Row

/// Visual severity for system and housekeeping notes emitted by the host
/// (e.g. loaded repo instructions, skill commands, warnings, errors).
enum PCodeNoteTone: String, Equatable {
    case info
    case warning
    case error
}

final class PCodeNoteRowView: NSView, PCodeTranscriptRowHosting {
    static let fontScale: CGFloat = 0.84

    let itemKind: PCodeTranscriptItem.Kind = .note
    let textView = PCodeTextKit2BlockView()

    var primaryTextView: PCodeTextKit2BlockView? { textView }
    var selectableTextLength: Int { textView.textContentStorage.attributedString?.length ?? 0 }
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        addSubview(textView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setSelectedRange(_ range: NSRange?) {
        textView.selectedRange = range
    }

    static func attributedText(
        for text: String,
        tone: PCodeNoteTone,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme
    ) -> NSAttributedString {
        let color: NSColor
        switch tone {
        case .info:
            color = theme.secondaryForeground
        case .warning:
            color = theme.isDark
                ? .systemOrange
                : NSColor(calibratedRed: 0.70, green: 0.34, blue: 0.0, alpha: 1.0)
        case .error:
            color = .systemRed
        }
        let paragraph = NSMutableParagraphStyle()
        let lineHeight = typography.lineHeight(scale: Self.fontScale)
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        paragraph.lineBreakMode = .byWordWrapping
        return NSAttributedString(
            string: text,
            attributes: [
                .font: typography.proseNSFont(scale: Self.fontScale),
                .foregroundColor: color,
                .paragraphStyle: paragraph,
            ])
    }

    func configure(
        attributedText: NSAttributedString,
        width: CGFloat,
        selectedRange: NSRange?
    ) -> CGFloat {
        let insets = NSEdgeInsets(top: 1, left: 4, bottom: 1, right: 4)
        let textW = max(1, width - insets.left - insets.right)
        let textH = textView.configure(attributedText: attributedText, width: textW)
        textView.selectedRange = selectedRange
        textView.frame = CGRect(x: insets.left, y: insets.top, width: textW, height: textH)
        return textH + insets.top + insets.bottom
    }
}

// MARK: - Turn Continuation Divider Row

/// Lightweight inline marker separating a failed/interrupted attempt from a `/continue`
/// or background resumption without repeating the user's prompt bubble.
final class PCodeContinuationRowView: NSView, PCodeTranscriptRowHosting {
    static let fontScale: CGFloat = 0.82
    static let estimatedHeight: CGFloat = 22

    let itemKind: PCodeTranscriptItem.Kind = .continuation
    let textView = PCodeTextKit2BlockView()
    private let iconView = NSImageView()
    private let ruleLayer = CALayer()
    private var lastIconPointSize: CGFloat = 0

    var primaryTextView: PCodeTextKit2BlockView? { textView }
    var selectableTextLength: Int { textView.textContentStorage.attributedString?.length ?? 0 }
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.addSublayer(ruleLayer)
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)
        addSubview(textView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setSelectedRange(_ range: NSRange?) {
        textView.selectedRange = range
    }

    static func attributedText(
        for kind: PCodeContinuationKind,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme
    ) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        let lineHeight = typography.lineHeight(scale: Self.fontScale)
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        paragraph.lineBreakMode = .byWordWrapping
        return NSAttributedString(
            string: kind.label,
            attributes: [
                .font: typography.proseNSFont(scale: Self.fontScale, weight: .medium),
                .foregroundColor: theme.secondaryForeground.withAlphaComponent(0.88),
                .paragraphStyle: paragraph,
            ])
    }

    func configure(
        attributedText: NSAttributedString,
        width: CGFloat,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme,
        selectedRange: NSRange?
    ) -> CGFloat {
        let insetX: CGFloat = 4
        let insetY: CGFloat = 3
        let iconGap: CGFloat = 5
        let ruleGap: CGFloat = 10
        let symbolSize = max(9.5, (CGFloat(typography.size) * 0.78).rounded(.toNearestOrAwayFromZero))
        if abs(symbolSize - lastIconPointSize) > 0.05 || iconView.image == nil {
            lastIconPointSize = symbolSize
            let config = NSImage.SymbolConfiguration(pointSize: symbolSize, weight: .medium)
            iconView.image = NSImage(
                systemSymbolName: "arrow.clockwise",
                accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
        }
        iconView.contentTintColor = theme.secondaryForeground.withAlphaComponent(0.75)

        let iconBox = ceil(symbolSize + 2)
        let textX = insetX + iconBox + iconGap
        let maxTextW = max(1, width - textX - insetX)
        let naturalTextW = ceil(attributedText.size().width) + 2
        let textW = min(maxTextW, naturalTextW)
        let textH = textView.configure(attributedText: attributedText, width: textW)
        textView.selectedRange = selectedRange

        let rowH = max(Self.estimatedHeight, ceil(textH) + insetY * 2)
        let textY = ((rowH - textH) * 0.5).rounded(.down)
        textView.frame = CGRect(x: textX, y: textY, width: textW, height: textH)

        let iconY = ((rowH - iconBox) * 0.5).rounded(.down)
        iconView.frame = CGRect(x: insetX, y: iconY, width: iconBox, height: iconBox)

        let ruleStartX = textView.frame.maxX + ruleGap
        let ruleEndX = width - insetX
        let ruleW = ruleEndX - ruleStartX
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if ruleW >= 16 {
            ruleLayer.isHidden = false
            let ruleY = (rowH * 0.5).rounded(.down)
            ruleLayer.frame = CGRect(x: ruleStartX, y: ruleY, width: ruleW, height: 1)
            ruleLayer.backgroundColor = theme.secondaryForeground
                .withAlphaComponent(theme.isDark ? 0.16 : 0.14).cgColor
        } else {
            ruleLayer.isHidden = true
        }
        CATransaction.commit()

        return rowH
    }
}

// MARK: - Status Badge Row

final class PCodeStatusRowView: NSView, PCodeTranscriptRowHosting {
    let itemKind: PCodeTranscriptItem.Kind = .status
    let textView = PCodeTextKit2BlockView()

    var primaryTextView: PCodeTextKit2BlockView? { textView }
    var selectableTextLength: Int { textView.textContentStorage.attributedString?.length ?? 0 }
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        addSubview(textView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setSelectedRange(_ range: NSRange?) {
        textView.selectedRange = range
    }

    /// Single source of truth for rendered status text (shared by drawing and copy).
    static func displayLabel(for status: PCodePeekTurn.Status) -> String {
        switch status {
        case .running: return "In progress"
        case .cancelled: return "Cancelled"
        case .failed: return "Failed"
        case .complete: return "Complete"
        }
    }

    static func attributedText(
        for status: PCodePeekTurn.Status,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme
    ) -> NSAttributedString {
        let color: NSColor
        switch status {
        case .running: color = theme.accent
        case .cancelled: color = .systemOrange
        case .failed: color = .systemRed
        case .complete: color = theme.secondaryForeground
        }
        return NSAttributedString(
            string: displayLabel(for: status),
            attributes: [
                .font: typography.proseNSFont(scale: 0.80, weight: .medium),
                .foregroundColor: color,
            ])
    }

    func configure(
        attributedText: NSAttributedString,
        width: CGFloat,
        selectedRange: NSRange?
    ) -> CGFloat {
        let textW = min(width, ceil(attributedText.size().width) + 2)
        let textH = textView.configure(attributedText: attributedText, width: textW)
        textView.selectedRange = selectedRange
        textView.frame = CGRect(x: 8, y: 3, width: textW, height: textH)
        return textH + 6
    }
}

// MARK: - Diff Card Row (`EditPreview` / `EditCompleted`)

final class PCodeDiffCardView: NSView, PCodeTranscriptRowHosting {
    let itemKind: PCodeTranscriptItem.Kind = .diff
    let scrollView = PCodeHorizontalBlockScrollView()
    let textView = PCodeTextKit2BlockView()
    private let headerView = NSView()
    private let iconView = NSImageView()
    private let spinnerView = PCodeRunningSpinnerView()
    private let toolLabel = NSTextField(labelWithString: "")
    private let pathLabel = NSTextField(labelWithString: "")
    private let statsLabel = NSTextField(labelWithString: "")
    let elapsedLabel = NSTextField(labelWithString: "")
    private let copyButton = PCodeBlockActionButton(title: "Copy", symbol: "doc.on.doc")
    private let openFileButton = NSButton()
    private let inspectButton = NSButton()
    private let toggleButton = NSButton()
    let headerTapButton = PCodeDisclosureHeaderButton()
    private let bottomCollapseButton = NSButton()
    private let dividerLayer = CALayer()
    private let bottomDivider = CALayer()

    private var patchToCopy: String = ""
    private var onToggle: (() -> Void)?
    private var onInspect: (() -> Void)?
    private var onInspectFile: (() -> Void)?
    private var lastTheme: PCodeTranscriptTheme?
    private var lastIsExpanded: Bool = false
    private var lastHovered: Bool = false
    private var lastStackPosition: PCodeToolStackPosition = .standalone
    /// The edit this row is previewing, so settling that same edit can fade in place.
    private var previewingCallID: String?

    var primaryTextView: PCodeTextKit2BlockView? { scrollView.isHidden ? nil : textView }
    var selectableTextLength: Int { scrollView.isHidden ? 0 : (textView.textContentStorage.attributedString?.length ?? 0) }
    override var isFlipped: Bool { true }

    static let headerHeight: CGFloat = 28
    private static let bottomCollapseBarHeight: CGFloat = 24

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        headerView.wantsLayer = true
        headerView.layer?.addSublayer(dividerLayer)
        iconView.imageScaling = .scaleProportionallyDown

        for label in [toolLabel, pathLabel, statsLabel, elapsedLabel] {
            label.isEditable = false
            label.isSelectable = false
            label.drawsBackground = false
            label.isBezeled = false
            label.lineBreakMode = .byTruncatingMiddle
        }
        elapsedLabel.alignment = .right
        elapsedLabel.isHidden = true

        headerTapButton.target = self
        headerTapButton.action = #selector(togglePressed)

        copyButton.target = self
        copyButton.action = #selector(copyPatchPressed)

        openFileButton.isBordered = false
        openFileButton.title = ""
        openFileButton.target = self
        openFileButton.action = #selector(openFilePressed)
        openFileButton.toolTip = "Open file in Inspector"
        openFileButton.isHidden = true

        inspectButton.isBordered = false
        inspectButton.title = ""
        inspectButton.target = self
        inspectButton.action = #selector(inspectPressed)
        inspectButton.toolTip = "Open diff in Inspector"
        inspectButton.isHidden = true

        toggleButton.isBordered = false
        toggleButton.title = ""
        toggleButton.target = self
        toggleButton.action = #selector(togglePressed)

        headerView.addSubview(iconView)
        spinnerView.isHidden = true
        headerView.addSubview(spinnerView)
        headerView.addSubview(toolLabel)
        headerView.addSubview(pathLabel)
        headerView.addSubview(statsLabel)
        headerView.addSubview(elapsedLabel)
        // Above the labels so a click anywhere on the header toggles; below the buttons.
        headerView.addSubview(headerTapButton)
        headerView.addSubview(copyButton)
        headerView.addSubview(openFileButton)
        headerView.addSubview(inspectButton)
        headerView.addSubview(toggleButton)
        addSubview(headerView)

        scrollView.documentView = textView
        addSubview(scrollView)

        layer?.addSublayer(bottomDivider)
        bottomDivider.isHidden = true

        bottomCollapseButton.isBordered = false
        bottomCollapseButton.bezelStyle = .inline
        bottomCollapseButton.imagePosition = .imageLeading
        bottomCollapseButton.target = self
        bottomCollapseButton.action = #selector(togglePressed)
        bottomCollapseButton.isHidden = true
        addSubview(bottomCollapseButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setSelectedRange(_ range: NSRange?) {
        textView.selectedRange = range
    }

    func setHovered(_ hovered: Bool) {
        guard lastHovered != hovered else { return }
        lastHovered = hovered
        applyLayerColors(animated: true)
    }

    func resetForTranscriptReuse() {
        lastHovered = false
        lastIsExpanded = false
        lastStackPosition = .standalone
        previewingCallID = nil
        setSelectedRange(nil)
        setCurtainRevealProgress(nil)
        textView.inkSweepFrontier = nil
        layer?.removeAllAnimations()
        scrollView.resetScrollOrigin()
        copyButton.cancelCopiedFlash()
        openFileButton.isHidden = true
        inspectButton.isHidden = true
        spinnerView.stopAnimating()
        spinnerView.isHidden = true
        iconView.isHidden = false
        onToggle = nil
        onInspect = nil
        onInspectFile = nil
        bottomCollapseButton.isHidden = true
        bottomDivider.isHidden = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyLayerColors()
    }

    static func diffLineCount(for payload: PCodeDiffPayload) -> Int {
        var s = payload.patch[...]
        if s.last?.isNewline == true {
            s = s.dropLast()
        }
        guard !s.isEmpty else { return 0 }
        return s.split(separator: "\n", omittingEmptySubsequences: false).count
    }

    static func summaryLine(for payload: PCodeDiffPayload) -> String {
        var parts = [payload.displayToolName, payload.path]
        if payload.added > 0 || payload.removed > 0 {
            parts.append("+\(payload.added) −\(payload.removed)")
        }
        return parts.filter { !$0.isEmpty }.joined(separator: " ")
    }

    static func settledIconSpec(
        failed: Bool,
        theme: PCodeTranscriptTheme
    ) -> (symbol: String, label: String, weight: NSFont.Weight, tint: NSColor) {
        if failed {
            return ("xmark.circle", "Failed", .regular, theme.toolFailureForeground)
        }
        return ("checkmark.circle.fill", "Succeeded", .medium, theme.secondaryForeground.withAlphaComponent(0.8))
    }

    static func attributedPatch(
        for payload: PCodeDiffPayload,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme
    ) -> NSAttributedString {
        let font = typography.codeNSFont(scale: typography.codeBlockScale)
        let lh = typography.lineHeight(scale: typography.codeBlockScale)
        let para = NSMutableParagraphStyle()
        para.minimumLineHeight = lh
        para.maximumLineHeight = lh

        let addBg = NSColor.systemGreen.withAlphaComponent(theme.isDark ? 0.16 : 0.12)
        let delBg = NSColor.systemRed.withAlphaComponent(theme.isDark ? 0.16 : 0.12)
        let hunkColor = theme.accent.withAlphaComponent(0.85)
        let addFg = theme.isDark ? NSColor(calibratedRed: 0.56, green: 0.90, blue: 0.62, alpha: 1) : NSColor(calibratedRed: 0.08, green: 0.45, blue: 0.18, alpha: 1)
        let delFg = theme.isDark ? NSColor(calibratedRed: 0.98, green: 0.56, blue: 0.56, alpha: 1) : NSColor(calibratedRed: 0.65, green: 0.12, blue: 0.14, alpha: 1)

        let out = NSMutableAttributedString()
        let rawLines = payload.patch.split(separator: "\n", omittingEmptySubsequences: false)
        let capped = rawLines.prefix(200)
        for (idx, lineSub) in capped.enumerated() {
            let line = String(lineSub) + (idx < capped.count - 1 ? "\n" : "")
            var attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: theme.foreground,
                .paragraphStyle: para,
            ]
            if lineSub.hasPrefix("+") && !lineSub.hasPrefix("+++") {
                attrs[.foregroundColor] = addFg
                attrs[.backgroundColor] = addBg
            } else if lineSub.hasPrefix("-") && !lineSub.hasPrefix("---") {
                attrs[.foregroundColor] = delFg
                attrs[.backgroundColor] = delBg
            } else if lineSub.hasPrefix("@@") {
                attrs[.foregroundColor] = hunkColor
            }
            out.append(NSAttributedString(string: line, attributes: attrs))
        }
        if rawLines.count > 200 {
            out.append(NSAttributedString(
                string: "\n… (\(rawLines.count - 200) more diff lines)",
                attributes: [.font: font, .foregroundColor: theme.secondaryForeground, .paragraphStyle: para]))
        }
        return out
    }

    func configure(
        payload: PCodeDiffPayload,
        isExpanded: Bool,
        attributedPatch: NSAttributedString,
        width: CGFloat,
        naturalWidth: CGFloat,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme,
        documentView: PCodeTranscriptDocumentView?,
        selectedRange: NSRange?,
        stackPosition: PCodeToolStackPosition = .standalone,
        onToggle: @escaping () -> Void,
        onInspect: (() -> Void)? = nil,
        onInspectFile: (() -> Void)? = nil
    ) -> CGFloat {
        scrollView.transcriptDocumentView = documentView
        patchToCopy = payload.patch
        self.onToggle = onToggle
        self.onInspect = onInspect
        self.onInspectFile = onInspectFile
        lastTheme = theme
        lastStackPosition = stackPosition

        let canExpand = !payload.patch.isEmpty
        let padX = PCodeCodeBlockView.textInsetX
        let padY: CGFloat = 8

        let iconFrame = CGRect(x: 9, y: floor((Self.headerHeight - 12) * 0.5), width: 12, height: 12)
        iconView.frame = iconFrame
        spinnerView.frame = iconFrame
        // The same edit going from preview to applied: fade between the two looks.
        if !payload.isPreview, previewingCallID == payload.callID {
            PCodeMotion.crossfadeSettle(self)
        }
        previewingCallID = payload.isPreview ? payload.callID : nil
        if payload.isPreview {
            iconView.isHidden = true
            spinnerView.isHidden = false
            spinnerView.startAnimating(color: theme.accent)
        } else {
            spinnerView.stopAnimating()
            spinnerView.isHidden = true
            iconView.isHidden = false
            let icon = Self.settledIconSpec(failed: payload.failed, theme: theme)
            let symCfg = NSImage.SymbolConfiguration(pointSize: 10, weight: icon.weight)
            iconView.image = NSImage(systemSymbolName: icon.symbol, accessibilityDescription: icon.label)?
                .withSymbolConfiguration(symCfg)
            iconView.contentTintColor = icon.tint
        }

        headerView.frame = CGRect(x: 0, y: 0, width: width, height: Self.headerHeight)
        headerTapButton.isHidden = !canExpand
        headerTapButton.frame = headerView.bounds
        headerTapButton.setAccessibilityLabel("\(isExpanded ? "Collapse" : "Expand") \(payload.displayToolName) \(payload.path)")

        toolLabel.stringValue = payload.displayToolName
        toolLabel.font = typography.codeNSFont(scale: 0.84, weight: typography.weight.nsEmphasisWeight)
        toolLabel.textColor = payload.isPreview ? theme.accent : theme.secondaryForeground
        toolLabel.sizeToFit()

        pathLabel.stringValue = payload.isPreview ? "\(payload.path) (preview)" : payload.path
        pathLabel.font = typography.codeNSFont(scale: 0.82)
        pathLabel.textColor = isExpanded ? theme.foreground : theme.secondaryForeground.withAlphaComponent(0.88)
        pathLabel.sizeToFit()

        let statsAttr = NSMutableAttributedString()
        if payload.added > 0 {
            statsAttr.append(NSAttributedString(
                string: "+\(payload.added)",
                attributes: [.font: typography.codeNSFont(scale: 0.78, weight: .semibold), .foregroundColor: NSColor.systemGreen]))
        }
        if payload.removed > 0 {
            if statsAttr.length > 0 { statsAttr.append(NSAttributedString(string: " ")) }
            statsAttr.append(NSAttributedString(
                string: "−\(payload.removed)",
                attributes: [.font: typography.codeNSFont(scale: 0.78, weight: .semibold), .foregroundColor: NSColor.systemRed]))
        }
        statsLabel.attributedStringValue = statsAttr
        statsLabel.sizeToFit()

        let elapsedText = payload.formattedElapsed
        elapsedLabel.isHidden = elapsedText == nil
        elapsedLabel.stringValue = elapsedText ?? ""
        if elapsedText != nil {
            PCodeToolRowColumns.styleElapsedLabel(elapsedLabel, color: PCodeToolRowColumns.settledElapsedColor(theme))
            elapsedLabel.frame = PCodeToolRowColumns.elapsedFrame(width: width, headerHeight: Self.headerHeight)
        }

        toggleButton.isHidden = !canExpand
        if canExpand {
            let chevron = isExpanded ? "chevron.down" : "chevron.right"
            toggleButton.image = NSImage(systemSymbolName: chevron, accessibilityDescription: isExpanded ? "Collapse" : "Expand")?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold))
            toggleButton.contentTintColor = theme.secondaryForeground
            toggleButton.frame = CGRect(x: width - 22, y: floor((Self.headerHeight - 20) * 0.5), width: 18, height: 20)
        }

        let showBody = canExpand && isExpanded
        let showInspect = onInspect != nil
        let showOpenFile = onInspectFile != nil
        copyButton.isHidden = !showBody
        if showBody {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                copyButton.applyTheme(foreground: theme.secondaryForeground, background: .clear)
            }
        }
        // Secondary controls sit left of the shared duration column (see `PCodeToolRowColumns`).
        let controlsMaxX = PCodeToolRowColumns.controlsMaxX(width: width, showsElapsed: elapsedText != nil)
        let inspectW: CGFloat = showInspect ? 20 : 0
        let openFileW: CGFloat = showOpenFile ? 20 : 0
        let copyW: CGFloat = showBody ? max(54, copyButton.frame.width + 8) : 0
        let inspectX = controlsMaxX - inspectW
        let openFileX = inspectX - (showInspect ? 4 : 0) - openFileW
        let copyX = openFileX - (showOpenFile ? 4 : 0) - copyW
        let controlsMinX = copyX - (showBody ? 4 : 0)
        inspectButton.isHidden = !showInspect
        if showInspect {
            let symCfg = NSImage.SymbolConfiguration(pointSize: 10, weight: .medium)
            inspectButton.image = NSImage(systemSymbolName: "sidebar.right", accessibilityDescription: "Open diff in Inspector")?
                .withSymbolConfiguration(symCfg)
            inspectButton.contentTintColor = theme.secondaryForeground
            inspectButton.frame = CGRect(
                x: max(padX, inspectX),
                y: floor((Self.headerHeight - 20) * 0.5),
                width: inspectW,
                height: 20)
        }
        openFileButton.isHidden = !showOpenFile
        if showOpenFile {
            let symCfg = NSImage.SymbolConfiguration(pointSize: 10, weight: .medium)
            openFileButton.image = NSImage(systemSymbolName: "doc.text", accessibilityDescription: "Open file in Inspector")?
                .withSymbolConfiguration(symCfg)
            openFileButton.contentTintColor = theme.secondaryForeground
            openFileButton.frame = CGRect(
                x: max(padX, openFileX),
                y: floor((Self.headerHeight - 20) * 0.5),
                width: openFileW,
                height: 20)
        }
        if showBody {
            copyButton.frame = CGRect(
                x: max(padX, copyX),
                y: floor((Self.headerHeight - 20) * 0.5),
                width: copyW,
                height: 20)
        }

        let toolX: CGFloat = 26
        let toolW = min(toolLabel.frame.width, 120)
        toolLabel.frame = CGRect(
            x: toolX,
            y: floor((Self.headerHeight - toolLabel.frame.height) * 0.5),
            width: toolW,
            height: toolLabel.frame.height)

        let statsW = statsLabel.frame.width
        let pathX = toolLabel.frame.maxX + 8
        let pathMaxW = max(40, controlsMinX - pathX - statsW - 12)
        pathLabel.frame = CGRect(
            x: pathX,
            y: floor((Self.headerHeight - pathLabel.frame.height) * 0.5),
            width: min(pathLabel.frame.width, pathMaxW),
            height: pathLabel.frame.height)
        statsLabel.frame = CGRect(
            x: pathLabel.frame.maxX + 8,
            y: floor((Self.headerHeight - statsLabel.frame.height) * 0.5),
            width: statsW,
            height: statsLabel.frame.height)

        dividerLayer.isHidden = !showBody
        dividerLayer.frame = CGRect(x: 0, y: Self.headerHeight - 1, width: width, height: 1)

        if !showBody {
            scrollView.isHidden = true
            bottomCollapseButton.isHidden = true
            bottomDivider.isHidden = true
            applyLayerColors(isExpanded: false)
            return Self.headerHeight
        }

        let contentWidth = max(1, width - padX * 2)
        // `naturalWidth` is `PCodeCodeBlockView.naturalWidth` of the patch, cached per revision.
        let layoutWidth = max(contentWidth, naturalWidth - padX * 2)
        let textHeight = attributedPatch.length > 0
            ? textView.configure(attributedText: attributedPatch, width: layoutWidth)
            : 0
        textView.selectedRange = selectedRange
        textView.frame = CGRect(x: 0, y: 0, width: layoutWidth, height: textHeight)

        scrollView.isHidden = textHeight <= 0
        scrollView.frame = CGRect(x: padX, y: Self.headerHeight + padY, width: contentWidth, height: textHeight)

        let contentBottom = Self.headerHeight + (textHeight > 0 ? textHeight + padY * 2 : 0)
        let lineCount = Self.diffLineCount(for: payload)
        let collapseTitle = lineCount > 1 ? " Collapse (\(lineCount) lines)" : " Collapse"
        bottomCollapseButton.isHidden = false
        bottomDivider.isHidden = false
        bottomCollapseButton.image = NSImage(systemSymbolName: "chevron.up", accessibilityDescription: "Collapse")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold))
        bottomCollapseButton.contentTintColor = theme.secondaryForeground
        bottomCollapseButton.attributedTitle = NSAttributedString(
            string: collapseTitle,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                .foregroundColor: theme.secondaryForeground,
            ])
        bottomCollapseButton.frame = CGRect(
            x: 8,
            y: contentBottom + 1,
            width: max(1, width - 16),
            height: Self.bottomCollapseBarHeight - 2)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bottomDivider.frame = CGRect(x: 8, y: contentBottom, width: max(0, width - 16), height: 1)
        CATransaction.commit()

        applyLayerColors(isExpanded: true)
        return contentBottom + Self.bottomCollapseBarHeight
    }

    private func applyLayerColors(isExpanded: Bool? = nil, animated: Bool = false) {
        if let isExpanded { lastIsExpanded = isExpanded }
        guard let theme = lastTheme else { return }
        let expanded = lastIsExpanded
        let bgColor: NSColor
        if expanded {
            bgColor = theme.codeBackground
        } else if lastHovered {
            bgColor = theme.foreground.withAlphaComponent(theme.isDark ? 0.088 : 0.068)
        } else {
            bgColor = theme.foreground.withAlphaComponent(0.052)
        }
        // A collapsed row's whole fill already brightens on hover; an expanded card marks
        // just its clickable header.
        headerTapButton.setHoverTint(
            expanded && lastHovered ? theme.foreground.withAlphaComponent(theme.isDark ? 0.05 : 0.04) : nil,
            cornerRadius: 8,
            maskedCorners: [.layerMinXMinYCorner, .layerMaxXMinYCorner],
            animated: animated)
        let effectiveStack: PCodeToolStackPosition = expanded ? .standalone : lastStackPosition
        effectiveAppearance.performAsCurrentDrawingAppearance {
            PCodeMotion.runLayerTransaction(animated: animated) {
                layer?.backgroundColor = bgColor.cgColor
                layer?.cornerRadius = expanded ? 8 : 6
                layer?.maskedCorners = effectiveStack.maskedCorners
                layer?.borderWidth = expanded ? 1 : 0
                layer?.borderColor = expanded
                    ? theme.foreground.withAlphaComponent(theme.isDark ? 0.10 : 0.12).cgColor
                    : nil
                dividerLayer.backgroundColor = theme.foreground.withAlphaComponent(theme.isDark ? 0.08 : 0.10).cgColor
                bottomDivider.backgroundColor = theme.foreground.withAlphaComponent(theme.isDark ? 0.10 : 0.12).cgColor
            }
        }
    }

    @objc private func openFilePressed() {
        onInspectFile?()
    }

    @objc private func inspectPressed() {
        onInspect?()
    }

    @objc private func togglePressed() {
        onToggle?()
    }

    @objc private func copyPatchPressed() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(patchToCopy, forType: .string)
        copyButton.flashCopied()
    }
}

// MARK: - Thinking Row (Muted Inline Reasoning)

/// Thinking renders as quiet prose in the answer's column, not a card: the full text,
/// slightly smaller and in the secondary colour, behind a hairline rule that pulses while
/// it streams. No label; the styling says what it is. pcode's `show_thinking` decides
/// whether these rows show at all.
final class PCodeThinkingCardView: NSView, PCodeTranscriptRowHosting {
    static let verticalPadding: CGFloat = 3
    static let bodyScale: CGFloat = 0.9
    /// Matches `PCodeProseRowView`'s left inset so thinking lines up with the answer.
    private static let leadingInset: CGFloat = 4
    /// Body text indent past the hairline rule.
    private static let bodyIndent: CGFloat = 12
    private static let pulseKey = "thinkingPulse"

    let itemKind: PCodeTranscriptItem.Kind = .thinking
    let textView = PCodeTextKit2BlockView()
    private let rule = NSView()
    private var pulseController: PCodeRepeatingAnimationController?
    private var lastTheme: PCodeTranscriptTheme?
    private var lastIsStreaming = false

    var primaryTextView: PCodeTextKit2BlockView? { textView }
    var selectableTextLength: Int { textView.textContentStorage.attributedString?.length ?? 0 }
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        addSubview(textView)
        rule.wantsLayer = true
        rule.layer?.cornerRadius = 0.75
        addSubview(rule)
        if let ruleLayer = rule.layer {
            pulseController = PCodeRepeatingAnimationController(
                layer: ruleLayer,
                key: Self.pulseKey,
                activeFrameRate: CAFrameRateRange(minimum: 10, maximum: 20, preferred: 15),
                inactiveFrameRate: nil,
                respectsReduceMotion: true,
                makeAnimation: { _ in
                    let pulse = CABasicAnimation(keyPath: "opacity")
                    pulse.fromValue = 1.0
                    pulse.toValue = 0.25
                    pulse.duration = PCodeMotion.scaled(PCodeMotion.pulseDuration)
                    pulse.autoreverses = true
                    pulse.repeatCount = .infinity
                    pulse.isRemovedOnCompletion = false
                    pulse.timingFunction = PCodeMotion.easeInOut
                    return pulse
                }
            )
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        let controller = pulseController
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                controller?.detach()
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        pulseController?.attach(to: window)
    }

    func setSelectedRange(_ range: NSRange?) {
        textView.selectedRange = range
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyLayerColors()
    }

    /// "Thinking" while streaming, then "Thought for 12s" (or "Thought" when no duration was
    /// recorded); the row's accessibility label, since nothing on screen names it.
    static func accessibilityTitle(for thinking: PCodeThinkingPayload) -> String {
        if thinking.isStreaming { return "Thinking" }
        guard let seconds = thinking.elapsedSeconds else { return "Thought" }
        let whole = max(1, Int(seconds.rounded()))
        if whole < 60 { return "Thought for \(whole)s" }
        let minutes = whole / 60
        let rest = whole % 60
        return rest == 0 ? "Thought for \(minutes)m" : "Thought for \(minutes)m \(rest)s"
    }

    /// The selectable body: muted Markdown once settled, plain text while streaming
    /// (re-parsing Markdown on every delta would be quadratic in the block's length).
    static func attributedText(
        for thinking: PCodeThinkingPayload,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme
    ) -> NSAttributedString {
        let trimmed = thinking.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return NSAttributedString() }
        let muted = mutedTheme(theme)
        if !thinking.isStreaming {
            return PCodeTranscriptMarkdown.attributedString(
                forProse: trimmed,
                typography: typography,
                theme: muted,
                scale: bodyScale)
        }
        let style = NSMutableParagraphStyle()
        let lh = typography.lineHeight(scale: bodyScale)
        style.minimumLineHeight = lh
        style.maximumLineHeight = lh
        style.paragraphSpacing = 6
        return NSAttributedString(
            string: trimmed.replacingOccurrences(of: "\n\n", with: "\n"),
            attributes: [
                .font: typography.proseNSFont(scale: bodyScale),
                .foregroundColor: muted.foreground,
                .paragraphStyle: style,
            ])
    }

    /// The transcript theme with prose pushed back to the secondary colour (also used by
    /// demoted notes, `PCodeNarrationRowView`).
    static func mutedTheme(_ theme: PCodeTranscriptTheme) -> PCodeTranscriptTheme {
        PCodeTranscriptTheme(
            isDark: theme.isDark,
            background: theme.background,
            foreground: theme.secondaryForeground,
            secondaryForeground: theme.secondaryForeground.withAlphaComponent(0.55),
            accent: theme.accent,
            linkColor: theme.linkColor,
            promptBackground: theme.promptBackground,
            codeBackground: theme.codeBackground,
            inlineCodeFill: theme.inlineCodeFill,
            toolBackground: theme.toolBackground,
            toolFailureForeground: theme.toolFailureForeground)
    }

    func configure(
        thinking: PCodeThinkingPayload,
        attributedText: NSAttributedString,
        width: CGFloat,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme,
        selectedRange: NSRange?
    ) -> CGFloat {
        lastTheme = theme
        lastIsStreaming = thinking.isStreaming
        setPulsing(thinking.isStreaming)

        let inset = Self.leadingInset
        let textWidth = max(1, width - inset - Self.bodyIndent - inset)
        let textHeight = attributedText.length > 0
            ? textView.configure(attributedText: attributedText, width: textWidth)
            : 0
        textView.isHidden = attributedText.length == 0
        rule.isHidden = textView.isHidden
        textView.selectedRange = selectedRange
        let top = Self.verticalPadding
        textView.frame = CGRect(x: inset + Self.bodyIndent, y: top, width: textWidth, height: textHeight)
        rule.frame = CGRect(x: inset + 1, y: top + 2, width: 1.5, height: max(0, textHeight - 4))

        applyLayerColors()
        return textHeight + Self.verticalPadding * 2
    }

    func resetForTranscriptReuse() {
        lastIsStreaming = false
        setSelectedRange(nil)
        setCurtainRevealProgress(nil)
        textView.inkSweepFrontier = nil
        layer?.removeAllAnimations()
        setPulsing(false)
    }

    private func setPulsing(_ pulsing: Bool) {
        pulseController?.setRequested(pulsing)
    }

    private func applyLayerColors() {
        guard let theme = lastTheme else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let ruleColor: NSColor
            if lastIsStreaming {
                ruleColor = theme.accent.withAlphaComponent(theme.isDark ? 0.55 : 0.45)
            } else {
                ruleColor = theme.foreground.withAlphaComponent(theme.isDark ? 0.14 : 0.12)
            }
            rule.layer?.backgroundColor = ruleColor.cgColor
        }
    }
}
