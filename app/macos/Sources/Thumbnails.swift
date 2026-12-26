import AppKit

/// A small picture of a file: click for the large view, drag it out, right-click for the rest.
final class ThumbnailView: NSView, NSDraggingSource, TranscriptControl {
    private static let reader = DispatchQueue(label: "pcode.thumbnails", qos: .userInitiated)
    private static let cache: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.countLimit = 60
        return cache
    }()

    let file: URL
    /// What the large view steps through; this file alone when empty.
    var files: [URL] = []
    var ask: ((ComposerQuote) -> Void)?
    private(set) var isMissing = false
    private var picture: NSImage?
    private let missing = NSImageView()
    private var dragStart: NSPoint?
    private var hasLoaded = false

    init(file: URL, label: String? = nil, radius: CGFloat = 8) {
        self.file = file
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.cornerRadius = radius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        missing.image = NSImage(systemSymbolName: "photo.badge.exclamationmark", accessibilityDescription: nil)
        missing.contentTintColor = .tertiaryLabelColor
        missing.isHidden = true
        addSubview(missing)
        toolTip = file.lastPathComponent
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Enlarge \(label ?? file.lastPathComponent)")
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    /// A file rewritten under the same name is a different picture.
    private static func key(_ file: URL) -> NSString {
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        let changed = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(file.path) \(changed)" as NSString
    }

    /// Read only once it is on screen: rows are also laid out offscreen to measure them.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, !hasLoaded else { return }
        hasLoaded = true
        load()
    }

    private func load() {
        Self.reader.async { [weak self, file] in
            let key = Self.key(file)
            let picture = Self.cache.object(forKey: key) ?? MarkdownImage.thumbnail(file, maxPixels: 640)
            if let picture { Self.cache.setObject(picture, forKey: key) }
            DispatchQueue.main.async { self?.show(picture) }
        }
    }

    private func show(_ picture: CGImage?) {
        isMissing = picture == nil
        missing.isHidden = picture != nil
        self.picture = picture.map { NSImage(cgImage: $0, size: .zero) }
        needsDisplay = true
        if picture == nil { toolTip = "\(file.lastPathComponent) is no longer there" }
        applyColors()
    }

    /// Fills the view, cropping what doesn't fit; the top matters more than the bottom. Drawn,
    /// not set as the layer's contents, which come out upside down inside SwiftUI.
    override func draw(_ dirtyRect: NSRect) {
        guard let picture, picture.size.width > 0, picture.size.height > 0 else { return }
        let scale = max(bounds.width / picture.size.width, bounds.height / picture.size.height)
        let size = CGSize(width: picture.size.width * scale, height: picture.size.height * scale)
        NSGraphicsContext.current?.imageInterpolation = .high
        picture.draw(
            in: CGRect(
                x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 4, width: size.width,
                height: size.height),
            from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { needsDisplay = true }
    }

    private func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.12).cgColor
            layer?.backgroundColor = NSColor.quaternarySystemFill.cgColor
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

/// The pictures under a sent prompt's text. Their size never depends on the files, so a row has
/// its height before any is read and keeps it when one is cleaned up.
final class ThumbnailGrid: NSView {
    static let gap: CGFloat = 8
    static let single = CGSize(width: 260, height: 160)
    static let several = CGSize(width: 128, height: 96)

    private(set) var thumbnails: [ThumbnailView] = []

    override var isFlipped: Bool { true }

    static func size(count: Int, width: CGFloat) -> CGSize {
        guard count > 0 else { return .zero }
        let tile = tile(count: count, width: width)
        let columns = columns(count: count, tile: tile, width: width)
        let rows = (count + columns - 1) / columns
        return CGSize(
            width: CGFloat(columns) * (tile.width + gap) - gap, height: CGFloat(rows) * (tile.height + gap) - gap)
    }

    private static func tile(count: Int, width: CGFloat) -> CGSize {
        let tile = count == 1 ? single : several
        return CGSize(width: min(tile.width, max(1, width)), height: tile.height)
    }

    private static func columns(count: Int, tile: CGSize, width: CGFloat) -> Int {
        max(1, min(count, Int((width + gap) / (tile.width + gap))))
    }

    func show(_ files: [URL], width: CGFloat, ask: ((ComposerQuote) -> Void)?) {
        if thumbnails.map(\.file) != files {
            thumbnails.forEach { $0.removeFromSuperview() }
            thumbnails = files.enumerated().map { ThumbnailView(file: $1, label: "Image \($0 + 1)") }
            thumbnails.forEach(addSubview)
        }
        let tile = Self.tile(count: files.count, width: width)
        let columns = Self.columns(count: files.count, tile: tile, width: width)
        for (index, view) in thumbnails.enumerated() {
            view.files = files
            view.ask = ask
            view.frame = CGRect(
                x: CGFloat(index % columns) * (tile.width + Self.gap),
                y: CGFloat(index / columns) * (tile.height + Self.gap), width: tile.width, height: tile.height)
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
                ThumbnailView(file: URL(fileURLWithPath: $0), label: "what the agent saw", radius: 3)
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
        let size = ThumbnailGrid.size(count: 1, width: width)
        view?.frame = CGRect(origin: origin, size: size)
        return size.height + Self.bottomPad
    }

    func hide() {
        view?.removeFromSuperview()
        view = nil
    }
}
