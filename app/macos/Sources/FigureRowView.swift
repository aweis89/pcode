import AppKit
import CoreMedia
import SwiftUI

/// A view in a row that takes its own clicks and pointer, rather than the transcript's.
protocol TranscriptControl: NSView {}

/// A drawn `chart`, `compare`, `svg` or `mermaid` block.
final class FigureRowView: NSView, TranscriptRowHosting {
    let itemKind: TranscriptItem.Kind = .figure
    /// Nothing here is laid out as text; a selection across the row still copies its source.
    let primaryTextView: TextKit2BlockView? = nil
    private(set) var selectableTextLength = 0

    private let card = CALayer()
    private var chart: ChartHost?
    private(set) var comparison: ComparisonView?
    private(set) var clips: ClipComparisonView?
    private(set) var drawing: DrawingView?
    private var pending: PendingDrawingView?
    private(set) var layoutControl: ComparisonLayoutControl?
    let expandButton = BlockActionButton.widthExpandButton(symbolPointSize: 11)
    private var shown: (figure: TranscriptFigure, theme: TranscriptTheme, reserve: CGFloat)?
    private var controlOriginX: CGFloat = 0
    private var onToggleWidth: (() -> Void)?
    private var showsExpand = false
    private var isWidthExpanded = false
    private var isHovered = false
    private var usesOverlayPill = false

    static let padding = CGSize(width: 16, height: 14)
    private static let expandButtonSize = CGSize(width: 24, height: 20)
    private static let clipPillSize = CGSize(width: 26, height: 22)
    private static let controlGap: CGFloat = 6

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        card.cornerRadius = 8
        card.cornerCurve = .continuous
        card.borderWidth = 1
        layer?.addSublayer(card)
        expandButton.isHidden = true
        expandButton.target = self
        expandButton.action = #selector(expandWidthPressed)
        addSubview(expandButton)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setSelectedRange(_ range: NSRange?) {
        card.borderColor = (range?.length ?? 0) > 0 ? NSColor.controlAccentColor.cgColor : borderColor
    }

    private var borderColor: CGColor? {
        shown.map { $0.theme.foreground.withAlphaComponent($0.theme.isDark ? 0.10 : 0.12).cgColor }
    }

    /// `sizes` are the comparison's pictures as first measured, so a file that changes later
    /// can't move what is below.
    static func height(
        of figure: TranscriptFigure, sizes: [CGSize?], width: CGFloat, layout: ComparisonLayout = .slider,
        canExpandWidth: Bool = false
    ) -> CGFloat {
        switch figure {
        case .chart: return ChartFigure.height
        case .drawing(let drawing):
            // Never lower than the row that held its place.
            return max(PendingDrawingView.height, drawing.fitted(max(1, width - padding.width * 2)).height + padding.height * 2)
        case .pending: return PendingDrawingView.height
        case .comparison(let spec) where spec.hasClips:
            return ClipComparisonView.fitted(sizes, width: width).height
        case .comparison(let spec):
            let resolved = ComparisonLayout.available(for: spec.sides.count).contains(layout)
                ? layout : (spec.isPair ? .slider : .slideshow)
            return top(sizes, canExpand: canExpandWidth)
                + ComparisonView.fitted(sizes, width: width, layout: resolved).height
        }
    }

    /// The room over a comparison for its control strip.
    private static func top(_ sizes: [CGSize?], canExpand: Bool) -> CGFloat {
        (ComparisonView.canChoose(sizes) || canExpand) ? ComparisonView.controlHeight : 0
    }

