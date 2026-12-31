import AppKit
import CoreGraphics
import QuartzCore

/// Common interface for virtualized block views pooled by `TranscriptDocumentView`.
protocol TranscriptRowHosting: NSView {
    var itemKind: TranscriptItem.Kind { get }
    /// Primary text view for selection/link hit-testing (if applicable).
    var primaryTextView: TextKit2BlockView? { get }
    /// Set selection range in this item's local UTF-16 coordinates.
    func setSelectedRange(_ range: NSRange?)
    /// Mark every place these search words are (nil marks nothing).
    func setMarkedTerms(_ terms: SearchTerms?)
    /// Current selectable text UTF-16 length.
    var selectableTextLength: Int { get }
    /// UTF-16 caret offset into the selectable text for `point` (this row's coordinates), or
    /// `nil` when the row has no text layout to hit-test.
    func selectionOffset(at point: CGPoint) -> Int?
    /// The allowed link URL strictly under `point` (this row's coordinates).
    func linkURL(at point: CGPoint) -> URL?
    /// The text of the link under `point` (both in this row's coordinates), if it can be told.
    func linkRect(at point: CGPoint) -> CGRect?
    /// The paths, task IDs and hashes marked in an answer's text (`ReferenceLink`).
    var referenceMarkers: Set<URL> { get }
    /// Underline those of `referenceMarkers` that are in `confirmed`.
    func showReferences(_ confirmed: Set<URL>)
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
    func setCurtainRevealProgress(_ progress: CGFloat?, effect: RevealEffect, params: RevealEffectParams)
}

extension TranscriptRowHosting {
    func setHovered(_ hovered: Bool) {}

    func hoverRegionContains(_ point: CGPoint) -> Bool { true }

    var peekAnchorRect: CGRect? { nil }

    func setMarkedTerms(_ terms: SearchTerms?) {
        primaryTextView?.markedTerms = terms
    }

    func selectionOffset(at point: CGPoint) -> Int? {
        guard let textView = primaryTextView else { return nil }
        return textView.utf16Offset(at: textView.convert(point, from: self))
    }

    func linkURL(at point: CGPoint) -> URL? {
        guard let textView = primaryTextView else { return nil }
        return textView.linkURL(at: textView.convert(point, from: self))
    }

    func linkRect(at point: CGPoint) -> CGRect? {
        guard let textView = primaryTextView else { return nil }
        return textView.linkRect(at: textView.convert(point, from: self)).map { convert($0, from: textView) }
    }

    var referenceMarkers: Set<URL> { [] }

    func showReferences(_ confirmed: Set<URL>) {}

    func resetForTranscriptReuse() {
        setHovered(false)
        setSelectedRange(nil)
        setCurtainRevealProgress(nil)
        primaryTextView?.inkSweepFrontier = nil
        layer?.removeAllAnimations()
    }

    func setCurtainRevealProgress(_ progress: CGFloat?) {
        setCurtainRevealProgress(progress, effect: .feather, params: RevealEffectParams())
    }

    func setCurtainRevealProgress(_ progress: CGFloat?, effect: RevealEffect, params: RevealEffectParams) {
        setCurtainMask(progress, effect: effect, params: params)
    }

    /// The reveal of a one-line row. A wipe down a single line reads as the text popping in, so
    /// it stays hidden until its turn comes, then rises and fades in whole.
    func setOneLineRevealProgress(_ progress: CGFloat?) {
        if let progress, progress <= 0 {
            return setCurtainMask(0, effect: .feather, params: RevealEffectParams())
        }
        // A reader who closes a card part way through its reveal has seen its line already.
        let wasHidden = layer?.mask?.name == CurtainEdge.hiddenMaskName
        setCurtainMask(nil, effect: .feather, params: RevealEffectParams())
        if wasHidden, window != nil {
            layer?.playRowArrival(reduceMotion: Motion.appKitReduceMotion)
        }
    }

