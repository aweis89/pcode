import AppKit

extension ThemedDrawing {
    /// The colours a drawing's names stand for on this canvas. A transcript can have an accent of
    /// its own; `palette` takes another's.
    static func colors(_ theme: TranscriptTheme, palette: AppPalette? = nil) -> [String: String] {
        let accent = palette?.color(.accent) ?? theme.accent, palette = palette ?? theme.palette
        func hex(_ color: NSColor) -> String {
            var hex = "#808080"
            NSAppearance(named: theme.isDark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
                guard let color = color.usingColorSpace(.sRGB) else { return }
                hex = "#" + [color.redComponent, color.greenComponent, color.blueComponent]
                    .map { String(format: "%02x", Int((min(1, max(0, $0)) * 255).rounded())) }.joined()
            }
            return hex
        }
        func faded(_ amount: CGFloat) -> String {
            hex(theme.foreground.blended(withFraction: amount, of: theme.codeBackground) ?? theme.foreground)
        }
        return [
            "text": hex(theme.foreground), "muted": faded(0.3), "line": faded(0.5), "card": hex(theme.codeBackground),
            "accent": hex(accent), "info": hex(palette.color(.running)),
            "success": hex(palette.color(.success)), "warning": hex(palette.color(.attention)),
            "danger": hex(palette.color(.error)), "background": hex(theme.background),
        ]
    }
}

/// Shows an `svg` or `mermaid` block in the transcript's colours and gives it a menu.
final class DrawingView: NSView, FigureContent {
    var ask: ((ComposerQuote) -> Void)?
    private var drawing: Drawing?
    private var colors: [String: String] = [:]
    private(set) var image: CGImage?
    private(set) var isMissing = false
    private var ink = NSColor.secondaryLabelColor
    private var accent = NSColor.controlAccentColor
    /// The box under the pointer, which a click would ask about.
    var hoveredBox: DrawingBox? {
        didSet {
            guard hoveredBox != oldValue else { return }
            toolTip = hoveredBox.map { "Click to ask about \($0.name)\n\(Self.enlargeTip)" } ?? Self.enlargeTip
            needsDisplay = true
        }
    }
    private static let enlargeTip = "Double-click to enlarge"
    /// Names the drawing in its colours in `cache`.
    private var key = ""

    private final class Picture { let image: CGImage; init(_ image: CGImage) { self.image = image } }
    private static let cache: NSCache<NSString, Picture> = {
        let cache = NSCache<NSString, Picture>()
        cache.totalCostLimit = 128 * 1024 * 1024
        return cache
    }()

    override var isFlipped: Bool { true }