    /// Without `draws` (offscreen measuring) only the height is worked out.
    func configure(
        figure: TranscriptFigure, sourceLength: Int, sizes: [CGSize?], width: CGFloat, theme: TranscriptTheme,
        draws: Bool, ask: ((ComposerQuote) -> Void)?, layout: ComparisonLayout = .slider, isChosen: Bool = false,
        controlOriginX: CGFloat = 0,
        canExpandWidth: Bool = false,
        isWidthExpanded: Bool = false,
        onToggleWidth: (() -> Void)? = nil,
        choose: @escaping (ComparisonLayout) -> Void = { _ in }
    ) -> CGFloat {
        selectableTextLength = sourceLength
        let showExpand = canExpandWidth && onToggleWidth != nil
        let height = Self.height(
            of: figure, sizes: sizes, width: width, layout: layout,
            canExpandWidth: draws ? showExpand : canExpandWidth)
        guard draws else { return height }
        let chartReserve: CGFloat = showExpand ? 28 : 0
        let changed = shown.map {
            $0.figure != figure || $0.theme != theme || $0.reserve != chartReserve
        } ?? true
        shown = (figure, theme, chartReserve)
        self.controlOriginX = controlOriginX
        self.onToggleWidth = onToggleWidth
        self.showsExpand = showExpand
        self.isWidthExpanded = isWidthExpanded
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        card.frame = CGRect(x: 0, y: 0, width: width, height: height)
        card.backgroundColor = theme.codeBackground.cgColor
        card.borderColor = borderColor
        CATransaction.commit()
        card.isHidden = if case .comparison = figure { true } else { false }
        let inner = CGRect(
            x: Self.padding.width, y: Self.padding.height,
            width: max(0, width - Self.padding.width * 2),
            height: max(0, height - Self.padding.height * 2))
        expandButton.setWidthExpanded(isWidthExpanded)
        switch figure {
        case .drawing(let spec):
            drop(chart: true, comparison: true, clips: true, pending: true)
            usesOverlayPill = false
            let view = drawing ?? DrawingView()
            if drawing == nil { addSubview(view, positioned: .below, relativeTo: expandButton); drawing = view }
            view.ask = ask
            view.frame = inner
            if changed { view.show(spec, theme: theme) }
            expandButton.isHidden = !showExpand
            if showExpand {
                effectiveAppearance.performAsCurrentDrawingAppearance {
                    expandButton.layer?.cornerRadius = 4
                    expandButton.applyTheme(foreground: theme.secondaryForeground, background: .clear)
                }
                expandButton.frame = CGRect(
                    x: max(0, width - Self.padding.width - Self.expandButtonSize.width),
                    y: Self.padding.height - 1,
                    width: Self.expandButtonSize.width,
                    height: Self.expandButtonSize.height)
            }
        case .pending:
            drop(chart: true, comparison: true, clips: true, drawing: true)
            usesOverlayPill = false
            expandButton.isHidden = true
            let view = pending ?? PendingDrawingView()
            if pending == nil { addSubview(view, positioned: .below, relativeTo: expandButton); pending = view }
            view.frame = card.frame
            view.show(theme)
        case .chart(let spec):
            drop(comparison: true, clips: true, drawing: true, pending: true)
            usesOverlayPill = false
            let host = chart ?? ChartHost()
            if chart == nil { addSubview(host, positioned: .below, relativeTo: expandButton); chart = host }
            if changed { host.show(spec, theme: theme, trailingHeaderReserve: chartReserve) }
            host.ask = ask
            host.frame = inner
            expandButton.isHidden = !showExpand
            if showExpand {
                effectiveAppearance.performAsCurrentDrawingAppearance {
                    expandButton.layer?.cornerRadius = 4
                    expandButton.applyTheme(foreground: theme.secondaryForeground, background: .clear)
                }
                expandButton.frame = CGRect(
                    x: max(0, width - Self.padding.width - Self.expandButtonSize.width),
                    y: Self.padding.height - 1,
                    width: Self.expandButtonSize.width,
                    height: Self.expandButtonSize.height)
            }
        case .comparison(let spec) where spec.hasClips:
            drop(chart: true, comparison: true, drawing: true, pending: true)
            usesOverlayPill = true
            let view = clips?.spec == spec ? clips! : ClipComparisonView(spec)
            if view !== clips {
                drop(clips: true)
                addSubview(view, positioned: .below, relativeTo: expandButton)
                clips = view
            }
            view.ask = ask
            view.sizes = sizes
            let fitted = ClipComparisonView.fitted(sizes, width: width)
            view.frame = CGRect(origin: .zero, size: fitted)
            expandButton.isHidden = !showExpand
            if showExpand {
                expandButton.layer?.cornerRadius = 6
                expandButton.applyTheme(
                    foreground: .white,
                    background: NSColor.black.withAlphaComponent(0.68))
                expandButton.frame = CGRect(
                    x: max(8, fitted.width - Self.clipPillSize.width - 8),
                    y: 8,
                    width: Self.clipPillSize.width,
                    height: Self.clipPillSize.height)
            }
        case .comparison(let spec):
            drop(chart: true, clips: true, drawing: true, pending: true)
            usesOverlayPill = false
            let available = ComparisonLayout.available(for: spec.sides.count)
            let resolved = available.contains(layout) ? layout : (spec.isPair ? .slider : .slideshow)
            let view = comparison?.spec == spec ? comparison! : ComparisonView(spec)
            if view !== comparison {
                drop(comparison: true)
                addSubview(view, positioned: .below, relativeTo: expandButton)
                comparison = view
            }
            view.ask = ask
            view.choose = choose
            view.sizes = sizes
            view.isDark = theme.isDark
            view.largeLayout = isChosen ? resolved : (spec.layout.flatMap {
                available.contains($0) ? $0 : nil
            } ?? resolved)
            if view.arrangement != resolved { view.show(resolved) }
            view.frame = CGRect(
                origin: CGPoint(x: 0, y: Self.top(sizes, canExpand: showExpand)),
                size: ComparisonView.fitted(sizes, width: width, layout: resolved))
            placeComparisonControls(
                spec: spec, layout: resolved, sizes: sizes, theme: theme, width: width,
                showExpand: showExpand, choose: choose)
        }
        updateExpandButtonAlpha()
        return height
    }

    func setHovered(_ hovered: Bool) {
        isHovered = hovered
        updateExpandButtonAlpha()
    }

    private func updateExpandButtonAlpha() {
        if usesOverlayPill {
            let visible = showsExpand && (isHovered || isWidthExpanded)
            expandButton.isHidden = !visible
            expandButton.alphaValue = isHovered ? 1 : 0.85
        } else {
            expandButton.alphaValue = isHovered ? 1 : (isWidthExpanded ? 0.85 : AnswerActionsRowView.idleButtonAlpha)
        }
    }

    @objc private func expandWidthPressed() {
        onToggleWidth?()
    }

    /// Keep the comparison control strip aligned with the prose column's left edge even as
    /// the row expands or shifts horizontally during a resize.
    func setControlOriginX(_ originX: CGFloat) {
        controlOriginX = originX
        guard comparison != nil else { return }
        positionComparisonControls(inWidth: bounds.width)
    }

    private func placeComparisonControls(
        spec: ComparisonSpec, layout: ComparisonLayout, sizes: [CGSize?], theme: TranscriptTheme,
        width: CGFloat, showExpand: Bool, choose: @escaping (ComparisonLayout) -> Void
    ) {
        if ComparisonView.canChoose(sizes) {
            let control = layoutControl ?? ComparisonLayoutControl()
            if layoutControl == nil { addSubview(control); layoutControl = control }
            control.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
            control.show(layout, layouts: ComparisonLayout.available(for: spec.sides.count), choose: choose)
        } else {
            layoutControl?.removeFromSuperview()
            layoutControl = nil
        }
        expandButton.isHidden = !showExpand
        if showExpand {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                expandButton.layer?.cornerRadius = 4
                expandButton.applyTheme(foreground: theme.secondaryForeground, background: .clear)
            }
        }
        positionComparisonControls(inWidth: width)
    }

    private func positionComparisonControls(inWidth width: CGFloat) {
        let expandSize = Self.expandButtonSize
        let hasExpand = !expandButton.isHidden
        if let control = layoutControl {
            let segSize = control.fittingSize
            let totalW = segSize.width + (hasExpand ? Self.controlGap + expandSize.width : 0)
            let x = max(0, min(controlOriginX, width - totalW))
            let segFrame = CGRect(origin: CGPoint(x: x, y: 0), size: segSize)
            if control.frame != segFrame { control.frame = segFrame }
            if hasExpand {
                let expFrame = CGRect(
                    x: segFrame.maxX + Self.controlGap,
                    y: max(0, floor((segSize.height - expandSize.height) * 0.5)),
                    width: expandSize.width,
                    height: expandSize.height)
                if expandButton.frame != expFrame { expandButton.frame = expFrame }
            }
        } else if hasExpand {
            let x = max(0, min(controlOriginX, width - expandSize.width))
            let expFrame = CGRect(
                x: x,
                y: max(0, floor((ComparisonView.controlHeight - expandSize.height) * 0.5)),
                width: expandSize.width,
                height: expandSize.height)
            if expandButton.frame != expFrame { expandButton.frame = expFrame }
        }
    }

    /// What the row offers VoiceOver.
    var namedActions: [(String, () -> Void)] {
        var list = comparison?.namedActions ?? clips?.namedActions ?? drawing?.namedActions ?? []
        if showsExpand, let onToggleWidth {
            let title = isWidthExpanded ? BlockActionButton.collapseWidthTitle : BlockActionButton.expandWidthTitle
            list.append((title, onToggleWidth))
        }
        return list
    }

    private func drop(
        chart dropsChart: Bool = false, comparison dropsComparison: Bool = false, clips dropsClips: Bool = false,
        drawing dropsDrawing: Bool = false, pending dropsPending: Bool = false
    ) {
        if dropsChart { chart?.removeFromSuperview(); chart = nil }
        if dropsDrawing { drawing?.removeFromSuperview(); drawing = nil }
        if dropsPending { pending?.removeFromSuperview(); pending = nil }
        if dropsClips { clips?.removeFromSuperview(); clips = nil }
        if dropsComparison {
            comparison?.removeFromSuperview()
            comparison = nil
            layoutControl?.removeFromSuperview()
            layoutControl = nil
        }
    }

    func resetForTranscriptReuse() {
        drop(chart: true, comparison: true, clips: true, drawing: true, pending: true)
        shown = nil
        controlOriginX = 0
        onToggleWidth = nil
        showsExpand = false
        isWidthExpanded = false
        isHovered = false
        usesOverlayPill = false
        expandButton.isHidden = true
        expandButton.setWidthExpanded(false)
        selectableTextLength = 0
        setSelectedRange(nil)
        setCurtainRevealProgress(nil)
        layer?.removeAllAnimations()
    }
}