    func setCurtainMask(_ progress: CGFloat?, effect: RevealEffect, params: RevealEffectParams) {
        guard let layer else { return }
        guard let progress else {
            // Decorations only exist while the mask is set, so this stays one check per frame.
            guard layer.mask != nil else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.mask = nil
            CurtainEdge.removeAll(in: self, layer: layer)
            CATransaction.commit()
            return
        }

        let clamped = min(max(0, progress), 1)
        if clamped >= 1 {
            setCurtainMask(nil, effect: effect, params: params)
            return
        }

        let maskLayer: CAGradientLayer
        if let existing = layer.mask as? CAGradientLayer {
            maskLayer = existing
        } else {
            let created = CAGradientLayer()
            created.colors = RevealEffectRenderer.softEdge.map { CGColor(gray: 1, alpha: $0.alpha) }
            created.startPoint = CGPoint(x: 0.5, y: 0.0)
            created.endPoint = CGPoint(x: 0.5, y: 1.0)
            layer.mask = created
            maskLayer = created
        }

        maskLayer.name = clamped > 0 ? nil : CurtainEdge.hiddenMaskName

        let h = max(1, bounds.height)
        let featherFrac = CurtainEdge.featherFraction(rowHeight: h)
        let lead = clamped * (1.0 + featherFrac)
        let solidEnd = max(0.0, lead - featherFrac)
        // Room below the row for the soft edge to run off it, as stops can't be past the end.
        let reach = 1.0 + featherFrac

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        maskLayer.frame = CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: h * reach)
        maskLayer.locations = RevealEffectRenderer.softEdge.map {
            NSNumber(value: Double((solidEnd + (lead - solidEnd) * $0.location) / reach))
        }
        CurtainEdge.update(
            in: self, layer: layer, effect: effect, params: params,
            solidEndY: solidEnd * h, leadY: min(1.0, lead) * h)
        CATransaction.commit()
    }
}

/// Blur and accent-tint decorations riding a curtain reveal's soft edge. Both are sublayers of
/// the row's layer, so the curtain mask fades them with the edge; both are removed when the
/// reveal completes. Coordinates match the mask: y grows downward from the row's top.
extension CurtainEdge {
    /// A curtain's mask while nothing of its row shows yet.
    static let hiddenMaskName = "pcode.curtain.hidden"
    static let blurName = "pcode.curtain.blur"
    static let tintName = "pcode.curtain.tint"

    /// Set on the row layer while any decoration exists, so plain curtains never scan sublayers.
    private static let decoratedKey = "pcode.curtain.decorated"
    /// Last applied radius / tint, so unchanged params cost no per-frame layer writes.
    private static let appliedKey = "pcode.curtain.applied"

    static func layers(in layer: CALayer) -> [CALayer] {
        (layer.sublayers ?? []).filter { $0.name == blurName || $0.name == tintName }
    }

    /// Rows shorter than this get the plain soft edge. The tint is meant to ride the edge of a
    /// block; on a one-line row, such as a tool call, it covers the row and reads as a flash.
    static let minimumDecoratedHeight: CGFloat = 60
    /// From here on the decorations show in full. Between the two they grow with the row, so a
    /// block still being written doesn't gain them all at once.
    static let fullyDecoratedHeight: CGFloat = 120

    /// How strongly the edge is decorated, `0...1`. Once the leading edge is at the row's foot
    /// it falls with what is left to show, reaching 0 as the solid edge gets there, so nothing
    /// vanishes at full strength when the reveal ends.
    static func decorationStrength(rowHeight: CGFloat, solidEndY: CGFloat) -> CGFloat {
        let grown = (rowHeight - minimumDecoratedHeight) / (fullyDecoratedHeight - minimumDecoratedHeight)
        let feather = featherFraction(rowHeight: rowHeight) * rowHeight
        let left = (rowHeight - solidEndY) / max(1, feather)
        return min(1, max(0, grown)) * min(1, max(0, left))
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
        in view: NSView, layer: CALayer, effect: RevealEffect, params: RevealEffectParams,
        solidEndY: CGFloat, leadY: CGFloat
    ) {
        let height = view.bounds.height
        let isTallEnough = height > minimumDecoratedHeight
        let wantsBlur = isTallEnough && (effect == .blurRise || effect == .blurRiseTint) && params.blurRadius > 0
        let wantsTint = isTallEnough && effect.usesTint && params.tintStrength > 0
        guard wantsBlur || wantsTint else {
            removeAll(in: view, layer: layer)
            return
        }
        layer.setValue(true, forKey: decoratedKey)
        let strength = Float(decorationStrength(rowHeight: height, solidEndY: solidEndY))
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
            blurLayer.opacity = strength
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
            tintLayer.opacity = strength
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
        created.actions = ["position": NSNull(), "bounds": NSNull(), "frame": NSNull(), "colors": NSNull(), "opacity": NSNull()]
        layer.addSublayer(created)
        return created
    }
}

