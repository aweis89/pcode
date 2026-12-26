import AppKit
import SwiftUI

/// A view in a row that takes its own clicks and pointer, rather than the transcript's.
protocol TranscriptControl: NSView {}

/// A drawn `chart` or `compare` block.
final class FigureRowView: NSView, TranscriptRowHosting {
    let itemKind: TranscriptItem.Kind = .figure
    /// Nothing here is laid out as text; a selection across the row still copies its source.
    let primaryTextView: TextKit2BlockView? = nil
    private(set) var selectableTextLength = 0

    private let card = CALayer()
    private let hint = NSTextField(labelWithString: "")
    private var chart: ChartHost?
    private(set) var comparison: ComparisonView?
    private var shown: (figure: TranscriptFigure, theme: TranscriptTheme)?

    private static let padding = CGSize(width: 16, height: 14)

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        card.cornerRadius = 8
        card.cornerCurve = .continuous
        card.borderWidth = 1
        layer?.addSublayer(card)
        hint.font = .systemFont(ofSize: 12)
        hint.textColor = .tertiaryLabelColor
        hint.alignment = .center
        addSubview(hint)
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
    static func height(of figure: TranscriptFigure, sizes: [CGSize?], width: CGFloat) -> CGFloat {
        switch figure {
        case .chart, .started(isChart: true): return ChartFigure.height
        // Grows once both pictures are named, which never pulls up what is above.
        case .started(isChart: false): return 56
        case .comparison: return ComparisonView.fitted(sizes, width: width).height
        }
    }

    /// Without `draws` (offscreen measuring) only the height is worked out.
    func configure(
        figure: TranscriptFigure, sourceLength: Int, sizes: [CGSize?], width: CGFloat, theme: TranscriptTheme,
        draws: Bool, ask: ((ComposerQuote) -> Void)?
    ) -> CGFloat {
        selectableTextLength = sourceLength
        let height = Self.height(of: figure, sizes: sizes, width: width)
        guard draws else { return height }
        let changed = shown.map { $0.figure != figure || $0.theme != theme } ?? true
        shown = (figure, theme)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        card.frame = CGRect(x: 0, y: 0, width: width, height: height)
        card.backgroundColor = theme.codeBackground.cgColor
        card.borderColor = borderColor
        CATransaction.commit()
        hint.isHidden = true
        switch figure {
        case .chart(let spec):
            drop(comparison: true)
            card.isHidden = false
            let host = chart ?? ChartHost()
            if chart == nil { addSubview(host); chart = host }
            if changed { host.show(spec, theme: theme) }
            host.ask = ask
            host.frame = CGRect(x: 0, y: 0, width: width, height: height).insetBy(dx: Self.padding.width, dy: Self.padding.height)
        case .comparison(let spec):
            drop(chart: true)
            card.isHidden = true
            let view = comparison?.spec == spec ? comparison! : ComparisonView(spec)
            if view !== comparison {
                drop(comparison: true)
                addSubview(view)
                comparison = view
            }
            view.ask = ask
            view.sizes = sizes
            view.frame = CGRect(origin: .zero, size: ComparisonView.fitted(sizes, width: width))
        case .started(let isChart):
            drop(chart: true, comparison: true)
            card.isHidden = false
            hint.isHidden = false
            hint.stringValue = isChart ? "Drawing a chart…" : "Comparing two pictures…"
            hint.frame = CGRect(x: 0, y: (height - 16) / 2, width: width, height: 16)
        }
        return height
    }

    private func drop(chart dropsChart: Bool = false, comparison dropsComparison: Bool = false) {
        if dropsChart { chart?.removeFromSuperview(); chart = nil }
        if dropsComparison { comparison?.removeFromSuperview(); comparison = nil }
    }