/// Holds a chart in the transcript and gives it a menu.
private final class ChartHost: NSView, TranscriptControl {
    var ask: ((ComposerQuote) -> Void)?
    private var spec: ChartSpec?
    private var theme: TranscriptTheme?
    private var host: NSHostingView<ChartFigure>?

    override var isFlipped: Bool { true }

    func show(_ spec: ChartSpec, theme: TranscriptTheme, trailingHeaderReserve: CGFloat = 0) {
        self.spec = spec
        self.theme = theme
        let view = ChartFigure(spec: spec, theme: theme, trailingHeaderReserve: trailingHeaderReserve)
        if let host {
            host.rootView = view
        } else {
            let made = NSHostingView(rootView: view)
            // The row decides the size; a chart must not ask for its own.
            made.sizingOptions = []
            made.autoresizingMask = [.width, .height]
            made.frame = bounds
            addSubview(made)
            host = made
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard event.clickCount == 2 else { return super.mouseDown(with: event) }
        openLarge()
    }

    private func openLarge() {
        if let spec, let theme { WorkspacePreview.showChart(spec, theme: theme, from: self) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let spec, let theme else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(BlockMenuItem("Open Large View") { [weak self] in self?.openLarge() })
        menu.addItem(.separator())
        if let ask {
            menu.addItem(BlockMenuItem("Add to Message") {
                let name = spec.title.isEmpty ? "the chart" : "the chart “\(spec.title)”"
                ComposerQuote(text: "\(name)\n\(spec.csvWithUnits)", origin: .reply).map(ask)
            })
        }
        menu.addItem(BlockMenuItem("Copy Chart") { ChartPicture.copy(spec, theme: theme) })
        menu.addItem(BlockMenuItem("Copy Data as CSV") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(spec.csvWithUnits, forType: .string)
        })
        return menu
    }
}

@MainActor enum ChartPicture {
    /// The chart as a picture on its own background, twice the size for a sharp paste.
    static func copy(_ spec: ChartSpec, theme: TranscriptTheme) {
        let renderer = ImageRenderer(content: ChartFigure(spec: spec, theme: theme)
            .frame(width: 760, height: 380)
            .padding(24)
            .background(Color(nsColor: theme.background)))
        renderer.scale = 2
        guard let image = renderer.nsImage else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
    }
}

// MARK: - Before and after

/// Chooses how a comparison shows its pictures.
final class ComparisonLayoutControl: NSSegmentedControl, TranscriptControl {
    private(set) var layouts: [ComparisonLayout] = []
    private var choose: (ComparisonLayout) -> Void = { _ in }

    convenience init() {
        self.init(frame: .zero)
        trackingMode = .selectOne
        controlSize = .small
        target = self
        action = #selector(chosen)
        setAccessibilityLabel("Comparison view")
        applyLayouts(ComparisonLayout.available(for: 2))
    }

    private func applyLayouts(_ newLayouts: [ComparisonLayout]) {
        guard newLayouts != layouts else { return }
        layouts = newLayouts
        segmentCount = newLayouts.count
        for (index, layout) in newLayouts.enumerated() {
            let image = NSImage(systemSymbolName: layout.symbol, accessibilityDescription: layout.title)
            setImage(image, forSegment: index)
            setWidth(30, forSegment: index)
            setToolTip(layout.title, forSegment: index)
        }
        invalidateIntrinsicContentSize()
    }

    func show(
        _ layout: ComparisonLayout,
        layouts: [ComparisonLayout] = ComparisonLayout.available(for: 2),
        choose: @escaping (ComparisonLayout) -> Void
    ) {
        applyLayouts(layouts)
        selectedSegment = layouts.firstIndex(of: layout) ?? 0
        self.choose = choose
    }

    @objc private func chosen() {
        guard layouts.indices.contains(selectedSegment) else { return }
        choose(layouts[selectedSegment])
    }
}

extension ComparisonLayout {
    var title: String {
        switch self {
        case .slider: "Slider"
        case .slideshow: "Slideshow"
        case .sideBySide: "Side by Side"
        case .stacked: "Stacked"
        }
    }