/// Inner horizontal `NSScrollView` for code blocks and wide tables.
///
/// - Forces `.overlay` scroller style so legacy scrollers never alter row heights.
/// - Latches gesture axis across finger lift + momentum phase and forwards vertical-dominant
///   scrolls to the outer `TranscriptScrollView` so vertical scrolling never gets trapped.
/// - Forwards mouse selection drags to `transcriptDocumentView` so cross-item selection
///   survives even if this row recycles offscreen during autoscroll.
final class HorizontalBlockScrollView: NSScrollView {
    weak var transcriptDocumentView: TranscriptDocumentView?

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
final class BlockActionButton: NSButton {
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

    /// The title's face; a code card's language label uses it too, to sit on the same baseline.
    static let titleFont = NSFont.systemFont(ofSize: 11, weight: .medium)

    static let expandWidthSymbol = "arrow.up.left.and.arrow.down.right"
    static let collapseWidthSymbol = "arrow.down.right.and.arrow.up.left"
    static let expandWidthTitle = "Expand in answer"
    static let collapseWidthTitle = "Shrink in answer"

    static func widthExpandButton(symbolPointSize: CGFloat = 10) -> BlockActionButton {
        let button = BlockActionButton(
            title: "",
            symbol: expandWidthSymbol,
            accessibilityTitle: expandWidthTitle,
            symbolPointSize: symbolPointSize)
        button.toolTip = expandWidthTitle
        button.setAccessibilityLabel(expandWidthTitle)
        return button
    }

    func setWidthExpanded(_ expanded: Bool) {
        setIdle(
            symbol: expanded ? Self.collapseWidthSymbol : Self.expandWidthSymbol,
            label: expanded ? Self.collapseWidthTitle : Self.expandWidthTitle)
    }

    /// Change what an icon-only button shows and says.
    func setIdle(symbol: String, label: String) {
        guard toolTip != label || idleSymbol != symbol || idleAccessibilityTitle != label else { return }
        idleSymbol = symbol
        idleAccessibilityTitle = label
        toolTip = label
        setAccessibilityLabel(label)
        if !isShowingCopied {
            applyIdleState()
        }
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

    /// Every settled transcript block gets copy buttons, and looking a symbol up in the
    /// asset catalog was most of the cost of a new row while an answer streams. The
    /// images are immutable and tinted when drawn, so buttons can share them.
    @MainActor private static var symbolImages: [String: NSImage] = [:]

    static func symbolImage(_ symbol: String, pointSize: CGFloat, accessibilityTitle: String) -> NSImage? {
        let key = "\(symbol)\u{1F}\(pointSize)\u{1F}\(accessibilityTitle)"
        if let cached = symbolImages[key] { return cached }
        let image = NSImage.symbol(symbol, accessibilityDescription: accessibilityTitle)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium))
        if let image { symbolImages[key] = image }
        return image
    }

    private func setTitle(_ text: String, symbol: String, accessibilityTitle: String, color: NSColor) {
        imagePosition = text.isEmpty ? .imageOnly : .imageLeading
        image = Self.symbolImage(symbol, pointSize: symbolPointSize, accessibilityTitle: accessibilityTitle)
        attributedTitle = NSAttributedString(
            string: text.isEmpty ? "" : " " + text,
            attributes: [
                .font: Self.titleFont,
                .foregroundColor: color,
            ])
        if !text.isEmpty || !idleTitle.isEmpty {
            sizeToFit()
        }
    }
}

final class FlippedContainerView: NSView {
    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0.01 else { return nil }
        return super.hitTest(point)
    }
}
