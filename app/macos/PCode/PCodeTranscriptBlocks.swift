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
    /// Whether `point` (this row's coordinates) hovers the row. Collapsible rows count only
    /// their hugged header and its controls, so hover never lights up empty row width.
    func hoverRegionContains(_ point: CGPoint) -> Bool
    /// What a hover peek anchors to (this row's coordinates), or `nil` when the row has
    /// nothing hidden worth peeking at.
    var peekAnchorRect: CGRect? { get }
    /// Reset transient state (scroll offsets, in-flight tasks, copy flash, selection) before pooling.
    func resetForTranscriptReuse()
    /// Apply a compositor-only top-to-bottom curtain reveal mask (`nil` = fully revealed, `0...1` = revealing),
    /// with the edge decorated per `effect` (blur and/or accent tint; rise does not apply to curtains).
    func setCurtainRevealProgress(_ progress: CGFloat?, effect: PCodeRevealEffect, params: PCodeRevealEffectParams)
}

extension PCodeTranscriptRowHosting {
    func setHovered(_ hovered: Bool) {}

    func hoverRegionContains(_ point: CGPoint) -> Bool { true }

    var peekAnchorRect: CGRect? { nil }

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
        setCurtainRevealProgress(progress, effect: .feather, params: PCodeRevealEffectParams())
    }

    func setCurtainRevealProgress(_ progress: CGFloat?, effect: PCodeRevealEffect, params: PCodeRevealEffectParams) {
        guard let layer else { return }
        guard let progress else {
            // Decorations only exist while the mask is set, so this stays one check per frame.
            guard layer.mask != nil else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.mask = nil
            PCodeCurtainEdge.removeAll(in: self, layer: layer)
            CATransaction.commit()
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
        let featherFrac = PCodeCurtainEdge.featherFraction(rowHeight: h)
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
        PCodeCurtainEdge.update(
            in: self, layer: layer, effect: effect, params: params,
            solidEndY: solidEnd * h, leadY: lead * h)
        CATransaction.commit()
    }
}

/// Blur and accent-tint decorations riding a curtain reveal's soft edge. Both are sublayers of
/// the row's layer, so the curtain mask fades them with the edge; both are removed when the
/// reveal completes. Coordinates match the mask: y grows downward from the row's top.
enum PCodeCurtainEdge {
    static let blurName = "pcode.curtain.blur"
    static let tintName = "pcode.curtain.tint"

    /// Set on the row layer while any decoration exists, so plain curtains never scan sublayers.
    private static let decoratedKey = "pcode.curtain.decorated"
    /// Last applied radius / tint, so unchanged params cost no per-frame layer writes.
    private static let appliedKey = "pcode.curtain.applied"

    /// Soft 1.5-row (~30pt) feather matching Ghostty Smooth's curtain reveal, as a fraction of
    /// the row. The mask's leading (fully transparent) edge sits at `progress * (1 + fraction)`.
    static func featherFraction(rowHeight: CGFloat) -> CGFloat {
        min(0.45, 30.0 / max(1, rowHeight))
    }

    static func layers(in layer: CALayer) -> [CALayer] {
        (layer.sublayers ?? []).filter { $0.name == blurName || $0.name == tintName }
    }

    /// Remove every decoration and hand the row back to out-of-process compositing.
    static func removeAll(in view: NSView, layer: CALayer) {
        guard layer.value(forKey: decoratedKey) != nil else { return }
        layers(in: layer).forEach { $0.removeFromSuperlayer() }
        layer.setValue(nil, forKey: decoratedKey)
        if view.layerUsesCoreImageFilters { view.layerUsesCoreImageFilters = false }
    }

    /// Call inside a `CATransaction` with actions disabled.
    static func update(
        in view: NSView, layer: CALayer, effect: PCodeRevealEffect, params: PCodeRevealEffectParams,
        solidEndY: CGFloat, leadY: CGFloat
    ) {
        let wantsBlur = (effect == .blurRise || effect == .blurRiseTint) && params.blurRadius > 0
        let wantsTint = effect.usesTint && params.tintStrength > 0
        guard wantsBlur || wantsTint else {
            removeAll(in: view, layer: layer)
            return
        }
        layer.setValue(true, forKey: decoratedKey)
        let width = layer.bounds.width
        // Row views are flipped, so frames count down from the top, like the mask's locations.
        func band(top: CGFloat, height: CGFloat) -> CGRect {
            CGRect(x: 0, y: top, width: width, height: height)
        }

        // Blur a stretch just above the edge, sharpening upward, so rows come into focus as the
        // curtain passes. It stops a blur radius short of `leadY` so hidden rows below the edge
        // aren't smeared up into view.
        let blurLayer = sublayer(named: blurName, in: layer, create: wantsBlur)
        if blurLayer == nil, view.layerUsesCoreImageFilters { view.layerUsesCoreImageFilters = false }
        if let blurLayer {
            if !view.layerUsesCoreImageFilters { view.layerUsesCoreImageFilters = true }
            let top = max(0, solidEndY - 24)
            let bottom = max(top + 1, leadY - params.blurRadius * 1.6)
            blurLayer.frame = band(top: top, height: bottom - top)
            let radius = params.blurRadius * 0.8
            if blurLayer.backgroundFilters == nil,
               let blur = CIFilter(name: "CIGaussianBlur")
            {
                blur.setValue(radius, forKey: kCIInputRadiusKey)
                blurLayer.backgroundFilters = [blur]
                blurLayer.setValue(radius, forKey: appliedKey)
            } else if blurLayer.value(forKey: appliedKey) as? CGFloat != radius {
                blurLayer.setValue(radius, forKeyPath: "backgroundFilters.CIGaussianBlur.inputRadius")
                blurLayer.setValue(radius, forKey: appliedKey)
            }
            let fade = (blurLayer.mask as? CAGradientLayer) ?? {
                let g = CAGradientLayer()
                g.colors = [CGColor(gray: 1, alpha: 0), CGColor(gray: 1, alpha: 1)]
                g.startPoint = CGPoint(x: 0.5, y: 0)
                g.endPoint = CGPoint(x: 0.5, y: 1)
                blurLayer.mask = g
                return g
            }()
            fade.frame = blurLayer.bounds
        }

        // Accent wash across the soft edge, strongest at the leading row.
        let tintLayer = sublayer(named: tintName, in: layer, create: wantsTint) as? CAGradientLayer
        if let tintLayer {
            let tintHeight = max(1, leadY - solidEndY) + 18
            tintLayer.frame = band(top: max(0, leadY - tintHeight), height: tintHeight)
            let applied = "\(params.tintStrength)|\(params.tintColor)"
            if tintLayer.value(forKey: appliedKey) as? String != applied {
                let peak = min(1, max(0, params.tintStrength)) * 0.32
                let tint = params.tintColor.usingColorSpace(.sRGB) ?? .systemBlue
                tintLayer.colors = [tint.withAlphaComponent(0).cgColor, tint.withAlphaComponent(peak).cgColor]
                tintLayer.startPoint = CGPoint(x: 0.5, y: 0)
                tintLayer.endPoint = CGPoint(x: 0.5, y: 1)
                tintLayer.setValue(applied, forKey: appliedKey)
            }
        }
    }