    fileprivate var symbol: String {
        switch self {
        case .slider: "arrow.left.and.right"
        case .slideshow: "photo.stack"
        case .sideBySide: "rectangle.split.2x1"
        case .stacked: "rectangle.split.1x2"
        }
    }
}

/// Two or more pictures, in one frame (slider for pairs, slideshow with filmstrip for 3+),
/// side by side, or stacked. Clicking opens them large.
final class ComparisonView: NSView, TranscriptControl {
    let spec: ComparisonSpec
    var ask: ((ComposerQuote) -> Void)?
    var choose: (ComparisonLayout) -> Void = { _ in }
    /// How it opens large, where there may be room for what the writer asked for.
    var largeLayout = ComparisonLayout.slider
    var isDark = true {
        didSet {
            if isDark != oldValue {
                filmstrip.style = .inline(isDark: isDark)
            }
        }
    }
    var sizes: [CGSize?] {
        didSet { allCanvases.forEach { $0.sizes = sizes } }
    }
    private(set) var arrangement = ComparisonLayout.slider
    private(set) var currentIndex: Int = 0

    /// The active primary canvas (slider, slideshow stage, or first pane).
    var canvas: ComparisonCanvas {
        switch arrangement {
        case .slider: sliderCanvas ?? panes[0]
        case .slideshow: slideshowCanvas ?? panes[0]
        case .sideBySide, .stacked: panes[0]
        }
    }

    private let sliderCanvas: ComparisonCanvas?
    private let slideshowCanvas: ComparisonCanvas?
    private let panes: [ComparisonCanvas]
    private var allCanvases: [ComparisonCanvas] {
        [sliderCanvas, slideshowCanvas].compactMap { $0 } + panes
    }
    private let labels: [NSTextField]
    private let counterPill: NSTextField
    private(set) lazy var prevButton = SlideshowNavButton(symbol: "chevron.left", title: "Previous slide") { [weak self] in
        self?.step(-1)
    }
    private(set) lazy var nextButton = SlideshowNavButton(symbol: "chevron.right", title: "Next slide") { [weak self] in
        self?.step(1)
    }
    private(set) var filmstrip: SlideshowFilmstripView
    private var pressed: NSPoint?
    private var isStageHovered = false { didSet { if isStageHovered != oldValue { updateNavAlpha() } } }
    /// Where the reader left the divider (pairs only).
    private var split: CGFloat = 0.5

    static let maxHeight = MarkdownImage.maxHeight
    static let gap: CGFloat = 8
    /// Gap between the slideshow stage and its thumbnail filmstrip.
    static let filmstripGap: CGFloat = 8
    static let filmstripHeight: CGFloat = SlideshowFilmstripView.Style.inline(isDark: true).height
    private static let minSlideshowWidth: CGFloat = 280
    /// The control's own line, over the pictures so it stays put when they change size.
    static let controlHeight: CGFloat = 28
    /// Narrower than this, a picture shrunk to go beside the others can't be read.
    private static let leastPaneWidth: CGFloat = 260

    /// Room for all pictures at one scale; a picture that is not there leaves a plain slot.
    static func fitted(_ sizes: [CGSize?], width: CGFloat, layout: ComparisonLayout = .slider) -> CGSize {
        let count = max(2, sizes.count)
        let whole = whole(sizes)
        let scale = scale(whole, count: count, width: width, layout: layout)
        let pane = CGSize(width: max(1, (whole.width * scale).rounded()), height: max(1, (whole.height * scale).rounded()))
        switch layout {
        case .slider:
            return pane
        case .slideshow:
            let totalWidth = min(width, max(pane.width, minSlideshowWidth))
            return CGSize(width: max(1, totalWidth), height: pane.height + filmstripGap + filmstripHeight)
        case .sideBySide:
            return CGSize(width: pane.width * CGFloat(count) + gap * CGFloat(count - 1), height: pane.height)
        case .stacked:
            return CGSize(width: pane.width, height: pane.height * CGFloat(count) + gap * CGFloat(count - 1))
        }
    }

    private static func scale(_ whole: CGSize, count: Int, width: CGFloat, layout: ComparisonLayout) -> CGFloat {
        switch layout {
        case .slider, .slideshow:
            return min(1, width / whole.width, maxHeight / whole.height)
        case .sideBySide:
            let room = max(CGFloat(count), width - gap * CGFloat(count - 1)) / CGFloat(count)
            return min(1, room / whole.width, maxHeight / whole.height)
        case .stacked:
            let paneHeight = max(CGFloat(count), maxHeight - gap * CGFloat(count - 1)) / CGFloat(count)
            return min(1, width / whole.width, paneHeight / whole.height)
        }
    }

    /// Wide, short strips (banners, toolbars) read better stacked than split down the middle.
    static func isWideStrip(_ sizes: [CGSize?]) -> Bool {
        guard !sizes.compactMap({ $0 }).isEmpty else { return false }
        let whole = whole(sizes)
        return whole.height > 0 && whole.width / whole.height >= 3
    }

    static func whole(_ sizes: [CGSize?]) -> CGSize {
        let known = sizes.compactMap { $0 }
        guard !known.isEmpty else { return CGSize(width: 480, height: 160) }
        return CGSize(width: known.map(\.width).max()!, height: known.map(\.height).max()!)
    }

    /// Whether there are at least two pictures to choose a layout for.
    static func canChoose(_ sizes: [CGSize?]) -> Bool {
        sizes.count >= 2 && sizes.compactMap({ $0 }).count >= 2
    }

    /// The reader's choice, else the writer's unless that would be too small to read, else
    /// next to each other when there is room, stacked for wide strips, or slider/slideshow.
    static func layout(
        for spec: ComparisonSpec, sizes: [CGSize?], width: CGFloat, chosen: ComparisonLayout?
    ) -> ComparisonLayout {
        let available = ComparisonLayout.available(for: spec.sides.count)
        let single: ComparisonLayout = spec.isPair ? .slider : .slideshow
        guard canChoose(sizes) else { return single }
        if let chosen, available.contains(chosen) { return chosen }
        let whole = whole(sizes)
        let count = spec.sides.count
        let beside = scale(whole, count: count, width: width, layout: .sideBySide)
        let singleScale = scale(whole, count: count, width: width, layout: single)
        let isNearlyAsBig = beside >= singleScale * 0.85
        let fallback: ComparisonLayout = isWideStrip(sizes) ? .stacked : single
        if let wanted = spec.layout, available.contains(wanted) {
            switch wanted {
            case .slider, .slideshow, .stacked: return wanted
            case .sideBySide:
                return isNearlyAsBig || whole.width * beside >= leastPaneWidth ? .sideBySide : fallback
            }
        }
        if spec.isPair {
            return isNearlyAsBig ? .sideBySide : fallback
        }
        // For 3+ pictures: stacked for wide strips unless tiny, side by side when each pane
        // stays readable (or barely shrinks), and slideshow on smaller screens.
        if isWideStrip(sizes) {
            return isNearlyAsBig ? .sideBySide : .stacked
        }
        return (isNearlyAsBig || whole.width * beside >= leastPaneWidth) ? .sideBySide : .slideshow
    }

