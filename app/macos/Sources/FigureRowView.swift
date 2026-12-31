import AppKit
import CoreMedia
import SwiftUI

/// A view in a row that takes its own clicks and pointer, rather than the transcript's.
protocol TranscriptControl: NSView {}

/// What a figure's row holds, for the buttons over it.
protocol FigureContent: TranscriptControl {
    func openLarge()
    func figureMenu() -> NSMenu?
}

extension FigureContent {
    /// Its menu with what only its row can do.
    var rowMenu: NSMenu? { (superview as? FigureRowView)?.figureMenu() ?? figureMenu() }
}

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
    private(set) var captions: [ComparisonCaption] = []
    /// The same buttons, in the same corner, as over a picture or a clip.
    let controls = MediaControls()
    private var shown: (figure: TranscriptFigure, theme: TranscriptTheme)?
    private var controlOriginX: CGFloat = 0
    private var onToggleWidth: (() -> Void)?
    private var isWidthExpanded = false
    private var isHovered = false
    private var hasRoomForControls = false

    static let padding = CGSize(width: 16, height: 14)

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        card.cornerRadius = 8
        card.cornerCurve = .continuous
        card.borderWidth = 1
        layer?.addSublayer(card)
        controls.add(.expand) { [weak self] in self?.onToggleWidth?() }
        controls.add(.large) { [weak self] in self?.content?.openLarge() }
        controls.add(.more) { [weak self] in
            guard let self else { return }
            figureMenu()?.popUp(positioning: nil, at: CGPoint(x: 0, y: controls.bounds.maxY + 4), in: controls)
        }
        controls.isHidden = true
        addSubview(controls)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func figureMenu() -> NSMenu? {
        guard let menu = content?.figureMenu() else { return nil }
        if onToggleWidth != nil {
            let title = isWidthExpanded ? BlockActionButton.collapseWidthTitle : BlockActionButton.expandWidthTitle
            menu.insertItem(BlockMenuItem(title) { [weak self] in self?.onToggleWidth?() }, at: 1)
        }
        return menu
    }

    private var content: FigureContent? { chart ?? comparison ?? clips ?? drawing }

    func setSelectedRange(_ range: NSRange?) {
        card.borderColor = (range?.length ?? 0) > 0 ? NSColor.controlAccentColor.cgColor : borderColor
    }

    private var borderColor: CGColor? {
        shown.map { $0.theme.foreground.withAlphaComponent($0.theme.isDark ? 0.10 : 0.12).cgColor }
    }

    /// `sizes` are the comparison's pictures as first measured, so a file that changes later
    /// can't move what is below.
    static func height(
        of figure: TranscriptFigure, sizes: [CGSize?], width: CGFloat, layout: ComparisonLayout = .slider
    ) -> CGFloat {
        switch figure {
        case .chart: return ChartFigure.height
        case .drawing(let drawing):
            // Never lower than the row that held its place.
            return max(PendingDrawingView.height, drawing.fitted(max(1, width - padding.width * 2)).height + padding.height * 2)
        case .pending: return PendingDrawingView.height
        case .comparison(let spec):
            return top(spec, sizes) + ComparisonPlan(spec, sizes: sizes, width: width, layout: layout).size.height
        }
    }

    /// The room over a comparison for the control that switches its view.
    private static func top(_ spec: ComparisonSpec, _ sizes: [CGSize?]) -> CGFloat {
        !spec.hasClips && ComparisonView.canChoose(sizes) ? ComparisonView.controlHeight : 0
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
        let height = Self.height(of: figure, sizes: sizes, width: width, layout: layout)
        guard draws else { return height }
        let changed = shown.map { $0.figure != figure || $0.theme != theme } ?? true
        shown = (figure, theme)
        self.controlOriginX = controlOriginX
        self.onToggleWidth = canExpandWidth ? onToggleWidth : nil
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
        /// Where the buttons go: inside this, at its top right corner.
        var corner = card.frame, leastHeight: CGFloat = 44
        switch figure {
        case .drawing(let spec):
            drop(chart: true, comparison: true, clips: true, pending: true)
            let view = drawing ?? DrawingView()
            if drawing == nil { addSubview(view, positioned: .below, relativeTo: controls); drawing = view }
            view.ask = ask
            view.frame = inner
            if changed { view.show(spec, theme: theme) }
        case .pending:
            drop(chart: true, comparison: true, clips: true, drawing: true)
            let view = pending ?? PendingDrawingView()
            if pending == nil { addSubview(view, positioned: .below, relativeTo: controls); pending = view }
            view.frame = card.frame
            view.show(theme)
        case .chart(let spec):
            drop(comparison: true, clips: true, drawing: true, pending: true)
            let host = chart ?? ChartHost()
            if chart == nil { addSubview(host, positioned: .below, relativeTo: controls); chart = host }
            if changed { host.show(spec, theme: theme) }
            host.ask = ask
            host.frame = inner
        case .comparison(let spec):
            let layout = spec.resolved(layout)
            let plan = ComparisonPlan(spec, sizes: sizes, width: width, layout: layout)
            let top = Self.top(spec, sizes)
            if spec.hasClips {
                drop(chart: true, comparison: true, drawing: true, pending: true)
                let view = clips?.spec == spec ? clips! : ClipComparisonView(spec)
                if view !== clips {
                    drop(clips: true)
                    addSubview(view, positioned: .below, relativeTo: controls)
                    clips = view
                }
                view.ask = ask
                view.sizes = sizes
                view.frame = plan.panes[0].offsetBy(dx: 0, dy: top)
            } else {
                drop(chart: true, clips: true, drawing: true, pending: true)
                let view = comparison?.spec == spec ? comparison! : ComparisonView(spec)
                if view !== comparison {
                    drop(comparison: true)
                    addSubview(view, positioned: .below, relativeTo: controls)
                    comparison = view
                }
                view.ask = ask
                view.choose = choose
                view.sizes = sizes
                view.isDark = theme.isDark
                // A view that isn't for this many pictures says nothing about the large one either.
                view.largeLayout = isChosen ? layout : spec.layout.flatMap { spec.resolved($0) == $0 ? $0 : nil } ?? layout
                view.onSlide = { [weak self] in self?.updateCaptions() }
                if view.arrangement != layout { view.show(layout) }
                view.frame = CGRect(origin: CGPoint(x: 0, y: top), size: plan.size)
                placeLayoutControl(spec: spec, layout: layout, sizes: sizes, theme: theme, width: width, choose: choose)
            }
            if changed { showCaptions(spec, theme: theme) }
            for (caption, frame) in zip(captions, plan.captions) { caption.frame = frame.offsetBy(dx: 0, dy: top) }
            updateCaptions()
            let panes = plan.panes.reduce(plan.panes[0]) { $0.union($1) }
            corner = CGRect(x: 0, y: top + panes.minY, width: panes.maxX, height: panes.height)
            if !spec.hasClips, layout == .slideshow {
                corner.size.height -= ComparisonView.filmstripGap + ComparisonView.filmstripHeight
                // Under a lower picture's corner is the arrow to the next one.
                leastHeight = 100
            }
        }
        placeControls(in: corner, leastHeight: leastHeight)
        return height
    }

    private func showCaptions(_ spec: ComparisonSpec, theme: TranscriptTheme) {
        captions.forEach { $0.removeFromSuperview() }
        captions = !spec.isDescribed ? [] : spec.sides.map {
            ComparisonCaption($0, foreground: theme.foreground, secondary: theme.secondaryForeground)
        }
        captions.forEach { addSubview($0, positioned: .below, relativeTo: controls) }
    }

    /// Slides take turns, and so do their headers.
    private func updateCaptions() {
        let slide = comparison.flatMap { $0.arrangement == .slideshow ? $0.currentIndex : nil }
        for (index, caption) in captions.enumerated() { caption.isHidden = slide.map { $0 != index } ?? false }
    }

    private func placeControls(in corner: CGRect, leastHeight: CGFloat) {
        controls.expandButton?.isHidden = onToggleWidth == nil
        controls.showExpanded(isWidthExpanded)
        let size = controls.fittingSize
        controls.frame = CGRect(x: corner.maxX - size.width - 8, y: corner.minY + 8, width: size.width, height: size.height)
        // As over a picture: one the size of an icon has no room for them, and its menu does the same.
        hasRoomForControls = content != nil && corner.width >= 160 && corner.height >= leastHeight
        updateControls()
    }

    func setHovered(_ hovered: Bool) {
        isHovered = hovered
        updateControls()
    }

    /// Hidden, not only clear, so they never take a click meant for what is under them.
    private func updateControls() { controls.isHidden = !(isHovered && hasRoomForControls) }

    /// Keep a comparison's view control aligned with the prose column's left edge even as
    /// the row expands or shifts horizontally during a resize.
    func setControlOriginX(_ originX: CGFloat) {
        controlOriginX = originX
        positionLayoutControl(inWidth: bounds.width)
    }

    private func placeLayoutControl(
        spec: ComparisonSpec, layout: ComparisonLayout, sizes: [CGSize?], theme: TranscriptTheme,
        width: CGFloat, choose: @escaping (ComparisonLayout) -> Void
    ) {
        guard ComparisonView.canChoose(sizes) else {
            layoutControl?.removeFromSuperview()
            layoutControl = nil
            return
        }
        let control = layoutControl ?? ComparisonLayoutControl()
        if layoutControl == nil { addSubview(control); layoutControl = control }
        control.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        control.show(layout, layouts: ComparisonLayout.available(for: spec.sides.count), choose: choose)
        positionLayoutControl(inWidth: width)
    }

    private func positionLayoutControl(inWidth width: CGFloat) {
        guard let control = layoutControl else { return }
        let size = control.fittingSize
        let frame = CGRect(origin: CGPoint(x: max(0, min(controlOriginX, width - size.width)), y: 0), size: size)
        if control.frame != frame { control.frame = frame }
    }

    /// What the row offers VoiceOver.
    var namedActions: [(String, () -> Void)] {
        var list = comparison?.namedActions ?? clips?.namedActions ?? drawing?.namedActions ?? []
        if let onToggleWidth {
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
        if dropsClips, dropsComparison {
            captions.forEach { $0.removeFromSuperview() }
            captions = []
        }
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
        isWidthExpanded = false
        isHovered = false
        hasRoomForControls = false
        updateControls()
        selectableTextLength = 0
        setSelectedRange(nil)
        setCurtainRevealProgress(nil)
        layer?.removeAllAnimations()
    }
}

