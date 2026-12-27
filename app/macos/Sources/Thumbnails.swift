import AppKit

/// A small picture of a file: click for the large view, drag it out, right-click for the rest.
final class ThumbnailView: NSView, NSDraggingSource, TranscriptControl {
    private static let reader = DispatchQueue(label: "pcode.thumbnails", qos: .userInitiated)
    private static let cache: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.countLimit = 60
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    let file: URL
    /// What the large view steps through; this file alone when empty.
    var files: [URL] = []
    var ask: ((ComposerQuote) -> Void)?
    private(set) var isMissing = false
    private var picture: NSImage?
    private var naturalPixels: CGSize?
    private let missing = NSImageView()
    private var dragStart: NSPoint?
    private let fills: Bool
    private var isLoading = false
    /// The view size, in pixels, the picture was read for.
    private var loadedPixels: CGSize = .zero
    private var isHovered = false { didSet { if isHovered != oldValue { applyColors() } } }

    /// `fills` crops the picture to cover the view, for one too small to show all of it.
    init(file: URL, label: String? = nil, radius: CGFloat = 8, fills: Bool = false) {
        self.file = file
        self.fills = fills
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.cornerRadius = radius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        missing.image = NSImage(systemSymbolName: "photo.badge.exclamationmark", accessibilityDescription: nil)
        missing.contentTintColor = .tertiaryLabelColor
        missing.isHidden = true
        addSubview(missing)
        toolTip = file.lastPathComponent
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Enlarge \(label ?? file.lastPathComponent)")
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    /// A file rewritten under the same name is a different picture.
    private static func key(_ file: URL, maxPixels: Int) -> NSString {
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        let changed = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(file.path) \(changed) \(maxPixels)" as NSString
    }

    /// Read only once it is on screen: rows are also laid out offscreen to measure them.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        loadIfNeeded()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyColors()
        loadIfNeeded()
    }

    /// Read at the pixels it is drawn with, so nothing is scaled up or resampled twice, and
    /// again when it needs more of them.
    private func loadIfNeeded() {
        guard window != nil, !isLoading, !isMissing else { return }
        let scale = DisplayScale.of(self)
        let pixels = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        guard pixels.width > 0, pixels.height > 0,
              pixels.width > loadedPixels.width || pixels.height > loadedPixels.height else { return }
        isLoading = true
        loadedPixels = pixels
        Self.reader.async { [weak self, file, fills, size = bounds.size] in
            let pixels = MarkdownImage.pixelSize(of: file)
            let drawn = pixels.map { Self.drawnRect($0, in: size, fills: fills).size } ?? size
            let maxPixels = max(1, Int((max(drawn.width, drawn.height) * scale).rounded(.up)))
            let key = Self.key(file, maxPixels: maxPixels)
            let picture = Self.cache.object(forKey: key) ?? MarkdownImage.thumbnail(file, maxPixels: maxPixels)
            if let picture { Self.cache.setObject(picture, forKey: key, cost: picture.bytesPerRow * picture.height) }
            DispatchQueue.main.async { self?.show(picture, pixels: pixels) }
        }
    }

    private func show(_ picture: CGImage?, pixels: CGSize?) {
        isLoading = false
        // Cleaned up since: what was read before still shows it, a little soft.
        if picture == nil, self.picture != nil { return }
        isMissing = picture == nil
        missing.isHidden = picture != nil
        self.picture = picture.map { NSImage(cgImage: $0, size: .zero) }
        naturalPixels = pixels ?? self.picture?.size
        needsDisplay = true
        if picture == nil { toolTip = "\(file.lastPathComponent) is no longer there" }
        applyColors()
        loadIfNeeded()
    }