    init(_ spec: ComparisonSpec) {
        self.spec = spec
        sizes = Array(repeating: nil, count: spec.sides.count)
        sliderCanvas = spec.isPair ? ComparisonCanvas(spec) : nil
        slideshowCanvas = spec.isPair ? nil : ComparisonCanvas(spec, sideIndex: 0)
        panes = spec.sides.indices.map { ComparisonCanvas(spec, sideIndex: $0) }
        labels = spec.sides.map { ComparisonView.pill($0.label) }
        counterPill = ComparisonView.counterBadge("1 / \(spec.sides.count)")
        filmstrip = SlideshowFilmstripView(style: .inline(isDark: true))
        super.init(frame: .zero)
        wantsLayer = true
        for canvas in allCanvases {
            canvas.layer?.cornerRadius = 8
            canvas.layer?.cornerCurve = .continuous
            canvas.layer?.masksToBounds = true
            addSubview(canvas)
        }
        labels.forEach(addSubview)
        addSubview(counterPill)
        addSubview(prevButton)
        addSubview(nextButton)
        addSubview(filmstrip)
        if !spec.isPair {
            filmstrip.setItems(spec.sides.map { SlideshowItem(file: $0.file, label: $0.label) }, selected: 0)
            filmstrip.onSelect = { [weak self] index in self?.selectSlide(index) }
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Compare \(spec.title)")
        show(spec.isPair ? .slider : .slideshow)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ layout: ComparisonLayout) {
        let resolved = ComparisonLayout.available(for: spec.sides.count).contains(layout)
            ? layout : (spec.isPair ? .slider : .slideshow)
        arrangement = resolved
        sliderCanvas?.isHidden = resolved != .slider
        slideshowCanvas?.isHidden = resolved != .slideshow
        let showPanes = resolved == .sideBySide || resolved == .stacked
        for pane in panes { pane.isHidden = !showPanes }
        let isSlideshow = resolved == .slideshow
        prevButton.isHidden = !isSlideshow
        nextButton.isHidden = !isSlideshow
        counterPill.isHidden = !isSlideshow
        filmstrip.isHidden = !isSlideshow
        if resolved == .slider {
            sliderCanvas?.split = split
        } else if isSlideshow {
            slideshowCanvas?.setSideIndex(currentIndex, animated: false)
            filmstrip.select(currentIndex, animated: false)
            updateCounter()
        }
        toolTip = resolved == .slider ? "Drag to compare, click to enlarge" : "Click to enlarge"
        updateNavAlpha()
        window?.invalidateCursorRects(for: self)
        needsLayout = true
    }

    func step(_ delta: Int, animated: Bool = true) {
        guard !spec.sides.isEmpty else { return }
        let next = (currentIndex + delta + spec.sides.count) % spec.sides.count
        selectSlide(next, animated: animated)
    }

    func selectSlide(_ index: Int, animated: Bool = true) {
        guard spec.sides.indices.contains(index) else { return }
        guard index != currentIndex else { return }
        currentIndex = index
        slideshowCanvas?.setSideIndex(index, animated: animated)
        filmstrip.select(index, animated: animated)
        updateCounter()
        needsLayout = true
    }

    private func updateCounter() {
        counterPill.stringValue = "\(currentIndex + 1) / \(spec.sides.count)"
    }

    private func updateNavAlpha() {
        let target: CGFloat = isStageHovered ? 1.0 : 0.78
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            prevButton.alphaValue = target
            nextButton.alphaValue = target
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                prevButton.animator().alphaValue = target
                nextButton.animator().alphaValue = target
            }
        }
    }