/// Holds a chart in the transcript and gives it a menu.
private final class ChartHost: NSView, FigureContent {
    var ask: ((ComposerQuote) -> Void)?
    private var spec: ChartSpec?
    private var theme: TranscriptTheme?
    private var host: NSHostingView<ChartFigure>?

    override var isFlipped: Bool { true }

    func show(_ spec: ChartSpec, theme: TranscriptTheme) {
        self.spec = spec
        self.theme = theme
        let view = ChartFigure(spec: spec, theme: theme, trailingHeaderReserve: MediaControls.width)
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

    func openLarge() {
        if let spec, let theme { WorkspacePreview.showChart(spec, theme: theme, from: self) }
    }

    override func menu(for event: NSEvent) -> NSMenu? { rowMenu }

    func figureMenu() -> NSMenu? {
        guard let spec, let theme else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(BlockMenuItem("Open Large View") { [weak self] in self?.openLarge() })
        menu.addItem(.separator())
        if let ask {
            menu.addItem(BlockMenuItem("Add to Message") {
                let name = spec.title.isEmpty ? "the chart" : "the chart “\(spec.title)”"
                ComposerQuote(text: "\(name)\n\(spec.csvWithUnits)\(spec.markLines)", origin: .reply).map(ask)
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
final class ComparisonView: NSView, FigureContent {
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
        didSet {
            allCanvases.forEach { $0.sizes = sizes }
            if sizes != oldValue { needsLayout = true }
        }
    }
    private(set) var arrangement = ComparisonLayout.slider
    private(set) var currentIndex: Int = 0
    /// Another slide is showing.
    var onSlide: () -> Void = {}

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
    private var movesDivider = false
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
        // Designs to choose from, whose parts don't line up under a divider.
        if spec.hasPages {
            return isNearlyAsBig || whole.width * beside >= leastPaneWidth ? .sideBySide : spec.isPair ? .stacked : .slideshow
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
        // Its header has the name otherwise.
        labels = spec.isDescribed ? [] : spec.sides.map { ComparisonView.pill($0.label) }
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
        setAccessibilityLabel("Compare \(spec.spoken)")
        show(spec.isPair ? .slider : .slideshow)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ layout: ComparisonLayout) {
        let resolved = spec.resolved(layout)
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
        onSlide()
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
            : arrangement == .slider ? canvas.frame : bounds
        addCursorRect(stageRect, cursor: arrangement == .slider ? .resizeLeftRight : .pointingHand)
    }

    override func layout() {
        super.layout()
        let places = ComparisonPlan(spec, sizes: sizes, width: bounds.width, layout: arrangement).panes
        switch arrangement {
        case .slider:
            sliderCanvas?.frame = places[0]
            Self.place(labels, in: places[0], split: split)
            window?.invalidateCursorRects(for: self)
        case .slideshow:
            // Under the header, if there is one.
            let bounds = CGRect(
                x: 0, y: places[0].minY, width: places[0].width, height: max(0, bounds.height - places[0].minY))
            let stageHeight = max(1, bounds.height - Self.filmstripGap - Self.filmstripHeight)
            let whole = Self.whole(sizes)
            let scale = min(1, bounds.width / whole.width, stageHeight / whole.height)
            let picW = max(1, min(bounds.width, (whole.width * scale).rounded()))
            let picH = max(1, min(stageHeight, (whole.height * scale).rounded()))
            let stageRect = CGRect(
                x: floor((bounds.width - picW) / 2),
                y: bounds.minY + floor((stageHeight - picH) / 2),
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
                y: bounds.minY + stageHeight + Self.filmstripGap,
                width: bounds.width,
                height: Self.filmstripHeight)
        case .sideBySide, .stacked:
            for (pane, place) in zip(panes, places) { pane.frame = place }
            Self.place(labels, in: places)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            ComparisonCanvas.load(allCanvases, maxPixels: 2400) { [weak self] pictures in
                // The strip only finds a page's picture once there is one.
                if self?.spec.hasPages == true { self?.filmstrip.setPictures(pictures) }
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        pressed = event.locationInWindow
        // Not from a header, or from beside a narrow picture.
        movesDivider = arrangement == .slider && canvas.frame.contains(convert(event.locationInWindow, from: nil))
    }

    override func mouseDragged(with event: NSEvent) {
        if let pressed, abs(event.locationInWindow.x - pressed.x) < 3 { return }
        pressed = nil
        guard movesDivider else { return }
        split = min(max(convert(event.locationInWindow, from: nil).x / max(1, canvas.frame.width), 0), 1)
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

    func openLarge() { open(initialIndex: currentIndex) }

    @discardableResult private func open(initialIndex: Int = 0) -> Bool {
        if spec.hasPages {
            let transcript = sequence(first: self as NSView, next: \.superview).lazy.compactMap { $0 as? TranscriptDocumentView }.first
            // One at a time, since each runs and takes the clicks.
            let titles = spec.sides.map { [$0.label, $0.description].compactMap { $0 }.joined(separator: ": ") }
            return WorkspacePreview.showMedia(spec.files, at: initialIndex, titles: titles, ask: ask, source: transcript?.sourceOpener,
                beside: transcript?.onShowPage, from: self)
        }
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

    override func menu(for event: NSEvent) -> NSMenu? { rowMenu }

    func figureMenu() -> NSMenu? {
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
        if spec.hasPages { WebPage.outline(layer) }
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
            Image(systemName: spec.hasClips ? "film" : spec.hasPages ? "macwindow" : "photo.on.rectangle")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            Text("\(spec.sides.map(\.label).joined(separator: " / ")) — \(spec.hasClips ? "videos" : spec.hasPages ? "pages" : "images") unavailable")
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
        // The transcript tells its rows itself.
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.activeInKeyWindow, .mouseEnteredAndExited, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { figureRow.setHovered(true) }
    override func mouseExited(with event: NSEvent) { figureRow.setHovered(false) }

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