    /// Drawn, not set as the layer's contents, which come out upside down inside SwiftUI.
    override func draw(_ dirtyRect: NSRect) {
        guard let picture, let naturalPixels else { return }
        NSGraphicsContext.current?.imageInterpolation = .high
        picture.draw(
            in: Self.drawnRect(naturalPixels, in: bounds.size, fills: fills),
            from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        guard changed else { return }
        needsDisplay = true
        loadIfNeeded()
    }

    /// A picture's size in a thumbnail before it is made to fit. Two pixels to the point
    /// whatever the file says, so it is sharp on a Retina screen and the same size on any other.
    nonisolated static func fullSize(_ pixels: CGSize) -> CGSize {
        CGSize(width: pixels.width / 2, height: pixels.height / 2)
    }

    /// Where a picture of `pixels` goes in a view of `size`: all of it, centred and never
    /// enlarged. One too tall for the view fills its width and loses its bottom instead.
    nonisolated static func drawnRect(_ pixels: CGSize, in size: CGSize, fills: Bool) -> CGRect {
        guard pixels.width > 0, pixels.height > 0 else { return .zero }
        let full = fullSize(pixels)
        let across = size.width / full.width, down = size.height / full.height
        let scale = fills ? max(across, down) : min(1, full.height > full.width ? across : min(across, down))
        // The view was rounded to whole points, so its shape is a little off the picture's: no
        // sliver of backing along an edge.
        let isSameShape = abs(full.height * across - size.height) <= 1 || abs(full.width * down - size.width) <= 1
        if isSameShape, max(across, down) <= 1.02 { return CGRect(origin: .zero, size: size) }
        let drawn = CGSize(width: full.width * scale, height: full.height * scale)
        let spare = size.height - drawn.height
        return CGRect(
            x: (size.width - drawn.width) / 2, y: spare >= 0 ? spare / 2 : fills ? spare / 4 : 0,
            width: drawn.width, height: drawn.height)
    }

    private func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderWidth = 1 / DisplayScale.of(self)
            layer?.borderColor = NSColor.labelColor.withAlphaComponent(isHovered && !isMissing ? 0.35 : 0.18).cgColor
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.06).cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func layout() {
        super.layout()
        missing.frame = CGRect(x: bounds.midX - 12, y: bounds.midY - 12, width: 24, height: 24)
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    // MARK: Opening, dragging, menu

    @discardableResult func open() -> Bool {
        guard !isMissing else { return false }
        let shown = files.filter { WorkspacePreview.localFile($0) != nil }
        let index = shown.firstIndex(of: file)
        return WorkspacePreview.showMedia(index == nil ? [file] : shown, at: index ?? 0, ask: ask, from: self)
    }

    override func accessibilityPerformPress() -> Bool { open() }
    override func resetCursorRects() { if !isMissing { addCursorRect(bounds, cursor: .pointingHand) } }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    override func mouseDown(with event: NSEvent) { dragStart = event.locationInWindow }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStart, !isMissing,
              hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) > 4 else { return }
        dragStart = nil
        let item = NSDraggingItem(pasteboardWriter: file as NSURL)
        let size = MarkdownImage.enlarged(picture?.size ?? bounds.size, in: CGSize(width: 160, height: 160))
        let point = convert(event.locationInWindow, from: nil)
        item.setDraggingFrame(
            CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height),
            contents: picture)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        guard dragStart != nil else { return }
        dragStart = nil
        if bounds.contains(convert(event.locationInWindow, from: nil)) { open() }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard !isMissing else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        MediaActions.addItems(for: file, at: nil, to: menu, from: self)
        return menu
    }

    func draggingSession(
        _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation { .copy }
}

/// How big a thumbnail is: the shape of its picture, within limits.
@MainActor enum ThumbnailSize {
    static let largest = CGSize(width: 520, height: 240)
    private static let smallest = CGSize(width: 56, height: 28)
    /// A picture that can't be read.
    private static let unknown = CGSize(width: 160, height: 100)
    private struct Place: Hashable {
        let file: URL
        let owner: String
    }
    /// Kept for as long as the app runs, also for a file that couldn't be read: a row must not
    /// change height because its picture was rewritten or cleaned up or its disk woke up. A
    /// later row showing the same path measures it afresh.
    private static var sizes: [Place: CGSize] = [:]

    /// Each picture at full size, in points, as `owner` first showed it.
    private static func full(_ files: [URL], in owner: String) -> [CGSize] {
        let new = files.filter { sizes[Place(file: $0, owner: owner)] == nil }
        if !new.isEmpty {
            for (file, pixels) in zip(new, MarkdownImage.pixelSizes(new)) {
                sizes[Place(file: file, owner: owner)] = pixels.map(ThumbnailView.fullSize) ?? unknown
            }
        }
        return files.map { sizes[Place(file: $0, owner: owner)] ?? unknown }
    }

    /// Each picture at its own shape, as large as fits `most` without enlarging it.
    static func fitting(_ files: [URL], of owner: String, in most: CGSize) -> [CGSize] {
        full(files, in: owner).map { full in
            let scale = min(1, most.width / full.width, most.height / full.height)
            // A long page would be a sliver at its own shape; it is cut off at the bottom instead.
            let narrowest = full.height > full.width ? min(full.width, most.height * 0.4) : 0
            return CGSize(
                width: max(1, min(most.width, max(smallest.width, narrowest, full.width * scale).rounded())),
                height: max(smallest.height, full.height * scale).rounded())
        }
    }

    /// One picture by itself.
    static func alone(_ file: URL, of owner: String, width: CGFloat) -> CGSize {
        fitting([file], of: owner, in: CGSize(width: min(width, largest.width), height: largest.height))[0]
    }
}

/// The pictures under a sent prompt's text: each at its own shape, in rows.
final class ThumbnailGrid: NSView {
    static let gap: CGFloat = 8
    /// What to expect before the files are read.
    static let estimatedHeight: CGFloat = 120
    /// The largest of several.
    private static let most = CGSize(width: 240, height: 96)