    static func pill(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        label.textColor = .white
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        label.wantsLayer = true
        label.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.6).cgColor
        label.layer?.cornerRadius = 5
        return label
    }

    private static func counterBadge(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        label.textColor = .white.withAlphaComponent(0.92)
        label.alignment = .center
        label.wantsLayer = true
        label.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.58).cgColor
        label.layer?.cornerRadius = 5
        return label
    }

    /// Name each side of one frame. A picture the divider has covered has no name to show.
    static func place(_ labels: [NSTextField], in bounds: CGRect, split: CGFloat) {
        let isShown = [split > 0, split < 1]
        for (index, label) in labels.enumerated() {
            guard index < 2 else { label.isHidden = true; continue }
            let size = label.intrinsicContentSize
            let width = min(size.width + 14, bounds.width / 2 - 12)
            place(label, width: width, x: index == 0 ? bounds.minX + 8 : bounds.maxX - width - 8, in: bounds)
            label.isHidden = label.isHidden || !isShown[index]
        }
    }

    /// Name each of N panes.
    static func place(_ labels: [NSTextField], in panes: [CGRect]) {
        for (label, pane) in zip(labels, panes) {
            place(label, width: min(label.intrinsicContentSize.width + 14, pane.width - 16), x: pane.minX + 8, in: pane)
        }
    }

    private static func place(_ label: NSTextField, width: CGFloat, x: CGFloat, in bounds: CGRect) {
        let height = label.intrinsicContentSize.height
        label.isHidden = width < 24 || bounds.height < height
        let y = bounds.height < height + 8
            ? bounds.minY + (bounds.height - height) / 2
            : bounds.maxY - height - 8
        label.frame = CGRect(x: x, y: y, width: max(0, width), height: height)
    }

    override var isFlipped: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { isStageHovered = true }
    override func mouseExited(with event: NSEvent) { isStageHovered = false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        if arrangement == .slideshow {
            if !prevButton.isHidden, hit === prevButton || hit.isDescendant(of: prevButton) { return prevButton }
            if !nextButton.isHidden, hit === nextButton || hit.isDescendant(of: nextButton) { return nextButton }
            if !filmstrip.isHidden, hit.isDescendant(of: filmstrip) { return hit }
        }
        return self
    }

    override func resetCursorRects() {
        let stageRect = arrangement == .slideshow
            ? CGRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - Self.filmstripGap - Self.filmstripHeight))
            : bounds
        addCursorRect(stageRect, cursor: arrangement == .slider ? .resizeLeftRight : .pointingHand)
    }

    override func layout() {
        super.layout()
        switch arrangement {
        case .slider:
            sliderCanvas?.frame = bounds
            Self.place(labels, in: bounds, split: split)
        case .slideshow:
            let stageHeight = max(1, bounds.height - Self.filmstripGap - Self.filmstripHeight)
            let whole = Self.whole(sizes)
            let scale = min(1, bounds.width / whole.width, stageHeight / whole.height)
            let picW = max(1, min(bounds.width, (whole.width * scale).rounded()))
            let picH = max(1, min(stageHeight, (whole.height * scale).rounded()))
            let stageRect = CGRect(
                x: floor((bounds.width - picW) / 2),
                y: floor((stageHeight - picH) / 2),
                width: picW,
                height: picH)
            slideshowCanvas?.frame = stageRect
            // Show only the active slide's label pill (bottom-left) and counter pill (bottom-right).
            let counterSize = counterPill.intrinsicContentSize
            let counterW = counterSize.width + 14
            let counterH = counterSize.height
            let counterY = stageRect.height < counterH + 8
                ? stageRect.minY + (stageRect.height - counterH) / 2
                : stageRect.maxY - counterH - 8
            counterPill.frame = CGRect(x: stageRect.maxX - counterW - 8, y: counterY, width: counterW, height: counterH)
            counterPill.isHidden = stageRect.width < counterW + 24 || stageRect.height < counterH
            let maxLabelW = max(0, (counterPill.isHidden ? stageRect.width - 16 : counterPill.frame.minX - stageRect.minX - 16))
            for (index, label) in labels.enumerated() {
                if index == currentIndex {
                    let labelW = min(label.intrinsicContentSize.width + 14, maxLabelW)
                    Self.place(label, width: labelW, x: stageRect.minX + 8, in: stageRect)
                } else {
                    label.isHidden = true
                }
            }
            let navSize = SlideshowNavButton.diameter
            let navY = stageRect.minY + floor((stageRect.height - navSize) / 2)
            let navInset: CGFloat = 10
            let showNav = stageRect.width >= navSize * 2 + navInset * 3 && stageRect.height >= navSize + 12
            prevButton.isHidden = !showNav
            nextButton.isHidden = !showNav
            prevButton.frame = CGRect(x: stageRect.minX + navInset, y: navY, width: navSize, height: navSize)
            nextButton.frame = CGRect(x: stageRect.maxX - navInset - navSize, y: navY, width: navSize, height: navSize)
            filmstrip.frame = CGRect(
                x: 0,
                y: stageHeight + Self.filmstripGap,
                width: bounds.width,
                height: Self.filmstripHeight)
        case .sideBySide:
            let count = max(1, panes.count)
            let width = max(0, bounds.width - Self.gap * CGFloat(count - 1)) / CGFloat(count)
            for (index, pane) in panes.enumerated() {
                pane.frame = CGRect(x: CGFloat(index) * (width + Self.gap), y: 0, width: width, height: bounds.height)
            }
            Self.place(labels, in: panes.map(\.frame))
        case .stacked:
            let count = max(1, panes.count)
            let height = max(0, bounds.height - Self.gap * CGFloat(count - 1)) / CGFloat(count)
            for (index, pane) in panes.enumerated() {
                pane.frame = CGRect(x: 0, y: CGFloat(index) * (height + Self.gap), width: bounds.width, height: height)
            }
            Self.place(labels, in: panes.map(\.frame))
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            ComparisonCanvas.load(allCanvases, maxPixels: 2400)
        }
    }

    override func mouseDown(with event: NSEvent) { pressed = event.locationInWindow }

    override func mouseDragged(with event: NSEvent) {
        if let pressed, abs(event.locationInWindow.x - pressed.x) < 3 { return }
        pressed = nil
        guard arrangement == .slider else { return }
        split = min(max(convert(event.locationInWindow, from: nil).x / max(1, bounds.width), 0), 1)
        sliderCanvas?.split = split
        needsLayout = true
    }

    override func mouseUp(with event: NSEvent) {
        if pressed != nil {
            let point = convert(event.locationInWindow, from: nil)
            let index: Int
            if arrangement == .slideshow {
                index = currentIndex
            } else if arrangement == .sideBySide || arrangement == .stacked,
                      let hitPane = panes.firstIndex(where: { $0.frame.contains(point) }) {
                index = hitPane
            } else {
                index = 0
            }
            open(initialIndex: index)
        }
        pressed = nil
    }

    @discardableResult private func open(initialIndex: Int = 0) -> Bool {
        let fallback: ComparisonLayout = spec.isPair ? .slider : .slideshow
        let layout = Self.canChoose(sizes) ? largeLayout : fallback
        return WorkspacePreview.showComparison(
            spec, sizes: sizes, layout: layout, initialIndex: initialIndex, choose: choose, ask: ask, from: self)
    }

    override func accessibilityPerformPress() -> Bool { open(initialIndex: currentIndex) }

    /// What the row offers VoiceOver, which sees the row and not the views in it.
    var namedActions: [(String, () -> Void)] {
        let available = ComparisonLayout.available(for: spec.sides.count)
        let others = Self.canChoose(sizes) ? available.filter { $0 != arrangement } : []
        var actions: [(String, () -> Void)] = [("Open large view", { [weak self] in
            self?.open(initialIndex: self?.currentIndex ?? 0)
        })]
        if arrangement == .slideshow {
            actions.append(("Next slide", { [weak self] in self?.step(1) }))
            actions.append(("Previous slide", { [weak self] in self?.step(-1) }))
        }
        actions += others.map { layout in ("Show \(layout.title)", { [weak self] in self?.choose(layout) }) }
        return actions
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(BlockMenuItem("Open Large View") { [weak self] in
            self?.open(initialIndex: self?.currentIndex ?? 0)
        })
        if Self.canChoose(sizes) {
            menu.addItem(.separator())
            for option in ComparisonLayout.available(for: spec.sides.count) {
                let item = BlockMenuItem(option.title) { [weak self] in self?.choose(option) }
                item.state = option == arrangement ? .on : .off
                menu.addItem(item)
            }
        }
        menu.addItem(.separator())
        if let ask {
            menu.addItem(BlockMenuItem("Add to Message") { [spec] in ComparisonView.quote(spec).map(ask) })
        }
        Self.addFileItems(for: spec, to: menu)
        return menu
    }

    static func addFileItems(for spec: ComparisonSpec, to menu: NSMenu) {
        for side in spec.sides {
            menu.addItem(BlockMenuItem("Copy \(side.label)") { MediaActions.copy(side.file) })
        }
        menu.addItem(BlockMenuItem("Show in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting(spec.files)
        })
    }

    /// `time` is the moment on screen, in clips.
    static func quote(_ spec: ComparisonSpec, at time: CMTime? = nil) -> ComposerQuote? {
        let label = spec.isPair ? "Both" : "All"
        let moment = time.map { "\n\(label) at \(MarkdownImage.timestamp($0.seconds, exact: true))" } ?? ""
        let lines = spec.sides.map { "\($0.label): \($0.path)" }.joined(separator: "\n")
        return ComposerQuote(text: "\(lines)\(moment)", origin: .reply)
    }
}