    func resetForTranscriptReuse() {
        drop(chart: true, comparison: true)
        shown = nil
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

    func show(_ spec: ChartSpec, theme: TranscriptTheme) {
        self.spec = spec
        self.theme = theme
        let view = ChartFigure(spec: spec, theme: theme)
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
            menu.addItem(BlockMenuItem("Ask About This") {
                let name = spec.title.isEmpty ? "the chart" : "the chart “\(spec.title)”"
                ComposerQuote(text: "\(name)\n\(spec.csv)", origin: .reply).map(ask)
            })
        }
        menu.addItem(BlockMenuItem("Copy Chart") { ChartPicture.copy(spec, theme: theme) })
        menu.addItem(BlockMenuItem("Copy Data as CSV") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(spec.csv, forType: .string)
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

/// Two pictures in one frame. The divider follows the pointer while it is pressed; a click
/// opens them large.
final class ComparisonView: NSView, TranscriptControl {
    let spec: ComparisonSpec
    var ask: ((ComposerQuote) -> Void)?
    var sizes: [CGSize?] = [nil, nil] { didSet { canvas.sizes = sizes } }
    let canvas: ComparisonCanvas
    private let labels: [NSTextField]
    private var pressed: NSPoint?

    static let maxHeight = MarkdownImage.maxHeight

    /// Room for both, at one scale; a picture that is not there leaves a plain slot.
    static func fitted(_ sizes: [CGSize?], width: CGFloat) -> CGSize {
        let whole = whole(sizes)
        let scale = min(1, width / whole.width, maxHeight / whole.height)
        return CGSize(width: max(1, (whole.width * scale).rounded()), height: max(1, (whole.height * scale).rounded()))
    }

    static func whole(_ sizes: [CGSize?]) -> CGSize {
        let known = sizes.compactMap { $0 }
        guard !known.isEmpty else { return CGSize(width: 480, height: 160) }
        return CGSize(width: known.map(\.width).max()!, height: known.map(\.height).max()!)
    }

    init(_ spec: ComparisonSpec) {
        self.spec = spec
        canvas = ComparisonCanvas(spec)
        labels = [spec.before.label, spec.after.label].map(ComparisonView.pill)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        addSubview(canvas)
        labels.forEach(addSubview)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Compare \(spec.before.label) and \(spec.after.label)")
        toolTip = "Drag to compare, click to enlarge"
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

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

    static func place(_ labels: [NSTextField], in bounds: CGRect) {
        for (index, label) in labels.enumerated() {
            let size = label.intrinsicContentSize
            let width = min(size.width + 14, bounds.width / 2 - 12)
            label.isHidden = width < 24
            label.frame = CGRect(
                x: index == 0 ? bounds.minX + 8 : bounds.maxX - width - 8, y: bounds.maxY - size.height - 8,
                width: max(0, width), height: size.height)
        }
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }

    override func layout() {
        super.layout()
        canvas.frame = bounds
        Self.place(labels, in: bounds)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { canvas.load() }
    }

    override func mouseDown(with event: NSEvent) { pressed = event.locationInWindow }

    override func mouseDragged(with event: NSEvent) {
        if let pressed, abs(event.locationInWindow.x - pressed.x) < 3 { return }
        pressed = nil
        canvas.split = convert(event.locationInWindow, from: nil).x / max(1, bounds.width)
    }

    override func mouseUp(with event: NSEvent) {
        if pressed != nil { open() }
        pressed = nil
    }

    @discardableResult private func open() -> Bool {
        WorkspacePreview.showComparison(spec, sizes: sizes, ask: ask, from: self)
    }

    override func accessibilityPerformPress() -> Bool { open() }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(BlockMenuItem("Open Large View") { [weak self] in self?.open() })
        menu.addItem(.separator())
        if let ask {
            menu.addItem(BlockMenuItem("Ask About This") { [spec] in ComparisonView.quote(spec).map(ask) })
        }
        for side in [spec.before, spec.after] {
            menu.addItem(BlockMenuItem("Copy \(side.label)") { MediaActions.copy(side.file) })
        }
        menu.addItem(BlockMenuItem("Show in Finder") { [spec] in
            NSWorkspace.shared.activateFileViewerSelecting(spec.files)
        })
        return menu
    }

    static func quote(_ spec: ComparisonSpec) -> ComposerQuote? {
        ComposerQuote(
            text: "\(spec.before.label): \(spec.before.path)\n\(spec.after.label): \(spec.after.path)", origin: .reply)
    }
}

/// The two pictures and the line between them. Under a `ZoomView` both zoom and pan as one.
final class ComparisonCanvas: NSView {
    private static let reader = DispatchQueue(label: "pcode.comparisons", qos: .userInitiated)

    let spec: ComparisonSpec
    var sizes: [CGSize?] = [nil, nil] { didSet { if sizes != oldValue { needsLayout = true } } }
    /// How far across the line is; the first picture is left of it.
    var split: CGFloat = 0.5 {
        didSet {
            split = min(max(split, 0), 1)
            place()
        }
    }
    /// The line stays as thin however far in the reader zooms.
    var magnification: CGFloat = 1 { didSet { place() } }

    private let before = CALayer()
    private let after = CALayer()
    private let shown = CALayer()
    private let line = CALayer()
    private let grip = CALayer()
    private var hasLoaded = false

    init(_ spec: ComparisonSpec) {
        self.spec = spec
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.quaternarySystemFill.cgColor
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
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    func load(maxPixels: Int = 2400) {
        guard !hasLoaded else { return }
        hasLoaded = true
        Self.reader.async { [weak self, spec] in
            let pictures = spec.files.map { MarkdownImage.thumbnail($0, maxPixels: maxPixels) }
            DispatchQueue.main.async {
                guard let self else { return }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.before.contents = pictures[0]
                self.after.contents = pictures[1]
                CATransaction.commit()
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

    /// Both from the top left at one scale: stretching one to match would hide a difference.
    private func place() {
        let whole = ComparisonView.whole(sizes)
        let scale = bounds.width / whole.width
        CATransaction.begin()
        CATransaction.setDisableActions(true)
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
        CATransaction.commit()
    }
}