    private(set) var thumbnails: [ThumbnailView] = []

    override var isFlipped: Bool { true }

    static func size(_ files: [URL], row: String, width: CGFloat) -> CGSize {
        frames(files, row: row, width: width).reduce(CGRect.zero) { $0.union($1) }.size
    }

    private static func frames(_ files: [URL], row owner: String, width: CGFloat) -> [CGRect] {
        if files.count == 1 { return [CGRect(origin: .zero, size: ThumbnailSize.alone(files[0], of: owner, width: width))] }
        var frames: [CGRect] = []
        var row: [CGRect] = []
        /// Centre a finished row's tiles on each other and return where the next one starts.
        func endRow() -> CGFloat {
            let middle = row.map(\.midY).max() ?? 0
            frames += row.map { $0.offsetBy(dx: 0, dy: (middle - $0.midY).rounded()) }
            defer { row = [] }
            return (row.map(\.maxY).max() ?? 0) + gap
        }
        let most = CGSize(width: min(width, most.width), height: most.height)
        for size in ThumbnailSize.fitting(files, of: owner, in: most) {
            var origin = row.last.map { CGPoint(x: $0.maxX + gap, y: $0.minY) } ?? .zero
            if !row.isEmpty, origin.x + size.width > width { origin = CGPoint(x: 0, y: endRow()) }
            row.append(CGRect(origin: origin, size: size))
        }
        _ = endRow()
        return frames
    }

    func show(_ files: [URL], row: String, width: CGFloat, ask: ((ComposerQuote) -> Void)?) {
        if thumbnails.map(\.file) != files {
            thumbnails.forEach { $0.removeFromSuperview() }
            thumbnails = files.enumerated().map { ThumbnailView(file: $1, label: "Image \($0 + 1)") }
            thumbnails.forEach(addSubview)
        }
        for (view, frame) in zip(thumbnails, Self.frames(files, row: row, width: width)) {
            view.files = files
            view.ask = ask
            view.frame = frame
        }
    }
}

/// The pictures a tool call showed the agent, beside its line and no taller than it.
final class RowPictures: NSView {
    private static let size = CGSize(width: 27, height: 18)
    private static let lead: CGFloat = 5
    private static let gap: CGFloat = 4
    private static let most = 3

    private(set) var thumbnails: [ThumbnailView] = []

    override var isFlipped: Bool { true }

    static func width(count: Int) -> CGFloat {
        count == 0 ? 0 : lead + CGFloat(count) * (size.width + gap)
    }

    /// The last few different pictures in `entries`, oldest first.
    static func newest(in entries: [ToolGroupEntry]) -> [String] {
        var paths: [String] = []
        for entry in entries.reversed() {
            guard case .tool(let call) = entry.content, !call.picture.isEmpty, !paths.contains(call.picture)
            else { continue }
            paths.append(call.picture)
            if paths.count == most { break }
        }
        return paths.reversed()
    }

    func show(_ paths: [String], beside line: CGRect) {
        isHidden = paths.isEmpty
        if thumbnails.map(\.file.path) != paths {
            thumbnails.forEach { $0.removeFromSuperview() }
            thumbnails = paths.map {
                ThumbnailView(file: URL(fileURLWithPath: $0), label: "what the agent saw", radius: 3, fills: true)
            }
            thumbnails.forEach(addSubview)
        }
        frame = CGRect(
            x: line.maxX, y: line.midY - Self.size.height / 2, width: Self.width(count: paths.count),
            height: Self.size.height)
        for (index, view) in thumbnails.enumerated() {
            view.files = thumbnails.map(\.file)
            view.toolTip = "What the agent saw"
            view.frame = CGRect(
                origin: CGPoint(x: Self.lead + CGFloat(index) * (Self.size.width + Self.gap), y: 0), size: Self.size)
        }
    }
}

/// The picture under an expanded tool card's text.
@MainActor final class CardPicture {
    private var view: ThumbnailView?
    private static let bottomPad: CGFloat = 8

    /// How much taller it makes the card; nothing for an empty `path`.
    func show(_ path: String, in card: NSView, at origin: CGPoint, width: CGFloat) -> CGFloat {
        guard !path.isEmpty else {
            hide()
            return 0
        }
        let file = URL(fileURLWithPath: path)
        if view?.file != file {
            hide()
            let made = ThumbnailView(file: file, label: "what the agent saw")
            card.addSubview(made)
            view = made
        }
        let size = ThumbnailSize.alone(file, of: "card", width: width)
        view?.frame = CGRect(origin: origin, size: size)
        return size.height + Self.bottomPad
    }

    func hide() {
        view?.removeFromSuperview()
        view = nil
    }
}