/// Either two pictures with a draggable divider (`sideIndex == nil`, pairs only),
/// or a single picture from a comparison (`sideIndex != nil`, which can also crossfade
/// between slides in slideshow mode). Under a `ZoomView`, panes zoom and pan as one.
final class ComparisonCanvas: NSView {
    private static let reader = DispatchQueue(label: "pcode.comparisons", qos: .userInitiated)

    let spec: ComparisonSpec
    /// Nil for a two-image slider canvas; otherwise the side index shown.
    private(set) var sideIndex: Int?
    var sizes: [CGSize?] { didSet { if sizes != oldValue { needsLayout = true } } }
    /// How far across the line is; the first picture is left of it (slider mode only).
    var split: CGFloat = 0.5 {
        didSet {
            split = min(max(split, 0), 1)
            place()
            onSplit()
        }
    }
    var onSplit: () -> Void = {}
    /// The line stays as thin however far in the reader zooms.
    var magnification: CGFloat = 1 { didSet { place() } }

    private let before = CALayer()
    private let after = CALayer()
    private let shown = CALayer()
    private let line = CALayer()
    private let grip = CALayer()
    private let single = CALayer()
    private var pictures: [CGImage?] = []
    private var hasLoaded = false

    init(_ spec: ComparisonSpec, sideIndex: Int? = nil) {
        self.spec = spec
        self.sideIndex = sideIndex
        self.sizes = Array(repeating: nil, count: spec.sides.count)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.quaternarySystemFill.cgColor
        if sideIndex == nil {
            shown.backgroundColor = NSColor.white.cgColor
            before.mask = shown
            line.backgroundColor = NSColor.white.cgColor
            line.shadowOpacity = 0.5
            line.shadowRadius = 2
            line.shadowOffset = .zero
            grip.backgroundColor = NSColor.white.cgColor
            grip.shadowOpacity = 0.35
            grip.shadowRadius = 3
            grip.shadowOffset = .zero
            grip.contentsGravity = .center
            let arrows = NSImage(systemSymbolName: "arrow.left.and.right", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 10, weight: .bold).applying(.init(paletteColors: [.darkGray])))
            grip.contents = arrows?.layerContents(forContentsScale: 3)
            grip.contentsScale = 3
            for part in [after, before, line, grip] { layer?.addSublayer(part) }
        } else {
            layer?.addSublayer(single)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    /// Switch a single-image canvas to show another side, with a subtle crossfade when animated.
    func setSideIndex(_ newIndex: Int, animated: Bool = true) {
        guard sideIndex != nil, spec.sides.indices.contains(newIndex) else { return }
        let changed = sideIndex != newIndex
        sideIndex = newIndex
        let picture = pictures.indices.contains(newIndex) ? pictures[newIndex] : nil
        if animated && changed && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.18
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            single.add(fade, forKey: "slideFade")
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        single.contents = picture
        CATransaction.commit()
        place()
    }

    /// Read the pictures once for all of `canvases`, which show the same comparison.
    static func load(
        _ canvases: [ComparisonCanvas],
        maxPixels: Int,
        onLoaded: (([CGImage?]) -> Void)? = nil
    ) {
        let waiting = canvases.filter { !$0.hasLoaded }
        guard let spec = waiting.first?.spec else { return }
        waiting.forEach { $0.hasLoaded = true }
        reader.async {
            let pictures = spec.files.map { MarkdownImage.thumbnail($0, maxPixels: maxPixels) }
            DispatchQueue.main.async {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                for canvas in waiting {
                    canvas.pictures = pictures
                    if let index = canvas.sideIndex {
                        canvas.single.contents = pictures.indices.contains(index) ? pictures[index] : nil
                    } else {
                        canvas.before.contents = pictures.indices.contains(0) ? pictures[0] : nil
                        canvas.after.contents = pictures.indices.contains(1) ? pictures[1] : nil
                    }
                }
                CATransaction.commit()
                onLoaded?(pictures)
            }
        }
    }

    override func layout() {
        super.layout()
        place()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        place()
    }

    /// Both/all from the top left at one scale: stretching one to match would hide a difference.
    private func place() {
        let whole = ComparisonView.whole(sizes)
        let scale = bounds.width / whole.width
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let index = sideIndex {
            let size = (sizes.indices.contains(index) ? sizes[index] : nil) ?? whole
            single.frame = CGRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale)
        } else {
            for (layer, size) in zip([before, after], sizes) {
                let size = size ?? whole
                layer.frame = CGRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale)
            }
            let x = bounds.width * split, thin = 2 / magnification, knob = 22 / magnification
            // Opaque under the first picture's side, or a see-through one would show both.
            shown.frame = CGRect(x: 0, y: 0, width: x, height: bounds.height)
            after.mask = after.mask ?? {
                let mask = CALayer()
                mask.backgroundColor = NSColor.white.cgColor
                return mask
            }()
            after.mask?.frame = CGRect(x: x, y: 0, width: max(0, bounds.width - x), height: bounds.height)
            line.frame = CGRect(x: x - thin / 2, y: 0, width: thin, height: bounds.height)
            grip.frame = CGRect(x: x - knob / 2, y: bounds.midY - knob / 2, width: knob, height: knob)
            grip.cornerRadius = knob / 2
            grip.contentsScale = 3 * magnification
            line.isHidden = split <= 0 || split >= 1
            grip.isHidden = line.isHidden
        }
        CATransaction.commit()
    }
}