    /// The named decoration sublayer, created on top of the row's content when `create`, removed otherwise.
    private static func sublayer(named name: String, in layer: CALayer, create: Bool) -> CALayer? {
        let existing = layer.sublayers?.first { $0.name == name }
        guard create else {
            existing?.removeFromSuperlayer()
            return nil
        }
        if let existing { return existing }
        let created: CALayer = name == tintName ? CAGradientLayer() : CALayer()
        created.name = name
        created.zPosition = 100
        created.actions = ["position": NSNull(), "bounds": NSNull(), "frame": NSNull(), "colors": NSNull()]
        layer.addSublayer(created)
        return created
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

    override func smartMagnify(with event: NSEvent) {
        guard let outer = transcriptDocumentView?.enclosingScrollView else { return super.smartMagnify(with: event) }
        outer.smartMagnify(with: event)
    }

    override func magnify(with event: NSEvent) {
        guard let outer = transcriptDocumentView?.enclosingScrollView else { return super.magnify(with: event) }
        outer.magnify(with: event)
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
            let padX: CGFloat = min(16, floor(width * 0.25))
            let padY: CGFloat = 10
            let maxPillWidth = min(width, max(200, floor(width * 0.75)))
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
                    : theme.foreground.withAlphaComponent(theme.isDark ? 0.075 : 0.055)
                let border: NSColor = lastIsSide
                    ? NSColor.systemOrange.withAlphaComponent(theme.isDark ? 0.22 : 0.16)
                    : theme.foreground.withAlphaComponent(theme.isDark ? 0.065 : 0.08)
                surfaceLayer.backgroundColor = fill.cgColor
                surfaceLayer.cornerRadius = 16
                surfaceLayer.cornerCurve = .continuous
                surfaceLayer.borderWidth = 1
                surfaceLayer.borderColor = border.cgColor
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
struct PCodeTableMetrics: Equatable {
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
        minimumWidths.reduce(0, +) + gaps <= width
    }

    /// Text width of each column in a row `width` wide (whole points).
    func columnWidths(fitting width: CGFloat) -> [CGFloat] {
        guard columnCount > 0 else { return [] }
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

private final class PCodeTableGridView: NSView {
    struct CellLayout {
        let attributed: NSAttributedString
        let alignment: PCodeMarkdownTable.Alignment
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
            guard let url,
                  PCodeTranscriptMarkdown.isAllowedLinkURL(url) || PCodePathLink.isMarker(url)
                      || PCodeTaskLink.isMarker(url)
            else { return nil }
            return url
        }
    }

    /// Text width of each column; columns sit `PCodeTableMetrics.columnGap` apart, the
    /// first starting at `leadingInset`.
    var columnWidths: [CGFloat] = []
    var rowHeights: [CGFloat] = []
    var cells: [[CellText]] = []
    var hasHeader = false
    /// The rule under the header row.
    var headerRuleColor: NSColor = .separatorColor
    /// The hairlines between body rows.
    var rowRuleColor: NSColor = .separatorColor
    var selectedRange: NSRange?

    /// Where the first column's text starts: the same inset prose text has in its row, so
    /// the table's left edge is the prose's.
    static let leadingInset: CGFloat = PCodeProseRowView.textInsetX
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
            + PCodeTableMetrics.columnGap * CGFloat(max(0, columnWidths.count - 1))
    }

    override var isFlipped: Bool { true }

    /// Text origin x of column `col`.
    private func columnX(_ col: Int) -> CGFloat {
        Self.leadingInset + columnWidths.prefix(col).reduce(0, +) + PCodeTableMetrics.columnGap * CGFloat(col)
    }

    /// Text origin y of row `row`.
    private func rowTextY(_ row: Int) -> CGFloat {
        rowHeights.prefix(row).reduce(0, +) + Self.rowPadding(row: row, count: rowHeights.count).top
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, !rowHeights.isEmpty else { return }
        ctx.saveGState()
        defer { ctx.restoreGState() }

        var cellRowY: CGFloat = 0
        for (rowIdx, row) in cells.enumerated() where rowIdx < rowHeights.count {
            let rowH = rowHeights[rowIdx]
            let y = cellRowY + Self.rowPadding(row: rowIdx, count: rowHeights.count).top
            if cellRowY + rowH > dirtyRect.minY && cellRowY < dirtyRect.maxY {
                var x = Self.leadingInset
                for colIdx in columnWidths.indices {
                    let colW = max(1, columnWidths[colIdx])
                    if colIdx < row.count {
                        let drawRect = CGRect(x: x, y: y, width: colW, height: rowH)
                        if drawRect.intersects(dirtyRect) {
                            draw(row[colIdx], at: drawRect.origin, in: ctx)
                        }
                    }
                    x += columnWidths[colIdx] + PCodeTableMetrics.columnGap
                }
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
        guard !cells.isEmpty, !columnWidths.isEmpty, !rowHeights.isEmpty else { return nil }
        // A column owns the half gap on either side of its text; a row owns its padding.
        let halfGap = PCodeTableMetrics.columnGap / 2
        let col = columnWidths.indices.first { point.x < columnX($0) + columnWidths[$0] + halfGap }
            ?? columnWidths.count - 1
        var rowEnd: CGFloat = 0
        let row = rowHeights.indices.first { rowEnd += rowHeights[$0]; return point.y < rowEnd }
            ?? rowHeights.count - 1
        guard row < cells.count, col < cells[row].count else { return nil }
        return (cells[row][col], CGPoint(x: columnX(col), y: rowTextY(row)))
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
            .flatMap { PCodeTaskLink.resolvedLinkURL($0, in: self) }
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

    /// `metrics` is `Self.metrics(table:typography:theme:)`, which the transcript caches
    /// per revision; it is measured here only when missing or for another column count.
    func configure(
        table: PCodeMarkdownTable,
        width: CGFloat,
        metrics: PCodeTableMetrics?,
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
        let cachedMetrics = metrics?.columnCount == colCount ? metrics : nil
        let allRows = Self.cellRows(
            table, colCount: colCount, typography: typography, theme: theme,
            measureWidths: cachedMetrics == nil)
        let metrics = cachedMetrics ?? Self.metrics(allRows, colCount: colCount, typography: typography)
        let colWidths = metrics.columnWidths(fitting: width - PCodeTableGridView.leadingInset)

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
            let padding = PCodeTableGridView.rowPadding(row: r, count: allRows.count)
            rowHeights.append(maxH + padding.top + padding.bottom)
        }

        let totalW = PCodeTableGridView.totalWidth(columnWidths: colWidths)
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

    /// Body cells are set a little smaller than prose; the header smaller again, in the
    /// secondary colour, so it reads as labels for the columns rather than as a first row.
    static let bodyScale: CGFloat = 0.92
    static let headerScale: CGFloat = 0.86

    /// Single-line floor height for `table` before cells are laid out, matching the exact
    /// minimum height `configure` produces so first measurement never shrinks.
    static func estimatedHeight(for table: PCodeMarkdownTable, typography: PCodeTypographySnapshot) -> CGFloat {
        let colCount = max(table.headers.count, table.rows.map(\.count).max() ?? 0)
        let hasHeader = !table.headers.isEmpty
        let rowCount = table.rows.count + (hasHeader ? 1 : 0)
        guard colCount > 0, rowCount > 0 else { return 0 }
        let headerH: CGFloat = hasHeader ? ceil(typography.lineHeight(scale: headerScale)) : 0
        let bodyH = CGFloat(table.rows.count) * ceil(typography.lineHeight(scale: bodyScale))
        let padH = PCodeTableGridView.edgePadY * 2
            + PCodeTableGridView.cellPadY * 2 * CGFloat(max(0, rowCount - 1))
        return headerH + bodyH + padH
    }

    /// What `table`'s cells need (see `PCodeTableMetrics`), or nil for a table with no columns.
    static func metrics(
        table: PCodeMarkdownTable,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme
    ) -> PCodeTableMetrics? {
        let colCount = max(table.headers.count, table.rows.map(\.count).max() ?? 0)
        guard colCount > 0 else { return nil }
        let rows = cellRows(
            table, colCount: colCount, typography: typography, theme: theme, measureWidths: true)
        return metrics(rows, colCount: colCount, typography: typography)
    }

    /// Row width a table asks of the transcript column: 0 (the prose measure) when it fits
    /// there, otherwise `wide`, the edge code blocks and diffs grow to. A table never takes
    /// a width in between, so every row that leaves the prose column ends on the same line.
    static func preferredRowWidth(_ metrics: PCodeTableMetrics, prose: CGFloat, wide: CGFloat) -> CGFloat {
        metrics.fits(in: prose - PCodeTableGridView.leadingInset) ? 0 : wide
    }

    /// The header row (if any) and body rows, each padded to `colCount` cells.
    private static func cellRows(
        _ table: PCodeMarkdownTable,
        colCount: Int,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme,
        measureWidths: Bool
    ) -> [[PCodeTableGridView.CellLayout]] {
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
                let width = max(1, columnWidths[col])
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

    private static func metrics(
        _ rows: [[PCodeTableGridView.CellLayout]],
        colCount: Int,
        typography: PCodeTypographySnapshot
    ) -> PCodeTableMetrics {
        let wordWidths = (0..<colCount).map { col in rows.reduce(0) { max($0, $1[col].wordWidth) } }
        let cellWidths = rows.map { $0.map(\.width) }
        let sample = "the loader reads a" as NSString
        let readable = ceil(sample.size(withAttributes: [.font: typography.proseNSFont(scale: bodyScale)]).width)
        return PCodeTableMetrics(cellWidths: cellWidths, wordWidths: wordWidths, readableWidth: readable)
    }

    private func applyLayerColors() {
        guard let theme = lastTheme else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            gridView.headerRuleColor = theme.foreground.withAlphaComponent(theme.isDark ? 0.30 : 0.32)
            gridView.rowRuleColor = theme.foreground.withAlphaComponent(theme.isDark ? 0.13 : 0.14)
            layer?.backgroundColor = theme.background.cgColor
        }
    }

    /// Each column's alignment. One the Markdown leaves unaligned is right-aligned when
    /// every non-placeholder body cell in it is a number (optionally with a sign, comparator,
    /// currency or known unit), so figures line up by magnitude; otherwise it is left-aligned.
    static func resolvedAlignments(_ table: PCodeMarkdownTable, colCount: Int) -> [PCodeMarkdownTable.Alignment] {
        (0..<colCount).map { col in
            let declared = col < table.alignments.count ? table.alignments[col] : .natural
            guard declared == .natural else { return declared }
            let cells = table.rows.compactMap { col < $0.count ? $0[col].plainText : nil }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && !numericPlaceholderCells.contains($0) }
            let numeric = !cells.isEmpty && cells.allSatisfy(isNumericCell)
            return numeric ? .right : .left
        }
    }

    private static let numericPlaceholderCells: Set<String> = ["-", "–", "—", "−"]

    private static let numericCellRegex: NSRegularExpression = {
        let unit = #"(?:%|×|x|°[CF]?|KiB|MiB|GiB|TiB|PiB|KB|MB|GB|TB|PB|kb|mb|gb|tb|B|b|k|K|M|G|T|ns|us|µs|μs|ms|sec|min|hr|wk|mo|yr|s|m|h|d|w|y|Hz|kHz|MHz|GHz|bps|bp|pp|fps|rps|qps|ops|px|pt|dp|em|rem|ch|vh|vw)(?:/(?:ns|us|µs|μs|ms|sec|min|hr|mo|yr|s|m|h|d|w|y|px|pt|req|op|ops|B|KB|MB|GB))?"#
        let pattern = #"^(?:>=|<=|[+\-−±~≈<>≤≥])?\s*[$€£¥]?(?:\d[\d,_]*(?:\.\d+)?|\.\d+)(?:[eE][+\-−]?\d+)?(?:\s*"# + unit + #")?$"#
        // swiftlint:disable:next force_try
        return try! NSRegularExpression(pattern: pattern)
    }()

    private static func isNumericCell(_ text: String) -> Bool {
        let range = NSRange(location: 0, length: (text as NSString).length)
        return numericCellRegex.firstMatch(in: text, range: range) != nil
    }

    private static func buildRow(
        _ cells: [PCodeMarkdownTableCell],
        alignments: [PCodeMarkdownTable.Alignment],
        colCount: Int,
        isHeader: Bool,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme,
        measureWidths: Bool
    ) -> [PCodeTableGridView.CellLayout] {
        let scale = isHeader ? headerScale : bodyScale
        return (0..<colCount).map { idx in
            let raw = idx < cells.count ? cells[idx].markdown : ""
            let align = idx < alignments.count ? alignments[idx] : .left
            let attr = NSMutableAttributedString(attributedString: PCodeTranscriptMarkdown.attributedString(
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
                    attr.addAttribute(.font, value: PCodeTypographySnapshot.monospacedDigits(font), range: range)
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
            return PCodeTableGridView.CellLayout(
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
            respectsReduceMotion: true,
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

// MARK: - Tool Card Row (One Quiet Line + Optional Expandable Detail)

final class PCodeToolCardView: NSView, PCodeTranscriptRowHosting {
    let itemKind: PCodeTranscriptItem.Kind = .tool
    let textView = PCodeTextKit2BlockView()
    let glyphView = PCodeRowDisclosureGlyph()
    let headerTapButton = PCodeDisclosureHeaderButton()
    let modelBadgeView = PCodeDelegateModelBadgeView()
    let elapsedLabel = NSTextField(labelWithString: "")
    let copyButton = PCodeBlockActionButton(title: "Copy", symbol: "doc.on.doc")
    let inspectButton = NSButton()
    private let bottomCollapseButton = NSButton()
    private let bottomDivider = CALayer()
    let delegateAccentRail = CALayer()
    private var onToggle: (() -> Void)?
    private var onInspect: (() -> Void)?
    private var lastTheme: PCodeTranscriptTheme?
    private var lastIsExpanded = false
    private var lastCanExpand = false
    private var lastHovered = false
    private var currentCall: PCodePeekToolCall?
    private var textToCopy = ""
    private var showsCopy = false
    /// Re-runs the last `configure` (hover changes the text's room; the live clock grew).
    private var relayout: (() -> Void)?
    /// Characters in the live clock as last laid out, and the time `updateLiveElapsed` asked for.
    private var liveClockCharCount = 0
    private var clockNow: Date?
    /// What leads the clock in the trailing label (`"j7 · 5 lines"`), if anything.
    private var trailingMeta: String?
    /// The header's hover highlight and click target (chevron through duration).
    private(set) var hugRect: CGRect = .zero
    /// The header line's hover-only controls, so the pointer can reach them without
    /// leaving the row's hover region.
    private var controlsRect: CGRect = .zero

    var primaryTextView: PCodeTextKit2BlockView? { textView }
    var selectableTextLength: Int { textView.textContentStorage.attributedString?.length ?? 0 }
    override var isFlipped: Bool { true }

    private static let bottomCollapseBarHeight: CGFloat = 24
    private static let expandedBottomPad: CGFloat = 8
    /// Right padding of an expanded card's text.
    private static let expandedTrailingPad: CGFloat = 12
    /// Minimum text width preserved ahead of a collapsed delegate's inline model badge.
    private static let minCollapsedDelegateTextWidth: CGFloat = 48

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        delegateAccentRail.isHidden = true
        delegateAccentRail.zPosition = 5
        layer?.addSublayer(delegateAccentRail)
        addSubview(textView)
        addSubview(glyphView)

        elapsedLabel.isEditable = false
        elapsedLabel.isSelectable = false
        elapsedLabel.drawsBackground = false
        elapsedLabel.isBezeled = false
        elapsedLabel.isHidden = true
        addSubview(elapsedLabel)

        // Above the text and duration, below the model badge and copy/inspect buttons.
        headerTapButton.target = self
        headerTapButton.action = #selector(togglePressed)
        addSubview(headerTapButton)

        modelBadgeView.forwardingHeaderButton = headerTapButton
        modelBadgeView.isHidden = true
        addSubview(modelBadgeView)

        copyButton.target = self
        copyButton.action = #selector(copyPressed)
        copyButton.isHidden = true
        addSubview(copyButton)

        inspectButton.isBordered = false
        inspectButton.title = ""
        inspectButton.imagePosition = .imageOnly
        inspectButton.target = self
        inspectButton.action = #selector(inspectPressed)
        inspectButton.toolTip = "Open in Inspector"
        inspectButton.isHidden = true
        addSubview(inspectButton)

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
        if !lastIsExpanded, onInspect != nil, currentCall?.isDelegate != true { relayout?() }
        updateHoverControls()
        if let theme = lastTheme, let call = currentCall {
            glyphView.configure(
                status: Self.glyphStatus(for: call),
                canExpand: lastCanExpand,
                isExpanded: lastIsExpanded,
                hovered: hovered,
                theme: theme,
                isDelegate: call.isDelegate,
                animated: true)
        }
        applyLayerColors(animated: true)
    }

    /// Collapsed, only the hugged header and its controls count as the row for hover; an
    /// expanded card is hovered anywhere, so its copy button stays reachable from the body.
    func hoverRegionContains(_ point: CGPoint) -> Bool {
        guard !lastIsExpanded else { return bounds.contains(point) }
        return hugRect.contains(point) || controlsRect.contains(point)
    }

    var peekAnchorRect: CGRect? {
        guard !lastIsExpanded, lastCanExpand, let call = currentCall, !Self.isEffectivelyRunning(call) else { return nil }
        return hugRect
    }

    func resetForTranscriptReuse() {
        lastHovered = false
        relayout = nil
        liveClockCharCount = 0
        clockNow = nil
        trailingMeta = nil
        textView.layer?.removeAnimation(forKey: "pcode.row.settle")
        setSelectedRange(nil)
        setCurtainRevealProgress(nil)
        primaryTextView?.inkSweepFrontier = nil
        layer?.removeAllAnimations()
        glyphView.reset()
        modelBadgeView.reset()
        elapsedLabel.isHidden = true
        elapsedLabel.stringValue = ""
        copyButton.cancelCopiedFlash()
        copyButton.isHidden = true
        inspectButton.isHidden = true
        headerTapButton.setHoverTint(nil)
        onToggle = nil
        onInspect = nil
        currentCall = nil
        lastIsExpanded = false
        lastCanExpand = false
        showsCopy = false
        textToCopy = ""
        hugRect = .zero
        controlsRect = .zero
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

    /// Update the live elapsed clock in-place while a command is running (no document
    /// relayout): its width is reserved for the widest clock, so nothing shifts.
    func updateLiveElapsed(now: Date = Date()) {
        guard let call = currentCall, call.isRunning else { return }
        let text = call.liveElapsedText(now: now)
        if (text?.count ?? 0) != liveClockCharCount, let relayout {
            // The clock gained a character (9.9s to 10s, 59m to 1h): widen its slot once.
            clockNow = now
            relayout()
            clockNow = nil
        }
        if let label = Self.trailingLabel(meta: trailingMeta, clock: text) {
            elapsedLabel.stringValue = label
            elapsedLabel.isHidden = false
        } else {
            elapsedLabel.stringValue = ""
            elapsedLabel.isHidden = true
        }
    }

    /// The trailing label's text: metadata, then the clock (`"j7 · 5 lines · 14s"`).
    static func trailingLabel(meta: String?, clock: String?) -> String? {
        let parts = [meta, clock].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The text a collapsed row shows after its name: a shell row's purpose and outcome
    /// (`collapsedShellSubject`), any other call's summary.
    static func collapsedSummary(for call: PCodePeekToolCall) -> String {
        call.collapsedSummaryText
    }

    /// Metadata that rides in the trailing label ahead of the clock, so it never truncates
    /// or shifts the row's text: the job id, and (collapsed) how many lines expanding shows.
    static func trailingMetaText(for call: PCodePeekToolCall, isExpanded: Bool) -> String? {
        guard !call.isDelegate else { return nil }
        var parts: [String] = []
        if call.isShellLike, let id = call.jobID { parts.append(id) }
        // A running launch row's output is its "started in the background" result until a
        // stream feeds it; counting those lines would misreport the job's progress.
        let countsLines = !(call.isBackgroundJob && call.isRunning && !call.streamsOutput)
        if !isExpanded, countsLines {
            let count = expandableLineCount(for: call)
            // A summary that already states a line count (`read a.py → lines 1-2 · 2 lines`)
            // gets no second, differently counted one.
            let summaryCountsLines = collapsedSummary(for: call)
                .range(of: #"\b\d+ lines?\b"#, options: .regularExpression) != nil
            if count > 0, !summaryCountsLines {
                parts.append(count == 1 ? "1 line" : "\(count) lines")
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Number of lines in the expandable payload (output if present, otherwise multiline summary).
    /// Excludes a job's trailing `[jN · outcome · elapsed]` status envelope so settled counts
    /// reflect only what the command printed, and prefers the uncapped `outputLineCount` when
    /// live command output was clipped for rendering.
    static func expandableLineCount(for call: PCodePeekToolCall) -> Int {
        if let counted = call.outputLineCount {
            return counted
        }
        if !call.output.isEmpty {
            return outputLineCountMemo.count(id: call.id, output: call.output, isShellLike: call.isShellLike) {
                let body = call.isShellLike ? PCodePeekToolCall.stripJobEnvelope(call.output) : call.output
                return Self.countLines(body)
            }
        }
        let summary = call.summaryText
        if summary.contains("\n") {
            return Self.countLines(summary)
        }
        return 0
    }

    /// Output line counts by call, so the many re-configures of a card whose output has not
    /// changed (hover, clock ticks, sibling rows streaming) skip the envelope regex and the
    /// scan. An entry is reused only while the output is the same string. Entries share the
    /// transcript's output storage; the small cap limits what a closed transcript leaves alive.
    static let outputLineCountMemo = OutputLineCountMemo()

    final class OutputLineCountMemo: @unchecked Sendable {
        static let capacity = 256

        private struct Entry {
            let output: String
            let isShellLike: Bool
            let count: Int
        }

        private let lock = NSLock()
        private var entries: [Int: Entry] = [:]

        func count(id: Int, output: String, isShellLike: Bool, compute: () -> Int) -> Int {
            lock.lock()
            // Equal strings sharing storage compare in O(1); a changed output costs one
            // memcmp, far less than the envelope regex and line scan it saves.
            if let entry = entries[id], entry.isShellLike == isShellLike, entry.output == output {
                lock.unlock()
                return entry.count
            }
            lock.unlock()
            let counted = compute()
            lock.lock()
            if entries.count >= Self.capacity { entries.removeAll(keepingCapacity: true) }
            entries[id] = Entry(output: output, isShellLike: isShellLike, count: counted)
            lock.unlock()
            return counted
        }
    }

    /// Lines in `raw`, ignoring one trailing newline: the number of `"\n"` characters plus one.
    /// Counts UTF-8 bytes without allocating; a CR LF pair is a single `Character` that is not
    /// `"\n"`, so an LF right after a CR is not a break (matching `split(separator: "\n")`).
    static func countLines(_ raw: String) -> Int {
        var s = raw[...]
        if s.last?.isNewline == true {
            s = s.dropLast()
        }
        guard !s.isEmpty else { return 0 }
        var count = 1
        var previous: UInt8 = 0
        for byte in s.utf8 {
            if byte == 0x0A, previous != 0x0D { count += 1 }
            previous = byte
        }
        return count
    }

    /// A sub-agent stays visually active while either it or any of its nested calls is running.
    static func isEffectivelyRunning(_ call: PCodePeekToolCall) -> Bool {
        call.isRunning || (call.isDelegate && (call.nestedSummary?.runningCount ?? 0) > 0)
    }

    /// The last non-blank line a running shell-like call has printed, bounded for one row;
    /// nil for delegates, background jobs nothing is streaming into (their output is the
    /// launch result, and their height stays a fixed single line), any other call, before
    /// output, or before the call has run long enough to be worth a second line
    /// (`PCodePeekToolCall.showsLiveOutput`).
    static func latestOutputLine(for call: PCodePeekToolCall, now: Date = Date()) -> String? {
        guard call.isRunning, call.isShellLike, !call.isDelegate,
              !call.isBackgroundJob || call.streamsOutput,
              call.showsLiveOutput(now: now)
        else { return nil }
        guard let line = call.output.split(separator: "\n").last(where: {
            !$0.trimmingCharacters(in: .whitespaces).isEmpty
        }) else { return nil }
        let text = String(line).trimmingCharacters(in: .whitespaces)
        return text.count > 200 ? String(text.prefix(200)) + "…" : text
    }

    /// The host formats a delegation as `role · task → outcome`. Preserve named roles
    /// and nontrivial outcomes, including a task that itself contains an arrow.
    private static func delegateTitle(_ summary: String) -> String {
        var title = summary.prefix { !$0.isNewline }.trimmingCharacters(in: .whitespaces)
        for prefix in ["Sub-agent · ", "worker · "] where title.hasPrefix(prefix) {
            title.removeFirst(prefix.count)
        }
        let completed = " → Completed"
        if title.hasSuffix(completed) { title.removeLast(completed.count) }
        return title.isEmpty || title == "worker" ? "Sub-agent" : title
    }

    private static func isStoppedDelegate(_ call: PCodePeekToolCall) -> Bool {
        guard call.isDelegate else { return false }
        return ["Stopped", "Cancelled", "Canceled", "Did not complete"].contains { outcome in
            call.detail.hasSuffix(" → " + outcome) || call.detail == outcome
        }
    }

    /// A successful delegate gets a checkmark. Ordinary tools stay quiet.
    static func glyphStatus(for call: PCodePeekToolCall) -> PCodeRowDisclosureGlyph.Status {
        if isEffectivelyRunning(call) { return .running }
        if isStoppedDelegate(call) { return .stopped }
        if call.failed { return .failed }
        if call.exitedNonZero { return .attention }
        return call.isDelegate ? .succeeded : .none
    }

    /// Spoken status for accessibility.
    static func statusLabel(for call: PCodePeekToolCall) -> String {
        if isEffectivelyRunning(call) { return "Running" }
        if isStoppedDelegate(call) { return "Stopped" }
        if call.failed { return "Failed" }
        if call.exitedNonZero { return "Exited \(call.exitCode ?? 0)" }
        return call.isDelegate ? "Sub-agent completed" : "Succeeded"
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
        let font = typography.codeNSFont(scale: 0.80)
        let small = typography.codeNSFont(scale: 0.78)
        let primary = PCodeToolRowHeader.primaryColor(theme, running: running)
        let secondary = PCodeToolRowHeader.secondaryColor(theme, running: running)
        let sepAttrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: PCodeToolRowHeader.separatorColor(theme),
            .paragraphStyle: style,
        ]
        func append(_ string: String, _ font: NSFont, _ color: NSColor) {
            out.append(NSAttributedString(
                string: string,
                attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style]))
        }

        // Sub-agents render as one steady line when collapsed: live ticker while running,
        // nested tool count once settled. The task is the subject, not the tool name.
        if call.isDelegate && !isExpanded {
            let title = NSFont.systemFont(ofSize: font.pointSize, weight: .medium)
            let detail = NSFont.systemFont(ofSize: small.pointSize)
            append(delegateTitle(summary), title, primary)
            if let nested = call.nestedSummary, nested.totalCount > 0 {
                if running {
                    if let ticker = nested.activeTicker, !ticker.isEmpty {
                        out.append(NSAttributedString(string: " · ", attributes: sepAttrs))
                        append(String(ticker.prefix { !$0.isNewline }), detail, theme.secondaryForeground.withAlphaComponent(0.78))
                    }
                } else {
                    out.append(NSAttributedString(string: " · ", attributes: sepAttrs))
                    append(nested.totalCount == 1 ? "1 tool" : "\(nested.totalCount) tools", detail, secondary)
                    if nested.failedCount > 0 {
                        out.append(NSAttributedString(string: " · ", attributes: sepAttrs))
                        append("\(nested.failedCount) failed", detail, secondary)
                    }
                }
            }
            return out
        }

        let collapsedSummary = Self.collapsedSummary(for: call)
        let rawDisplayName = call.displayName
        let isShellPrompt = rawDisplayName == "$"
        // Keep `"$"` for compact one-line commands; use `"shell"` when expanded (line 1 sits
        // above the command) or when no command text is present yet.
        let displayName = (isShellPrompt && (isExpanded || collapsedSummary.isEmpty))
            ? "shell"
            : rawDisplayName
        append(displayName, font, primary)

        let leadSeparator = displayName == "$" ? " " : "  "

        if isExpanded, call.isDelegate, let nested = call.nestedSummary, nested.totalCount > 0 {
            let countLabel = nested.totalCount == 1 ? "1 tool" : "\(nested.totalCount) tools"
            append(" · \(countLabel)", small, secondary)
            if nested.failedCount > 0 {
                append(" · \(nested.failedCount) failed", small, secondary)
            }
        }

        if isExpanded, !summary.isEmpty {
            append("\n" + summary, font, call.isDelegate
                ? theme.foreground.withAlphaComponent(0.84)
                : theme.secondaryForeground.withAlphaComponent(0.85))
        } else if !isExpanded, !collapsedSummary.isEmpty {
            let firstLine = collapsedSummary.split(separator: "\n", maxSplits: 1).first.map(String.init)
                ?? collapsedSummary
            append(leadSeparator + firstLine, font, secondary)
        }

        let exitTagCode: Int? = {
            guard !call.isRunning, let code = call.exitCode, code != 0 else { return nil }
            let marker = "exit \(code)"
            if (isExpanded ? summary : collapsedSummary).contains(marker) {
                return nil
            }
            return code
        }()
        if let code = exitTagCode {
            // Expanded, the tag stays on the header line, before the command.
            let tag = NSAttributedString(
                string: " · exit \(code)",
                attributes: [.font: small, .foregroundColor: secondary, .paragraphStyle: style])
            if isExpanded, !summary.isEmpty {
                let headerEnd = (out.string as NSString).range(of: "\n").location
                out.insert(tag, at: headerEnd == NSNotFound ? out.length : headerEnd)
            } else {
                out.append(tag)
            }
        }

        // The line count and job id ride in the trailing label (`trailingMetaText`).
        if !isExpanded, call.isRunning, let latest = latestOutputLine(for: call, now: now) {
            // A running command's newest line, on a line of its own so a long command on
            // the header can't push it out of view. A dim connector sits under the `$` and
            // the text starts on the header text's column; the spinner already says live.
            let column = ceil((displayName + leadSeparator as NSString).size(withAttributes: [.font: font]).width)
            let liveStyle = (style.mutableCopy() as? NSMutableParagraphStyle) ?? style
            liveStyle.paragraphSpacingBefore = 2
            liveStyle.tabStops = [NSTextTab(textAlignment: .left, location: column)]
            liveStyle.defaultTabInterval = column
            out.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: style]))
            out.append(NSAttributedString(
                string: "⎿\t",
                attributes: [
                    .font: font,
                    .foregroundColor: PCodeToolRowHeader.separatorColor(theme),
                    .paragraphStyle: liveStyle,
                ]))
            out.append(NSAttributedString(
                string: latest,
                attributes: [.font: font, .foregroundColor: secondary, .paragraphStyle: liveStyle]))
        }

        // Lazy tool output rendering: only format/append output when expanded.
        if isExpanded {
            if !call.output.isEmpty && call.isDelegate {
                // A sub-agent's report is Markdown written for a reader, not tool output.
                out.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: style]))
                out.append(PCodeTranscriptMarkdown.attributedString(
                    forProse: call.output, typography: typography, theme: theme, scale: 0.92))
            } else if !call.output.isEmpty {
                append("\n" + call.output, font, theme.foreground.withAlphaComponent(0.84))
            } else if call.isRunning {
                append("\nWaiting for output…", font, theme.secondaryForeground.withAlphaComponent(0.58))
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
        trailingMeta precomputedMeta: String?? = nil,
        onToggle: @escaping () -> Void,
        onInspect: (() -> Void)? = nil
    ) -> CGFloat {
        let header = PCodeToolRowHeader.self
        let expansionChanged = currentCall?.id == call.id && lastIsExpanded != isExpanded
        let compactDelegate = call.isDelegate && !isExpanded
        // Only the text changes; leave the clock and spinning glyph undisturbed.
        if compactDelegate, !expansionChanged, let previous = currentCall, previous.id == call.id,
           Self.isEffectivelyRunning(previous), Self.isEffectivelyRunning(call) {
            if previous.nestedSummary?.activeTicker != call.nestedSummary?.activeTicker {
                PCodeMotion.crossfadeSettle(textView)
            }
        } else {
            textView.layer?.removeAnimation(forKey: "pcode.row.settle")
        }
        self.onToggle = onToggle
        self.onInspect = onInspect
        self.lastTheme = theme
        self.lastIsExpanded = isExpanded
        // The same call going from running to settled: fade between the two looks.
        let settlesInPlace = currentCall.map { $0.id == call.id && Self.isEffectivelyRunning($0) } ?? false
        self.currentCall = call
        self.textToCopy = !call.output.isEmpty ? call.output : call.summaryText

        let canExpand = call.canExpand
        lastCanExpand = canExpand
        showsCopy = isExpanded && !textToCopy.isEmpty
        let running = Self.isEffectivelyRunning(call)
        if settlesInPlace && !running {
            PCodeMotion.crossfadeSettle(self)
        }

        // A call held in its running look after it finished shows the time it took.
        let showLiveElapsed = running && call.startedAt != nil && !call.isClockFrozen
        let settledElapsedText: String? = (running && !call.isClockFrozen) ? nil : call.formattedElapsed
        // The live clock's slot fits its current text with every digit as wide as a zero,
        // so it ticks in place; it only re-lays out when the clock gains a character
        // (`updateLiveElapsed`), and never clips (100m0s and beyond).
        let liveClockText = showLiveElapsed ? call.liveElapsedText(now: clockNow ?? Date()) : nil
        liveClockCharCount = liveClockText?.count ?? 0
        // `precomputedMeta` is `.some(nil)` for a row known to have no metadata.
        trailingMeta = precomputedMeta ?? Self.trailingMetaText(for: call, isExpanded: isExpanded)
        let trailingText = Self.trailingLabel(
            meta: trailingMeta, clock: showLiveElapsed ? liveClockText : settledElapsedText)
        let durationWidth: CGFloat? = trailingText.map(header.durationWidth)
        let copyWidth: CGFloat = showsCopy ? max(64, ceil(copyButton.frame.width)) : 0
        let controlCount = onInspect != nil ? 1 : 0
        let controlsWidth = header.controlsWidth(count: controlCount)
            + (showsCopy ? copyWidth + header.controlGap : 0)

        let indent: CGFloat = compactDelegate ? 8 : 0
        let textX = header.textX + indent
        let badgeIdentity: PCodeWorkerIdentity? = call.isDelegate ? call.workerIdentity : nil
        let badgeLabel: String? = badgeIdentity.flatMap(PCodeDelegateModelBadgeView.displayLabel(for:))
        let intrinsicBadgeWidth: CGFloat? = badgeLabel.map(PCodeDelegateModelBadgeView.intrinsicWidth(for:))
        // Reserve controls on timed or badged rows so hovering never moves a badge or clock.
        let reserveControls: CGFloat = (lastHovered || durationWidth != nil || intrinsicBadgeWidth != nil)
            ? controlsWidth
            : 0
        let collapsedBadgeSize: CGSize?
        if !isExpanded, let intrinsic = intrinsicBadgeWidth {
            let available = header.maxTextWidth(
                rowWidth: width - indent,
                durationWidth: durationWidth,
                controlsWidth: reserveControls)
            let maxBadge = floor(available - Self.minCollapsedDelegateTextWidth - header.badgeGap)
            if maxBadge >= PCodeDelegateModelBadgeView.minimumWidth {
                collapsedBadgeSize = CGSize(
                    width: min(intrinsic, maxBadge),
                    height: PCodeDelegateModelBadgeView.height)
            } else {
                collapsedBadgeSize = nil
            }
        } else {
            collapsedBadgeSize = nil
        }
        let textWidth = isExpanded
            ? max(1, width - textX - Self.expandedTrailingPad)
            : header.maxTextWidth(
                rowWidth: width - indent,
                badgeWidth: collapsedBadgeSize?.width,
                durationWidth: durationWidth,
                controlsWidth: reserveControls)
        let textHeight = textView.configure(attributedText: attributedText, width: textWidth)
        textView.selectedRange = selectedRange
        let lineHeight = textView.lineFrames(limit: 1).frames.first?.height ?? textHeight
        let topPad = max(2, floor((header.height - lineHeight) * 0.5))
        textView.frame = CGRect(x: textX, y: topPad, width: textWidth, height: textHeight)

        let showBottomCollapse = canExpand && isExpanded
        let contentHeight = isExpanded
            ? max(header.height, textHeight + topPad + Self.expandedBottomPad)
            : max(header.height, textHeight + topPad * 2)
        let totalHeight = contentHeight + (showBottomCollapse ? Self.bottomCollapseBarHeight : 0)

        glyphView.frame = header.glyphFrame(headerHeight: header.height).offsetBy(dx: indent, dy: 0)
        glyphView.configure(
            status: Self.glyphStatus(for: call),
            canExpand: canExpand,
            isExpanded: isExpanded,
            hovered: lastHovered,
            theme: theme,
            isDelegate: call.isDelegate,
            animated: expansionChanged)

        let showRail = call.isDelegate
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        delegateAccentRail.isHidden = !showRail
        if showRail {
            delegateAccentRail.frame = CGRect(x: isExpanded ? 0 : 5, y: 0, width: isExpanded ? 2.5 : 1, height: totalHeight)
        }
        CATransaction.commit()

        let usedWidth = !isExpanded && durationWidth != nil ? textWidth : header.usedWidth(of: textView)
        let badgeSize: CGSize?
        if isExpanded, let intrinsic = intrinsicBadgeWidth {
            let durationSlot = durationWidth.map { $0 + header.durationGap } ?? 0
            let maxHeaderRight = width - header.trailingInset - header.hugTrailingPad - durationSlot
            let maxBadge = floor(maxHeaderRight - (textX + usedWidth) - header.badgeGap)
            if maxBadge >= PCodeDelegateModelBadgeView.minimumWidth {
                badgeSize = CGSize(
                    width: min(intrinsic, maxBadge),
                    height: PCodeDelegateModelBadgeView.height)
            } else {
                badgeSize = nil
            }
        } else {
            badgeSize = collapsedBadgeSize
        }
        let visibleLines = isExpanded ? 1 : textView.lineFrames(limit: 2).frames.count
        let layout = header.layout(
            usedTextWidth: indent + usedWidth,
            badgeSize: badgeSize,
            durationWidth: durationWidth,
            baseline: header.firstBaseline(of: textView),
            headerHeight: header.height,
            blockWidth: visibleLines > 1 ? header.usedWidth(of: textView, lines: visibleLines) : nil,
            blockMaxY: visibleLines > 1 ? textView.frame.minY + textHeight : nil)
        hugRect = layout.hugRect

        // Clicking the hugged header toggles; the rest of the row (and an expanded card's
        // command and output) stays plain selectable text. A drag still selects.
        headerTapButton.isHidden = !canExpand
        if canExpand {
            headerTapButton.frame = layout.hugRect
            headerTapButton.hitHeight = isExpanded ? max(1, topPad + lineHeight - layout.hugRect.minY - 1) : nil
            headerTapButton.toolTip = nil
            headerTapButton.setAccessibilityLabel(
                "\(isExpanded ? "Collapse" : "Expand") \(call.spokenDisplayName), \(Self.statusLabel(for: call))")
        }

        if let badgeIdentity, let badgeFrame = layout.badgeFrame {
            modelBadgeView.frame = badgeFrame
            modelBadgeView.configure(
                identity: badgeIdentity,
                running: running,
                theme: theme)
            modelBadgeView.isHidden = false
        } else {
            modelBadgeView.reset()
        }

        if let durationFrame = layout.durationFrame {
            elapsedLabel.frame = durationFrame
            let liveColor = header.runningDurationColor(theme)
            if showLiveElapsed {
                header.styleDuration(elapsedLabel, color: liveColor)
                updateLiveElapsed(now: clockNow ?? Date())
            } else if let trailingText {
                elapsedLabel.stringValue = trailingText
                header.styleDuration(
                    elapsedLabel,
                    color: running ? liveColor : header.durationColor(theme))
                elapsedLabel.isHidden = false
            }
        } else {
            elapsedLabel.isHidden = true
            elapsedLabel.stringValue = ""
        }

        // Hover-only controls sit right after the highlight: open in inspector, then copy.
        // (An expanded card's header can be wider than the room left; keep them inside.)
        var controlsX = header.controlsStartX(layout: layout, rowWidth: width, controlsWidth: controlsWidth)
        var controls = CGRect.zero
        if onInspect != nil {
            let symCfg = NSImage.SymbolConfiguration(pointSize: 10, weight: .medium)
            inspectButton.image = NSImage(systemSymbolName: "sidebar.right", accessibilityDescription: "Open in Inspector")?
                .withSymbolConfiguration(symCfg)
            inspectButton.toolTip = call.isDelegate
                ? "Open agent in Inspector"
                : (PCodeReadFileReference.isInspectableFileTool(call.name)
                    ? "Open file in Inspector"
                    : (call.isShellLike ? "Open command in Inspector" : "Open tool in Inspector"))
            inspectButton.contentTintColor = theme.secondaryForeground
            inspectButton.frame = CGRect(
                x: controlsX,
                y: layout.headerMidY - header.controlSize * 0.5,
                width: header.controlSize,
                height: header.controlSize)
            controls = inspectButton.frame
            controlsX = inspectButton.frame.maxX + header.controlGap
        }
        if showsCopy {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                copyButton.applyTheme(foreground: theme.secondaryForeground, background: .clear)
            }
            copyButton.frame = CGRect(
                x: controlsX,
                y: layout.headerMidY - header.controlSize * 0.5,
                width: copyWidth,
                height: header.controlSize)
            controls = controls.isEmpty ? copyButton.frame : controls.union(copyButton.frame)
        }
        controlsRect = layout.controlsHoverRect(controls)
        updateHoverControls()
        // Hovering changes how much room the text gets (above); re-run this layout then.
        relayout = (!isExpanded && controlsWidth > 0) || showLiveElapsed
            ? { [weak self] in
                _ = self?.configure(
                    call: call, isExpanded: isExpanded, attributedText: attributedText, width: width,
                    theme: theme, selectedRange: self?.textView.selectedRange,
                    onToggle: onToggle, onInspect: onInspect)
            }
            : nil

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

    private func updateHoverControls() {
        inspectButton.isHidden = onInspect == nil || !lastHovered
        copyButton.isHidden = !showsCopy || !lastHovered
    }

    private func applyLayerColors(animated: Bool = false) {
        guard let theme = lastTheme else { return }
        let isDelegate = currentCall?.isDelegate == true
        let bgColor: NSColor?
        let borderColor: NSColor?
        let railColor: NSColor?
        if lastIsExpanded {
            if isDelegate {
                let tint = PCodeToolRowHeader.delegateAccent(theme)
                railColor = tint.withAlphaComponent(theme.isDark ? 0.62 : 0.56)
                bgColor = tint.withAlphaComponent(theme.isDark ? 0.07 : 0.05)
                borderColor = tint.withAlphaComponent(theme.isDark ? 0.20 : 0.16)
            } else {
                railColor = nil
                bgColor = theme.toolBackground
                borderColor = theme.foreground.withAlphaComponent(theme.isDark ? 0.09 : 0.08)
            }
        } else {
            // A collapsed row is a line of quiet text at rest, running or settled; only the
            // hugged header lights up on hover.
            railColor = isDelegate ? PCodeToolRowHeader.delegateAccent(theme).withAlphaComponent(0.20) : nil
            bgColor = nil
            borderColor = nil
        }
        headerTapButton.setHoverTint(
            lastHovered && lastCanExpand ? PCodeToolRowHeader.hoverColor(theme) : nil,
            cornerRadius: PCodeToolRowHeader.hugCornerRadius,
            maskedCorners: PCodeToolRowHeader.allCorners,
            animated: animated)

        if !modelBadgeView.isHidden {
            modelBadgeView.applyAppearance()
        }

        effectiveAppearance.performAsCurrentDrawingAppearance {
            PCodeMotion.runLayerTransaction(animated: animated) {
                layer?.backgroundColor = bgColor?.cgColor
                layer?.cornerRadius = 6
                layer?.borderWidth = borderColor == nil ? 0 : 1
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
        let shouldToggle = !doc.previewedLink && !isDragging && !isMultiClick && transcriptDocumentView === doc && start.map {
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
    let glyphView = PCodeRowDisclosureGlyph()
    let elapsedLabel = NSTextField(labelWithString: "")
    let inspectButton = NSButton()
    let tapButton = PCodeDisclosureHeaderButton()
    private var onToggle: (() -> Void)?
    private var onInspect: (() -> Void)?
    private var lastTheme: PCodeTranscriptTheme?
    private var lastPayload: PCodeToolGroupPayload?
    private var lastIsExpanded = false
    private var lastHovered = false
    private var lastConfiguredGroupID: String?
    private var lastAbsorbPulse: UInt64 = 0
    private var hasConfigured = false
    /// The summary line's hover highlight and click target (chevron through duration).
    private(set) var hugRect: CGRect = .zero
    private var controlsRect: CGRect = .zero
    /// Re-runs the last `configure` (hovering changes the text's room).
    private var relayout: (() -> Void)?

    var primaryTextView: PCodeTextKit2BlockView? { textView }
    var selectableTextLength: Int { textView.textContentStorage.attributedString?.length ?? 0 }
    override var isFlipped: Bool { true }

    /// Height of the summary line, collapsed or expanded, settled or live.
    static let rowHeight: CGFloat = PCodeToolRowHeader.height

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true

        addSubview(glyphView)
        addSubview(textView)

        elapsedLabel.isEditable = false
        elapsedLabel.isSelectable = false
        elapsedLabel.drawsBackground = false
        elapsedLabel.isBezeled = false
        elapsedLabel.isHidden = true
        addSubview(elapsedLabel)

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
        if !lastIsExpanded { relayout?() }
        inspectButton.isHidden = (onInspect == nil) || !hovered
        if let theme = lastTheme, let payload = lastPayload {
            glyphView.configure(
                status: Self.glyphStatus(for: payload),
                canExpand: true,
                isExpanded: payload.isExpanded,
                hovered: hovered,
                theme: theme,
                animated: true)
        }
        applyLayerColors(animated: true)
    }

    func hoverRegionContains(_ point: CGPoint) -> Bool {
        guard !lastIsExpanded else { return bounds.contains(point) }
        return hugRect.contains(point) || controlsRect.contains(point)
    }

    var peekAnchorRect: CGRect? {
        guard let payload = lastPayload, !payload.isExpanded, payload.runningCount == 0,
              payload.windowEntries.isEmpty
        else { return nil }
        return hugRect
    }

    func resetForTranscriptReuse() {
        lastHovered = false
        relayout = nil
        lastConfiguredGroupID = nil
        lastAbsorbPulse = 0
        lastPayload = nil
        setSelectedRange(nil)
        setCurtainRevealProgress(nil)
        primaryTextView?.inkSweepFrontier = nil
        layer?.removeAllAnimations()
        glyphView.reset()
        elapsedLabel.isHidden = true
        elapsedLabel.stringValue = ""
        inspectButton.isHidden = true
        tapButton.setHoverTint(nil)
        onToggle = nil
        onInspect = nil
        lastIsExpanded = false
        hasConfigured = false
        hugRect = .zero
        controlsRect = .zero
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

    /// Single source of truth for rendered tool group summary text (shared by drawing, copy,
    /// and Find): the capped summary (`PCodeToolGroupPayload.summaryParts`), plus any live
    /// preview rows below it.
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

        let font = typography.codeNSFont(scale: 0.80)
        let sepAttrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: PCodeToolRowHeader.separatorColor(theme),
            .paragraphStyle: style,
        ]
        for (idx, part) in payload.summaryParts(capped: true).enumerated() {
            if idx > 0 {
                out.append(NSAttributedString(string: " · ", attributes: sepAttrs))
            }
            let color: NSColor
            switch part.role {
            case .head: color = PCodeToolRowHeader.primaryColor(theme, running: payload.runningCount > 0)
            case .running: color = theme.accent.withAlphaComponent(0.85)
            case .category, .more, .failed: color = PCodeToolRowHeader.secondaryColor(theme)
            }
            out.append(NSAttributedString(
                string: part.text,
                attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style]))
        }
        for entry in payload.windowEntries {
            out.append(NSAttributedString(string: "\n", attributes: sepAttrs))
            appendWindowRow(entry, to: out, font: font, style: style, theme: theme)
        }
        return out
    }

    /// The gutter status for a group: running, every call failed, or some failed (muted);
    /// a group that simply succeeded shows just its chevron.
    static func glyphStatus(for payload: PCodeToolGroupPayload) -> PCodeRowDisclosureGlyph.Status {
        if payload.runningCount > 0 { return .running }
        if payload.failedCount > 0 {
            return payload.succeededCount == 0 ? .failed : .attention
        }
        return .none
    }

    static func statusLabel(for payload: PCodeToolGroupPayload) -> String {
        switch glyphStatus(for: payload) {
        case .running: return "Tools running"
        case .failed: return "Tools failed"
        case .attention: return "Tools completed with failures"
        case .stopped: return "Tools stopped"
        case .none, .succeeded: return "Tools completed"
        }
    }

    /// A window row's status glyph: running, failed, ran but exited non-zero, or ok.
    /// Tool failures and non-zero exits stay muted so nested calls read calmly.
    static func windowGlyph(for entry: PCodeToolGroupEntry, theme: PCodeTranscriptTheme) -> (String, NSColor) {
        if entry.isRunning { return ("◌", theme.accent) }
        if entry.failed { return ("✗", theme.toolFailureForeground) }
        if entry.exitedNonZero { return ("•", theme.secondaryForeground.withAlphaComponent(0.68)) }
        return ("✓", theme.secondaryForeground.withAlphaComponent(0.55))
    }

    /// One call as a single line: `name summary  duration`. Window rows (and the hover peek)
    /// share one text view, so the duration stays inline here.
    static func entryLine(_ entry: PCodeToolGroupEntry) -> (name: String, detail: String, elapsed: String?) {
        let name: String
        var detail: String
        let elapsed: String?
        switch entry.content {
        case .tool(let call):
            name = call.displayName
            detail = call.collapsedSummaryText
            elapsed = call.formattedElapsed
        case .diff(let diff):
            name = diff.displayToolName
            detail = PCodeDiffCardView.summaryLine(for: diff)
            if detail.hasPrefix(name) { detail = String(detail.dropFirst(name.count)) }
            elapsed = diff.formattedElapsed
        }
        let oneLine = detail
            .split(whereSeparator: \.isNewline)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        return (name, oneLine, elapsed)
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
        let line = entryLine(entry)
        out.append(NSAttributedString(
            string: "\(glyph) ",
            attributes: [.font: font, .foregroundColor: glyphColor, .paragraphStyle: style]))
        out.append(NSAttributedString(
            string: line.name,
            attributes: [.font: font, .foregroundColor: PCodeToolRowHeader.primaryColor(theme), .paragraphStyle: style]))
        var detail = line.detail
        if let elapsed = line.elapsed { detail += "  \(elapsed)" }
        if !detail.isEmpty {
            out.append(NSAttributedString(
                string: " \(detail)",
                attributes: [.font: font, .foregroundColor: PCodeToolRowHeader.secondaryColor(theme), .paragraphStyle: style]))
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
        onToggle: @escaping () -> Void,
        onInspect: (() -> Void)? = nil,
        inspectTooltip: String? = nil,
        fadeSummaryOnAbsorb: Bool = false
    ) -> CGFloat {
        let header = PCodeToolRowHeader.self
        let wasConfigured = hasConfigured
        let expansionChanged = wasConfigured && (lastIsExpanded != payload.isExpanded)
        let groupIdentity = groupID.isEmpty ? (payload.entries.first?.id ?? "") : groupID
        // A row just folded into this same group: dissolve the row to its new summary over
        // the fold instead of snapping it. On the row's own layer, so the text, the duration
        // and the hover shape that hugs them change together.
        if fadeSummaryOnAbsorb,
           wasConfigured,
           lastConfiguredGroupID == groupIdentity,
           payload.absorbPulse > lastAbsorbPulse,
           !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        {
            layer?.add(Self.summaryFadeTransition(), forKey: Self.summaryFadeKey)
        }

        self.onToggle = onToggle
        self.onInspect = onInspect
        self.lastTheme = theme
        self.lastPayload = payload
        self.lastIsExpanded = payload.isExpanded
        self.lastConfiguredGroupID = groupIdentity
        self.lastAbsorbPulse = payload.absorbPulse
        self.hasConfigured = true

        let elapsedText = payload.formattedTotalElapsed
        let durationWidth = elapsedText.map(header.durationWidth)
        let controlsWidth = header.controlsWidth(count: onInspect != nil ? 1 : 0)
        let textWidth = header.maxTextWidth(
            rowWidth: width,
            durationWidth: durationWidth,
            controlsWidth: lastHovered || durationWidth != nil ? controlsWidth : 0)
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
            totalHeight = max(Self.rowHeight, measuredHeight + 4)
            textHeight = measuredHeight
            textY = floor((totalHeight - textHeight) * 0.5)
        }
        textView.frame = CGRect(x: header.textX, y: textY, width: textWidth, height: textHeight)
        // Controls line up with the summary line, which is the whole row unless windowed.
        let headerHeight = windowRowCount > 0 ? Self.rowHeight : totalHeight

        glyphView.frame = header.glyphFrame(headerHeight: headerHeight)
        glyphView.configure(
            status: Self.glyphStatus(for: payload),
            canExpand: true,
            isExpanded: payload.isExpanded,
            hovered: lastHovered,
            theme: theme,
            animated: expansionChanged)

        // A live group's preview rows below the summary are part of the click target too.
        let layout = header.layout(
            usedTextWidth: durationWidth == nil ? header.usedWidth(of: textView) : textWidth,
            durationWidth: durationWidth,
            baseline: header.firstBaseline(of: textView),
            headerHeight: headerHeight,
            blockWidth: windowRowCount > 0 ? header.usedWidth(of: textView, lines: windowRowCount + 1) : nil,
            blockMaxY: windowRowCount > 0 ? textY + textHeight : nil)
        hugRect = layout.hugRect

        if let elapsedText, let frame = layout.durationFrame {
            elapsedLabel.stringValue = elapsedText
            header.styleDuration(elapsedLabel, color: header.durationColor(theme))
            elapsedLabel.isHidden = false
            elapsedLabel.frame = frame
        } else {
            elapsedLabel.isHidden = true
            elapsedLabel.stringValue = ""
        }

        controlsRect = .zero
        if onInspect != nil {
            let symCfg = NSImage.SymbolConfiguration(pointSize: 10, weight: .medium)
            inspectButton.image = NSImage(systemSymbolName: "sidebar.right", accessibilityDescription: "Show in Activity")?
                .withSymbolConfiguration(symCfg)
            inspectButton.toolTip = inspectTooltip ?? "Show in Activity"
            inspectButton.contentTintColor = theme.secondaryForeground
            inspectButton.frame = CGRect(
                x: header.controlsStartX(layout: layout, rowWidth: width, controlsWidth: controlsWidth),
                y: layout.headerMidY - header.controlSize * 0.5,
                width: header.controlSize,
                height: header.controlSize)
            inspectButton.isHidden = !lastHovered
            controlsRect = layout.controlsHoverRect(inspectButton.frame)
        } else {
            inspectButton.isHidden = true
        }

        relayout = onInspect != nil
            ? { [weak self] in
                _ = self?.configure(
                    payload: payload, groupID: groupID, attributedText: attributedText, width: width,
                    lineHeight: lineHeight, theme: theme, selectedRange: self?.textView.selectedRange,
                    onToggle: onToggle, onInspect: onInspect, inspectTooltip: inspectTooltip)
            }
            : nil

        tapButton.frame = layout.hugRect
        tapButton.toolTip = nil
        let expandLabel: String
        if payload.isWorkGroup {
            expandLabel = payload.isExpanded
                ? "Collapse work summary"
                : "Expand work summary: \(payload.fullSummaryText)"
        } else {
            expandLabel = payload.isExpanded
                ? "Collapse tool group"
                : "Expand \(payload.totalCount) tool calls: \(payload.fullSummaryText)"
        }
        tapButton.setAccessibilityLabel(expandLabel)

        applyLayerColors(animated: false)
        return totalHeight
    }

    /// A layer keeps any `CATransition` under this key whatever key it was added with.
    private static let summaryFadeKey = kCATransition

    /// The summary's old text dissolving into its new text, in step with the fold.
    static func summaryFadeTransition() -> CATransition {
        let fade = CATransition()
        fade.type = .fade
        fade.duration = PCodeMotion.scaled(PCodeMotion.foldDuration)
        fade.timingFunction = PCodeMotion.easeOutCubic
        return fade
    }

    /// Whether the summary is cross-fading to new text right now.
    var isSummaryFadeInFlight: Bool {
        layer?.animation(forKey: Self.summaryFadeKey) != nil
    }

    private func applyLayerColors(animated: Bool) {
        guard let theme = lastTheme else { return }
        let bgColor: NSColor?
        let borderColor: NSColor?
        if lastIsExpanded {
            bgColor = theme.foreground.withAlphaComponent(theme.isDark ? 0.055 : 0.042)
            borderColor = theme.foreground.withAlphaComponent(theme.isDark ? 0.10 : 0.09)
        } else {
            // A collapsed group is a line of quiet text, running or settled; only the hugged
            // summary lights up on hover.
            bgColor = nil
            borderColor = nil
        }
        tapButton.setHoverTint(
            lastHovered ? PCodeToolRowHeader.hoverColor(theme) : nil,
            cornerRadius: PCodeToolRowHeader.hugCornerRadius,
            maskedCorners: PCodeToolRowHeader.allCorners,
            animated: animated)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            PCodeMotion.runLayerTransaction(animated: animated) {
                layer?.backgroundColor = bgColor?.cgColor
                layer?.cornerRadius = 6
                layer?.borderWidth = borderColor == nil ? 0 : 1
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
    case agentHeading
    case info
    case warning
    case error
    /// An error a later retry got past: kept for the record, drawn calm (`markErrorNotesResolved`).
    case resolvedError
}

final class PCodeNoteRowView: NSView, PCodeTranscriptRowHosting {
    static let fontScale: CGFloat = 0.84

    let itemKind: PCodeTranscriptItem.Kind = .note
    let textView = PCodeTextKit2BlockView()
    private lazy var branchIcon: NSImageView = {
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: nil)
        addSubview(icon)
        return icon
    }()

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

    /// Bare URLs at least this long show as a short link (`host/path…`) rather than wrapping
    /// over several lines; the link itself still opens the whole URL.
    static let shortLinkThreshold = 60
    private static let shortLinkLength = 40
    private static let inlineCodeRegex = try! NSRegularExpression(pattern: #"`([^`\n]+)`"#)
    private static let bareURLRegex = try! NSRegularExpression(pattern: #"https?://[^\s<>"`]+"#)

    static func attributedText(
        for text: String,
        tone: PCodeNoteTone,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme
    ) -> NSAttributedString {
        let color: NSColor
        switch tone {
        case .agentHeading:
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            paragraph.minimumLineHeight = typography.lineHeight(scale: Self.fontScale)
            let size = typography.proseNSFont(scale: Self.fontScale).pointSize
            let heading = NSMutableAttributedString(string: text, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular),
                .foregroundColor: theme.secondaryForeground,
                .paragraphStyle: paragraph,
            ])
            guard let title = text.range(of: "Sub-agents") else { return heading }
            heading.addAttributes([
                .font: NSFont.systemFont(ofSize: size, weight: .semibold),
                .foregroundColor: theme.foreground.withAlphaComponent(0.84),
            ], range: NSRange(title, in: text))
            return heading
        case .info, .resolvedError:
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
        let base: [NSAttributedString.Key: Any] = [
            .font: typography.proseNSFont(scale: Self.fontScale),
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ]
        var code = base
        code[.font] = PCodeTypographySnapshot.withoutLigatures(
            typography.codeNSFont(scale: Self.fontScale * typography.inlineCodeScale))
        code[.pcodeInlineCodeFill] = theme.inlineCodeFill

        // Notes are plain text, not Markdown (paths and globs are full of `*` and `_`), but
        // `code` spans and links read better drawn than spelled out, as in an answer.
        let result = NSMutableAttributedString()
        let ns = text as NSString
        var cursor = 0
        for match in inlineCodeRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            appendLinkifying(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)),
                             attributes: base, theme: theme, to: result)
            result.append(NSAttributedString(string: ns.substring(with: match.range(at: 1)), attributes: code))
            cursor = NSMaxRange(match.range)
        }
        appendLinkifying(ns.substring(from: cursor), attributes: base, theme: theme, to: result)
        return result
    }

    private static func appendLinkifying(
        _ text: String,
        attributes: [NSAttributedString.Key: Any],
        theme: PCodeTranscriptTheme,
        to result: NSMutableAttributedString
    ) {
        let ns = text as NSString
        var cursor = 0
        for match in bareURLRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            var raw = ns.substring(with: match.range)
            while let last = raw.last, ".,;:!?)".contains(last) { raw.removeLast() }
            guard let url = URL(string: raw), url.host != nil else { continue }
            result.append(NSAttributedString(
                string: ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)),
                attributes: attributes))
            var link = attributes
            link[.link] = url
            link[.foregroundColor] = theme.linkColor
            result.append(NSAttributedString(string: shortLinkLabel(for: raw, url: url), attributes: link))
            cursor = match.range.location + (raw as NSString).length
        }
        result.append(NSAttributedString(string: ns.substring(from: cursor), attributes: attributes))
    }

    /// `https://accounts.example.com/o/oauth2/auth?client_id=…` reads as
    /// `accounts.example.com/o/oauth2/auth…`; a short URL is shown as written.
    static func shortLinkLabel(for raw: String, url: URL) -> String {
        guard raw.count >= shortLinkThreshold, let host = url.host else { return raw }
        let label = host + url.path
        return label.count > shortLinkLength ? String(label.prefix(shortLinkLength)) + "…" : label + "…"
    }

    func configure(
        attributedText: NSAttributedString,
        width: CGFloat,
        selectedRange: NSRange?,
        isAgentHeading: Bool = false
    ) -> CGFloat {
        let insets = NSEdgeInsets(top: 1, left: isAgentHeading ? 22 : 4, bottom: 1, right: 4)
        branchIcon.isHidden = !isAgentHeading
        if isAgentHeading, attributedText.length > 0 {
            branchIcon.contentTintColor = attributedText.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
            branchIcon.frame = CGRect(x: 3, y: 1, width: 14, height: 16)
        }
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
    private let headerView = PCodeFlippedContainerView()
    let glyphView = PCodeRowDisclosureGlyph()
    /// `edit path +2 −1`, drawn like every other tool row's text.
    let headerText = PCodeTextKit2BlockView()
    let elapsedLabel = NSTextField(labelWithString: "")
    private let copyButton = PCodeBlockActionButton(title: "Copy", symbol: "doc.on.doc")
    private let openFileButton = NSButton()
    private let inspectButton = NSButton()
    let headerTapButton = PCodeDisclosureHeaderButton()
    private let bottomCollapseButton = NSButton()
    private let dividerLayer = CALayer()
    private let bottomDivider = CALayer()

    private var patchToCopy: String = ""
    private var onToggle: (() -> Void)?
    private var onInspect: (() -> Void)?
    private var onInspectFile: (() -> Void)?
    private var lastTheme: PCodeTranscriptTheme?
    private var lastPayload: PCodeDiffPayload?
    private var lastIsExpanded: Bool = false
    private var lastCanExpand: Bool = false
    private var lastHovered: Bool = false
    /// The edit this row is previewing, so settling that same edit can fade in place.
    private var previewingCallID: String?
    /// The header's hover highlight and click target (chevron through duration).
    private(set) var hugRect: CGRect = .zero
    /// Re-runs the last `configure` (hovering changes the header text's room).
    private var relayout: (() -> Void)?
    private var controlsRect: CGRect = .zero

    var primaryTextView: PCodeTextKit2BlockView? { scrollView.isHidden ? nil : textView }
    var selectableTextLength: Int { scrollView.isHidden ? 0 : (textView.textContentStorage.attributedString?.length ?? 0) }
    override var isFlipped: Bool { true }

    static let headerHeight: CGFloat = PCodeToolRowHeader.height
    private static let bottomCollapseBarHeight: CGFloat = 24

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        headerView.wantsLayer = true
        headerView.layer?.addSublayer(dividerLayer)

        elapsedLabel.isEditable = false
        elapsedLabel.isSelectable = false
        elapsedLabel.drawsBackground = false
        elapsedLabel.isBezeled = false
        elapsedLabel.isHidden = true

        headerTapButton.target = self
        headerTapButton.action = #selector(togglePressed)

        copyButton.target = self
        copyButton.action = #selector(copyPatchPressed)
        copyButton.isHidden = true

        for button in [openFileButton, inspectButton] {
            button.isBordered = false
            button.title = ""
            button.imagePosition = .imageOnly
            button.target = self
            button.isHidden = true
        }
        openFileButton.action = #selector(openFilePressed)
        openFileButton.toolTip = "Open file in Inspector"
        inspectButton.action = #selector(inspectPressed)
        inspectButton.toolTip = "Open diff in Inspector"

        headerView.addSubview(glyphView)
        headerView.addSubview(headerText)
        headerView.addSubview(elapsedLabel)
        // Above the labels so a click on the hugged header toggles; below the buttons.
        headerView.addSubview(headerTapButton)
        headerView.addSubview(copyButton)
        headerView.addSubview(openFileButton)
        headerView.addSubview(inspectButton)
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
        if !lastIsExpanded { relayout?() }
        updateHoverControls()
        if let theme = lastTheme, let payload = lastPayload {
            glyphView.configure(
                status: Self.glyphStatus(for: payload),
                canExpand: lastCanExpand,
                isExpanded: lastIsExpanded,
                hovered: hovered,
                theme: theme,
                animated: true)
        }
        applyLayerColors(animated: true)
    }

    func hoverRegionContains(_ point: CGPoint) -> Bool {
        guard !lastIsExpanded else { return bounds.contains(point) }
        return hugRect.contains(point) || controlsRect.contains(point)
    }

    var peekAnchorRect: CGRect? {
        guard !lastIsExpanded, lastCanExpand, lastPayload?.isPreview == false else { return nil }
        return hugRect
    }

    func resetForTranscriptReuse() {
        lastHovered = false
        lastIsExpanded = false
        lastCanExpand = false
        lastPayload = nil
        relayout = nil
        previewingCallID = nil
        hugRect = .zero
        controlsRect = .zero
        setSelectedRange(nil)
        setCurtainRevealProgress(nil)
        textView.inkSweepFrontier = nil
        layer?.removeAllAnimations()
        scrollView.resetScrollOrigin()
        copyButton.cancelCopiedFlash()
        copyButton.isHidden = true
        openFileButton.isHidden = true
        inspectButton.isHidden = true
        headerTapButton.setHoverTint(nil)
        glyphView.reset()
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

    /// The collapsed header's text: tool, path (marked while previewing), and line stats.
    static func headerText(
        for payload: PCodeDiffPayload,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme
    ) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        let lineHeight = typography.lineHeight(scale: 0.84)
        style.minimumLineHeight = lineHeight
        style.maximumLineHeight = lineHeight
        style.lineBreakMode = .byTruncatingMiddle
        let font = typography.codeNSFont(scale: 0.80)
        let small = typography.codeNSFont(scale: 0.78)
        let out = NSMutableAttributedString()
        func append(_ text: String, _ font: NSFont, _ color: NSColor) {
            out.append(NSAttributedString(
                string: text,
                attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style]))
        }
        append(payload.displayToolName, font, PCodeToolRowHeader.primaryColor(theme, running: payload.isPreview))
        let path = payload.isPreview ? "\(payload.path) (preview)" : payload.path
        if !path.isEmpty {
            append("  \(path)", font, PCodeToolRowHeader.secondaryColor(theme, running: payload.isPreview))
        }
        let statsAlpha: CGFloat = theme.isDark ? 0.72 : 0.80
        if payload.added > 0 {
            append("  +\(payload.added)", small, NSColor.systemGreen.withAlphaComponent(statsAlpha))
        }
        if payload.removed > 0 {
            append(payload.added > 0 ? " −\(payload.removed)" : "  −\(payload.removed)", small, NSColor.systemRed.withAlphaComponent(statsAlpha))
        }
        return out
    }

    /// The gutter status for an edit: a live preview spins, a failed edit gets the cross,
    /// and an applied one shows just its chevron.
    static func glyphStatus(for payload: PCodeDiffPayload) -> PCodeRowDisclosureGlyph.Status {
        if payload.isPreview { return .running }
        return payload.failed ? .failed : .none
    }

    static func attributedPatch(
        for payload: PCodeDiffPayload,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme
    ) -> NSAttributedString {
        attributedPatch(payload.patch, maxLines: 200, typography: typography, theme: theme)
    }

    /// `patch` coloured line by line, at most `maxLines` of it (the hover peek shows the start).
    static func attributedPatch(
        _ patch: String,
        maxLines: Int,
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
        let rawLines = patch.split(separator: "\n", omittingEmptySubsequences: false)
        let capped = rawLines.prefix(maxLines)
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
        if rawLines.count > maxLines {
            out.append(NSAttributedString(
                string: "\n… (\(rawLines.count - maxLines) more diff lines)",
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
        onToggle: @escaping () -> Void,
        onInspect: (() -> Void)? = nil,
        onInspectFile: (() -> Void)? = nil
    ) -> CGFloat {
        let header = PCodeToolRowHeader.self
        let expansionChanged = lastPayload?.callID == payload.callID && lastIsExpanded != isExpanded
        scrollView.transcriptDocumentView = documentView
        patchToCopy = payload.patch
        self.onToggle = onToggle
        self.onInspect = onInspect
        self.onInspectFile = onInspectFile
        lastTheme = theme
        lastPayload = payload
        lastIsExpanded = isExpanded

        let canExpand = !payload.patch.isEmpty
        lastCanExpand = canExpand
        let padX = PCodeCodeBlockView.textInsetX
        let padY: CGFloat = 8
        let headerHeight = Self.headerHeight

        // The same edit going from preview to applied: fade between the two looks.
        if !payload.isPreview, previewingCallID == payload.callID {
            PCodeMotion.crossfadeSettle(self)
        }
        previewingCallID = payload.isPreview ? payload.callID : nil

        headerView.frame = CGRect(x: 0, y: 0, width: width, height: headerHeight)
        glyphView.frame = header.glyphFrame(headerHeight: headerHeight)
        glyphView.configure(
            status: Self.glyphStatus(for: payload),
            canExpand: canExpand,
            isExpanded: isExpanded,
            hovered: lastHovered,
            theme: theme,
            animated: expansionChanged)

        // One quiet line, like every other collapsed tool row: `edit path +2 −1  0.1s`.
        let headerAttr = Self.headerText(for: payload, typography: typography, theme: theme)
        let elapsedText = payload.formattedElapsed
        let durationWidth = elapsedText.map(header.durationWidth)
        let showBody = canExpand && isExpanded
        let copyW: CGFloat = showBody ? max(54, copyButton.frame.width + 8) : 0
        let controlCount = (onInspect != nil ? 1 : 0) + (onInspectFile != nil ? 1 : 0)
        let controlsWidth = header.controlsWidth(count: controlCount) + (showBody ? copyW + header.controlGap : 0)
        let maxTextWidth = header.maxTextWidth(
            rowWidth: width,
            durationWidth: durationWidth,
            controlsWidth: (isExpanded || lastHovered || durationWidth != nil) ? controlsWidth : 0)

        let headerTextHeight = headerText.configure(attributedText: headerAttr, width: maxTextWidth)
        headerText.frame = CGRect(
            x: header.textX,
            y: floor((headerHeight - headerTextHeight) * 0.5),
            width: maxTextWidth,
            height: headerTextHeight)
        let usedWidth = durationWidth == nil ? header.usedWidth(of: headerText) : maxTextWidth

        let layout = header.layout(
            usedTextWidth: usedWidth,
            durationWidth: durationWidth,
            baseline: header.firstBaseline(of: headerText),
            headerHeight: headerHeight)
        hugRect = layout.hugRect
        elapsedLabel.isHidden = elapsedText == nil
        elapsedLabel.stringValue = elapsedText ?? ""
        if let frame = layout.durationFrame {
            header.styleDuration(elapsedLabel, color: header.durationColor(theme))
            elapsedLabel.frame = frame
        }

        headerTapButton.isHidden = !canExpand
        headerTapButton.frame = layout.hugRect
        headerTapButton.setAccessibilityLabel(
            "\(isExpanded ? "Collapse" : "Expand") \(payload.displayToolName) \(payload.path)"
                + (payload.failed ? ", Failed" : ""))

        // Hover-only controls right after the highlight: inspect, open file, then copy.
        var controlsX = header.controlsStartX(layout: layout, rowWidth: width, controlsWidth: controlsWidth)
        var controls = CGRect.zero
        func place(_ view: NSView, width controlWidth: CGFloat) {
            view.frame = CGRect(
                x: controlsX,
                y: layout.headerMidY - header.controlSize * 0.5,
                width: controlWidth,
                height: header.controlSize)
            controls = controls.isEmpty ? view.frame : controls.union(view.frame)
            controlsX = view.frame.maxX + header.controlGap
        }
        let symCfg = NSImage.SymbolConfiguration(pointSize: 10, weight: .medium)
        if onInspect != nil {
            inspectButton.image = NSImage(systemSymbolName: "sidebar.right", accessibilityDescription: "Open diff in Inspector")?
                .withSymbolConfiguration(symCfg)
            inspectButton.contentTintColor = theme.secondaryForeground
            place(inspectButton, width: header.controlSize)
        }
        if onInspectFile != nil {
            openFileButton.image = NSImage(systemSymbolName: "doc.text", accessibilityDescription: "Open file in Inspector")?
                .withSymbolConfiguration(symCfg)
            openFileButton.contentTintColor = theme.secondaryForeground
            place(openFileButton, width: header.controlSize)
        }
        if showBody {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                copyButton.applyTheme(foreground: theme.secondaryForeground, background: .clear)
            }
            place(copyButton, width: copyW)
        }
        controlsRect = layout.controlsHoverRect(controls)
        updateHoverControls()
        relayout = (!isExpanded && controlCount > 0)
            ? { [weak self] in
                _ = self?.configure(
                    payload: payload, isExpanded: isExpanded, attributedPatch: attributedPatch, width: width,
                    naturalWidth: naturalWidth, typography: typography, theme: theme, documentView: documentView,
                    selectedRange: selectedRange, onToggle: onToggle, onInspect: onInspect, onInspectFile: onInspectFile)
            }
            : nil

        dividerLayer.isHidden = !showBody
        dividerLayer.frame = CGRect(x: 0, y: headerHeight - 1, width: width, height: 1)

        if !showBody {
            scrollView.isHidden = true
            bottomCollapseButton.isHidden = true
            bottomDivider.isHidden = true
            applyLayerColors()
            return headerHeight
        }

        // The patch starts on the same left edge as the header text (and the prose).
        let bodyX = header.textX
        let contentWidth = max(1, width - bodyX - padX)
        // `naturalWidth` is `PCodeCodeBlockView.naturalWidth` of the patch, cached per revision.
        let layoutWidth = max(contentWidth, naturalWidth - padX * 2)
        let textHeight = attributedPatch.length > 0
            ? textView.configure(attributedText: attributedPatch, width: layoutWidth)
            : 0
        textView.selectedRange = selectedRange
        textView.frame = CGRect(x: 0, y: 0, width: layoutWidth, height: textHeight)

        scrollView.isHidden = textHeight <= 0
        scrollView.frame = CGRect(x: bodyX, y: headerHeight + padY, width: contentWidth, height: textHeight)

        let contentBottom = headerHeight + (textHeight > 0 ? textHeight + padY * 2 : 0)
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

        applyLayerColors()
        return contentBottom + Self.bottomCollapseBarHeight
    }

    private func updateHoverControls() {
        inspectButton.isHidden = onInspect == nil || !lastHovered
        openFileButton.isHidden = onInspectFile == nil || !lastHovered
        copyButton.isHidden = !(lastCanExpand && lastIsExpanded) || !lastHovered
    }

    private func applyLayerColors(animated: Bool = false) {
        guard let theme = lastTheme else { return }
        let expanded = lastIsExpanded
        headerTapButton.setHoverTint(
            lastHovered && lastCanExpand ? PCodeToolRowHeader.hoverColor(theme) : nil,
            cornerRadius: PCodeToolRowHeader.hugCornerRadius,
            maskedCorners: PCodeToolRowHeader.allCorners,
            animated: animated)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            PCodeMotion.runLayerTransaction(animated: animated) {
                // Collapsed, an edit is a line of quiet text; expanded, a code card.
                layer?.backgroundColor = expanded ? theme.codeBackground.cgColor : nil
                layer?.cornerRadius = 8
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
            inlineCodeForeground: theme.secondaryForeground,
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