    func show(_ drawing: Drawing, theme: TranscriptTheme) {
        let isSame = self.drawing == drawing
        self.drawing = drawing
        colors = ThemedDrawing.colors(theme)
        ink = theme.secondaryForeground
        accent = theme.accent
        if !isSame { hoveredBox = nil }
        toolTip = toolTip ?? Self.enlargeTip
        let key = drawing.source + colors.sorted { $0.key < $1.key }.map(\.value).joined()
        guard key != self.key else { return }
        self.key = key
        isMissing = false
        if let known = Self.cache.object(forKey: key as NSString) {
            image = known.image
            needsDisplay = true
            return
        }
        // In new colours, the old picture stays until the new one is ready.
        if !isSame { image = nil }
        needsDisplay = true
        Task { [weak self, colors] in
            let drawn = await drawing.picture(colors, scale: 2)
            if let drawn {
                Self.cache.setObject(Picture(drawn), forKey: key as NSString, cost: drawn.bytesPerRow * drawn.height)
            }
            guard let self, self.key == key else { return }
            image = drawn
            isMissing = drawn == nil
            needsDisplay = true
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        if newSize != frame.size { needsDisplay = true }
        super.setFrameSize(newSize)
    }

    override func draw(_ dirtyRect: NSRect) {
        if isMissing {
            let words = NSAttributedString(string: "Couldn’t draw this", attributes: [
                .font: NSFont.systemFont(ofSize: 12), .foregroundColor: ink,
            ])
            let size = words.size()
            return words.draw(at: CGPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2))
        }
        guard let drawing, let image, let context = NSGraphicsContext.current?.cgContext else { return }
        let frame = pictureFrame(of: drawing)
        context.saveGState()
        context.interpolationQuality = .high
        context.translateBy(x: frame.minX, y: frame.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: frame.size))
        context.restoreGState()
        if let hoveredBox {
            let mark = NSBezierPath(
                roundedRect: self.frame(of: hoveredBox, in: drawing).insetBy(dx: -2, dy: -2), xRadius: 9, yRadius: 9)
            mark.lineWidth = 2
            accent.withAlphaComponent(0.12).setFill()
            mark.fill()
            accent.setStroke()
            mark.stroke()
        }
    }

    private func pictureFrame(of drawing: Drawing) -> CGRect {
        let size = drawing.fitted(bounds.width)
        return CGRect(
            x: ((bounds.width - size.width) / 2).rounded(), y: ((bounds.height + size.height) / 2).rounded() - size.height,
            width: size.width, height: size.height)
    }

    private func frame(of box: DrawingBox, in drawing: Drawing) -> CGRect {
        let picture = pictureFrame(of: drawing), scale = picture.width / drawing.size.width
        return CGRect(
            x: picture.minX + box.frame.minX * scale, y: picture.minY + box.frame.minY * scale,
            width: box.frame.width * scale, height: box.frame.height * scale)
    }

    // MARK: Asking about a box

    /// None before they can be seen, or where no composer takes a question.
    var boxes: [DrawingBox] { ask == nil || image == nil ? [] : drawing?.boxes ?? [] }

    func frame(of box: DrawingBox) -> CGRect? { drawing.map { frame(of: box, in: $0) } }

    func box(at point: CGPoint) -> DrawingBox? {
        boxes.first { frame(of: $0)?.contains(point) == true }
    }

    func quote(_ box: DrawingBox, turnPrompt: String) -> ComposerQuote? {
        guard let drawing else { return nil }
        return ComposerQuote(text: box.quote(title: drawing.title, among: drawing.boxes), origin: .reply, turnPrompt: turnPrompt)
    }

    /// The transcript handles a single click (`TranscriptDocumentView.drawingBox(at:)`).
    override func mouseDown(with event: NSEvent) {
        guard event.clickCount == 2 else { return super.mouseDown(with: event) }
        (enclosingScrollView?.documentView as? TranscriptDocumentView)?.questionClick?.cancel()
        openLarge()
    }

    /// The drawing as a file, on its own paper. An SVG the large view draws again at its size.
    static func exportFile(for drawing: Drawing, colors: [String: String]) async -> URL? {
        let key = drawing.source + colors.sorted { $0.key < $1.key }.map(\.value).joined()
        let folder = FileManager.default.temporaryDirectory.appending(path: "Pcode Drawings")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = "Drawing \(UInt(bitPattern: key.hashValue))", data: Data?
        switch drawing {
        case .svg(let svg): data = Data(svg.filled(colors, isBacked: true).utf8)
        case .mermaid:
            data = await drawing.picture(colors, scale: 3, isBacked: true)
                .flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) }
        }
        let file = folder.appending(path: name + (drawing.format == "SVG" ? ".svg" : ".png"))
        let written: Void? = try? data?.write(to: file)
        return written == nil ? nil : file
    }

    private func file() async -> URL? {
        guard let drawing else { return nil }
        return await Self.exportFile(for: drawing, colors: colors)
    }

    func openLarge() {
        Task {
            guard let file = await file() else { return }
            _ = WorkspacePreview.showMedia([file], at: 0, ask: ask, from: self)
        }
    }

    /// What the row offers VoiceOver.
    var namedActions: [(String, () -> Void)] { [("Open large view", { [weak self] in self?.openLarge() })] }

    override func menu(for event: NSEvent) -> NSMenu? { rowMenu }

    func figureMenu() -> NSMenu? {
        guard let drawing else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(BlockMenuItem("Open Large View") { [weak self] in self?.openLarge() })
        menu.addItem(.separator())
        if let ask {
            menu.addItem(BlockMenuItem("Add to Message") {
                let name = drawing.title.map { "the drawing “\($0)”" } ?? "the drawing"
                ComposerQuote(text: "\(name)\n\(drawing.words)", origin: .reply).map(ask)
            })
        }
        menu.addItem(BlockMenuItem("Copy Drawing") { [weak self] in
            Task { await self?.file().map { MediaActions.copy($0) } }
        })
        menu.addItem(BlockMenuItem("Copy \(drawing.format)") { [weak self] in
            guard let self else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(drawing.text(colors), forType: .string)
        })
        return menu
    }
}

/// Holds the place of a drawing while the model writes it, which can take a minute. Lower than
/// any drawing, so the row only ever grows.
final class PendingDrawingView: NSView {
    static let height: CGFloat = 44

    private let label = NSTextField(labelWithString: "Drawing…")
    private let icon = NSImageView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        icon.image = NSImage(systemSymbolName: "scribble.variable", accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: 13, weight: .medium)
        label.font = .systemFont(ofSize: 12)
        addSubview(icon)
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    func show(_ theme: TranscriptTheme) {
        label.textColor = theme.secondaryForeground
        icon.contentTintColor = theme.secondaryForeground
    }

    override func layout() {
        super.layout()
        let left = FigureRowView.padding.width
        icon.frame = CGRect(x: left, y: (bounds.height - 18) / 2, width: 20, height: 18)
        label.sizeToFit()
        label.setFrameOrigin(CGPoint(x: left + 28, y: (bounds.height - label.frame.height) / 2))
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            return icon.removeAllSymbolEffects()
        }
        icon.addSymbolEffect(.pulse, options: .repeating)
    }
}