// MARK: - SwiftUI reader wrapper (Peek & ResultMarkdown)

/// A `chart` or `compare` figure embedded in a SwiftUI answer reader such as Peek.
struct AnswerFigure: View {
    let figure: TranscriptFigure
    let sourceLength: Int
    let rowID: String
    let imagePreviews: MarkdownImage.Previews
    let theme: TranscriptTheme

    /// Updated when the reader switches comparison layouts so SwiftUI re-measures height.
    @State private var chosenLayout: ComparisonLayout?

    var body: some View {
        if case .comparison(let spec) = figure,
           Self.isUnavailable(spec, rowID: rowID, imagePreviews: imagePreviews)
        {
            UnavailableComparisonRow(spec: spec, isDark: theme.isDark)
        } else {
            AnswerFigureRepresentable(
                figure: figure,
                sourceLength: sourceLength,
                rowID: rowID,
                imagePreviews: imagePreviews,
                theme: theme,
                chosenLayout: chosenLayout
            ) { layout in
                if imagePreviews.choose(layout, row: rowID) || chosenLayout != layout {
                    chosenLayout = layout
                }
            }
        }
    }

    /// True when both sides of a comparison are missing or unreadable on disk.
    static func isUnavailable(
        _ spec: ComparisonSpec, rowID: String, imagePreviews: MarkdownImage.Previews
    ) -> Bool {
        let previews = imagePreviews(spec.files, row: rowID)
        return !previews.isEmpty && previews.allSatisfy { $0.extent == .unavailable }
    }

    static func fittedSize(
        for figure: TranscriptFigure, proposedWidth: CGFloat?, rowID: String,
        imagePreviews: MarkdownImage.Previews
    ) -> CGSize {
        let width = proposedWidth.flatMap { $0.isFinite ? max(1, $0) : nil } ?? 480
        let sizes = imagePreviews.sizes(in: figure, row: rowID)
        let layout = imagePreviews.layout(of: figure, row: rowID, width: width, isDrawn: false)
        let height = FigureRowView.height(of: figure, sizes: sizes, width: width, layout: layout)
        return CGSize(width: width, height: max(1, ceil(height)))
    }
}

private struct UnavailableComparisonRow: View {
    let spec: ComparisonSpec
    let isDark: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: spec.hasClips ? "film" : "photo.on.rectangle")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            Text("\(spec.sides.map(\.label).joined(separator: " / ")) — \(spec.hasClips ? "videos" : "images") unavailable")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .accessibilityElement(children: .combine)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.primary.opacity(isDark ? 0.05 : 0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
        .help(spec.sides.map(\.path).joined(separator: "\n"))
    }
}

private struct AnswerFigureRepresentable: NSViewRepresentable {
    let figure: TranscriptFigure
    let sourceLength: Int
    let rowID: String
    let imagePreviews: MarkdownImage.Previews
    let theme: TranscriptTheme
    let chosenLayout: ComparisonLayout?
    let onChoose: (ComparisonLayout) -> Void

    func makeNSView(context: Context) -> AnswerFigureHostView {
        AnswerFigureHostView()
    }

    func updateNSView(_ view: AnswerFigureHostView, context: Context) {
        view.update(
            figure: figure,
            sourceLength: sourceLength,
            rowID: rowID,
            imagePreviews: imagePreviews,
            theme: theme,
            chosenLayout: chosenLayout,
            onChoose: onChoose
        )
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: AnswerFigureHostView, context: Context) -> CGSize? {
        AnswerFigure.fittedSize(
            for: figure, proposedWidth: proposal.width, rowID: rowID, imagePreviews: imagePreviews)
    }
}

/// Hosts a `FigureRowView` inside SwiftUI and re-configures it whenever AppKit assigns a new width.
final class AnswerFigureHostView: NSView {
    private struct Config {
        let figure: TranscriptFigure
        let sourceLength: Int
        let rowID: String
        let imagePreviews: MarkdownImage.Previews
        let theme: TranscriptTheme
        let chosenLayout: ComparisonLayout?
        let onChoose: (ComparisonLayout) -> Void
    }

    private struct AppliedKey: Equatable {
        let figure: TranscriptFigure
        let rowID: String
        let width: CGFloat
        let theme: TranscriptTheme
        let layout: ComparisonLayout
        let isChosen: Bool
    }

    let figureRow = FigureRowView()
    private var config: Config?
    private var lastApplied: AppliedKey?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(figureRow)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(
        figure: TranscriptFigure,
        sourceLength: Int,
        rowID: String,
        imagePreviews: MarkdownImage.Previews,
        theme: TranscriptTheme,
        chosenLayout: ComparisonLayout?,
        onChoose: @escaping (ComparisonLayout) -> Void
    ) {
        config = Config(
            figure: figure,
            sourceLength: sourceLength,
            rowID: rowID,
            imagePreviews: imagePreviews,
            theme: theme,
            chosenLayout: chosenLayout,
            onChoose: onChoose
        )
        applyIfSized()
    }

    override func layout() {
        super.layout()
        figureRow.frame = bounds
        applyIfSized()
    }

    private func applyIfSized() {
        guard bounds.width > 1, let config else { return }
        let targetAppearance = NSAppearance(named: config.theme.isDark ? .darkAqua : .aqua)
        if appearance?.name != targetAppearance?.name {
            appearance = targetAppearance
        }
        let sizes = config.imagePreviews.sizes(in: config.figure, row: config.rowID)
        let layout = config.imagePreviews.layout(
            of: config.figure, row: config.rowID, width: bounds.width, isDrawn: true)
        let isChosen = config.imagePreviews.chosenLayouts[config.rowID] != nil
        let key = AppliedKey(
            figure: config.figure,
            rowID: config.rowID,
            width: bounds.width,
            theme: config.theme,
            layout: layout,
            isChosen: isChosen
        )
        guard key != lastApplied else { return }
        lastApplied = key
        _ = figureRow.configure(
            figure: config.figure,
            sourceLength: config.sourceLength,
            sizes: sizes,
            width: bounds.width,
            theme: config.theme,
            draws: true,
            ask: nil,
            layout: layout,
            isChosen: isChosen,
            controlOriginX: 0,
            choose: config.onChoose
        )
    }
}
