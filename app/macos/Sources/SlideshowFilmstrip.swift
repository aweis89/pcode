import AppKit
import CoreMedia
import PDFKit

/// One slide in a slideshow or session asset gallery.
struct SlideshowItem: Equatable {
    let file: URL
    let label: String
    let kind: MarkdownImage.Kind

    init(file: URL, label: String? = nil) {
        self.file = file
        self.label = label?.isEmpty == false ? label! : file.lastPathComponent
        self.kind = MarkdownImage.Kind(file)
    }
}

/// Circular translucent prev/next button floated over a slideshow frame.
final class SlideshowNavButton: NSView, TranscriptControl {
    static let diameter: CGFloat = 28

    private let symbolView = NSImageView()
    private let onPress: () -> Void
    private var isHovered = false { didSet { if isHovered != oldValue { updateAppearance() } } }
    private var isPressed = false { didSet { if isPressed != oldValue { updateAppearance() } } }

    init(symbol: String, title: String, onPress: @escaping () -> Void) {
        self.onPress = onPress
        super.init(frame: CGRect(x: 0, y: 0, width: Self.diameter, height: Self.diameter))
        wantsLayer = true
        layer?.cornerRadius = Self.diameter / 2
        layer?.borderWidth = 1
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.32
        layer?.shadowRadius = 4
        layer?.shadowOffset = CGSize(width: 0, height: -1)
        symbolView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
        symbolView.contentTintColor = .white
        symbolView.imageScaling = .scaleNone
        addSubview(symbolView)
        toolTip = title
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
        updateAppearance()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        layer?.cornerRadius = min(bounds.width, bounds.height) / 2
        symbolView.frame = bounds
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) != nil ? self : nil }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false; isPressed = false }

    override func mouseDown(with event: NSEvent) { isPressed = true }
    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let shouldFire = isPressed && inside
        isPressed = false
        if shouldFire { onPress() }
    }

    override func accessibilityPerformPress() -> Bool {
        onPress()
        return true
    }

    private func updateAppearance() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let bgAlpha: CGFloat = isPressed ? 0.86 : isHovered ? 0.76 : 0.56
        let borderAlpha: CGFloat = isHovered || isPressed ? 0.30 : 0.16
        layer?.backgroundColor = NSColor.black.withAlphaComponent(bgAlpha).cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(borderAlpha).cgColor
        CATransaction.commit()
    }
}

/// Horizontal thumbnail filmstrip shared by inline slideshows and the large-view overlay.
final class SlideshowFilmstripView: NSView, TranscriptControl {
    enum Style: Equatable {
        case inline(isDark: Bool)
        case overlay

        var height: CGFloat {
            switch self {
            case .inline: 44
            case .overlay: 60
            }
        }

        var tileSize: CGSize {
            switch self {
            case .inline: CGSize(width: 54, height: 36)
            case .overlay: CGSize(width: 60, height: 42)
            }
        }

        var tileGap: CGFloat {
            switch self {
            case .inline: 6
            case .overlay: 7
            }
        }

        var horizontalPadding: CGFloat {
            switch self {
            case .inline: 2
            case .overlay: 10
            }
        }

        var verticalPadding: CGFloat {
            switch self {
            case .inline: 4
            case .overlay: 9
            }
        }

        var tileCornerRadius: CGFloat {
            switch self {
            case .inline: 5
            case .overlay: 6
            }
        }
    }

    private static let thumbQueue = DispatchQueue(label: "pcode.slideshow.thumbs", qos: .userInitiated)
    private final class CachedThumb { let image: CGImage; init(_ image: CGImage) { self.image = image } }
    private static let thumbCache: NSCache<NSString, CachedThumb> = {
        let cache = NSCache<NSString, CachedThumb>()
        cache.countLimit = 200
        return cache
    }()

    var style: Style { didSet { if style != oldValue { applyStyle() } } }
    private(set) var items: [SlideshowItem] = []
    private(set) var selectedIndex: Int = 0
    var onSelect: (Int) -> Void = { _ in }

    private let scrollView = HorizontalFilmstripScrollView()
    private let documentView = FlippedStripContainer()
    private(set) var tiles: [FilmstripTileView] = []
    private var loadGeneration = 0

    init(style: Style) {
        self.style = style
        super.init(frame: .zero)
        wantsLayer = true
        scrollView.forwardsVerticalScroll = (style != .overlay)
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.documentView = documentView
        addSubview(scrollView)
        applyStyle()
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}

    /// Ideal width for the dock when showing `count` items (used to size the overlay capsule).
    func idealWidth(maxWidth: CGFloat) -> CGFloat {
        let count = items.count
        guard count > 0 else { return 0 }
        let raw = style.horizontalPadding * 2
            + CGFloat(count) * style.tileSize.width
            + CGFloat(max(0, count - 1)) * style.tileGap
        return min(maxWidth, raw)
    }

    func setItems(_ newItems: [SlideshowItem], selected: Int = 0, preloaded: [CGImage?]? = nil) {
        let clamped = newItems.isEmpty ? 0 : min(max(0, selected), newItems.count - 1)
        if newItems == items {
            if let preloaded { applyPictures(preloaded) }
            select(clamped, animated: false)
            return
        }
        items = newItems
        selectedIndex = clamped
        tiles.forEach { $0.removeFromSuperview() }
        tiles = newItems.enumerated().map { index, item in
            let tile = FilmstripTileView(item: item, style: style) { [weak self] in
                self?.onSelect(index)
            }
            tile.isSelected = index == clamped
            documentView.addSubview(tile)
            return tile
        }
        needsLayout = true
        if let preloaded {
            applyPictures(preloaded)
        } else {
            loadThumbnails()
        }
    }

    func setPictures(_ pictures: [CGImage?]) {
        applyPictures(pictures)
    }

    func select(_ index: Int, animated: Bool = true) {
        guard items.indices.contains(index) else { return }
        selectedIndex = index
        for (i, tile) in tiles.enumerated() {
            tile.isSelected = (i == index)
        }
        scrollSelectedIntoView(animated: animated)
    }

    private func applyPictures(_ pictures: [CGImage?]) {
        for (tile, picture) in zip(tiles, pictures) {
            if let picture { tile.setThumbnail(picture) }
        }
    }

    private func applyStyle() {
        scrollView.forwardsVerticalScroll = (style != .overlay)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        switch style {
        case .inline:
            layer?.backgroundColor = NSColor.clear.cgColor
            layer?.borderWidth = 0
            layer?.cornerRadius = 0
            layer?.shadowOpacity = 0
        case .overlay:
            layer?.backgroundColor = NSColor.black.withAlphaComponent(0.58).cgColor
            layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
            layer?.borderWidth = 1
            layer?.cornerRadius = 12
            layer?.cornerCurve = .continuous
            layer?.shadowColor = NSColor.black.cgColor
            layer?.shadowOpacity = 0.40
            layer?.shadowRadius = 10
            layer?.shadowOffset = CGSize(width: 0, height: -2)
        }
        CATransaction.commit()
        for tile in tiles { tile.style = style }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        scrollView.frame = bounds
        let tile = style.tileSize
        let gap = style.tileGap
        let padX = style.horizontalPadding
        let contentW = tiles.isEmpty ? 0 : CGFloat(tiles.count) * tile.width + CGFloat(tiles.count - 1) * gap
        let docW = max(bounds.width, contentW + padX * 2)
        documentView.frame = CGRect(x: 0, y: 0, width: docW, height: bounds.height)
        // Center when all thumbnails fit; otherwise align with horizontal padding for scrolling.
        let startX: CGFloat = contentW + padX * 2 <= bounds.width
            ? floor((bounds.width - contentW) / 2)
            : padX
        let y = floor((bounds.height - tile.height) / 2)
        for (index, view) in tiles.enumerated() {
            view.frame = CGRect(
                x: startX + CGFloat(index) * (tile.width + gap),
                y: y, width: tile.width, height: tile.height)
        }
        scrollSelectedIntoView(animated: false)
    }

    private func scrollSelectedIntoView(animated: Bool) {
        guard tiles.indices.contains(selectedIndex) else { return }
        let tileFrame = tiles[selectedIndex].frame
        let padded = tileFrame.insetBy(dx: -16, dy: 0)
        let visible = scrollView.contentView.bounds
        guard padded.minX < visible.minX || padded.maxX > visible.maxX else { return }
        let maxX = max(0, documentView.bounds.width - visible.width)
        var targetX = visible.minX
        if padded.minX < visible.minX {
            targetX = max(0, padded.minX)
        } else if padded.maxX > visible.maxX {
            targetX = min(maxX, padded.maxX - visible.width)
        }
        let target = NSPoint(x: targetX, y: 0)
        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.2
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                scrollView.contentView.animator().setBoundsOrigin(target)
            }
        } else {
            scrollView.contentView.scroll(to: target)
        }
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private func loadThumbnails() {
        loadGeneration += 1
        let gen = loadGeneration
        let snapshot = items
        for (index, item) in snapshot.enumerated() {
            Self.thumbQueue.async { [weak self] in
                let key = Self.cacheKey(for: item.file)
                let image: CGImage?
                if let cached = Self.thumbCache.object(forKey: key) {
                    image = cached.image
                } else if let made = Self.makeThumbnail(for: item) {
                    Self.thumbCache.setObject(CachedThumb(made), forKey: key)
                    image = made
                } else {
                    image = nil
                }
                guard let image else { return }
                DispatchQueue.main.async {
                    guard let self, self.loadGeneration == gen, self.tiles.indices.contains(index) else { return }
                    self.tiles[index].setThumbnail(image)
                }
            }
        }
    }

    private static func cacheKey(for file: URL) -> NSString {
        let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let mtime = values?.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0
        let size = values?.fileSize ?? 0
        return "\(file.path)|\(mtime)|\(size)" as NSString
    }

    private static func makeThumbnail(for item: SlideshowItem) -> CGImage? {
        switch item.kind {
        case .image, .vector, .video, .pdf:
            return MarkdownImage.thumbnail(item.file, maxPixels: 240)
        case .page:
            return WebPage.keptPicture(of: item.file)
        case .audio, .other:
            return nil
        }
    }
}

private final class HorizontalFilmstripScrollView: NSScrollView {
    var forwardsVerticalScroll = false

    override func scrollWheel(with event: NSEvent) {
        if forwardsVerticalScroll {
            let canScrollHorizontally = (documentView?.bounds.width ?? 0) > contentView.bounds.width + 1
            if !canScrollHorizontally || abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX) {
                nextResponder?.scrollWheel(with: event)
                return
            }
        }
        super.scrollWheel(with: event)
    }
}

private final class FlippedStripContainer: NSView {
    override var isFlipped: Bool { true }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}
}

/// One clickable thumbnail tile inside `SlideshowFilmstripView`.
final class FilmstripTileView: NSView, TranscriptControl {
    let item: SlideshowItem
    var style: SlideshowFilmstripView.Style { didSet { updateChrome() } }
    var isSelected = false { didSet { if isSelected != oldValue { updateChrome() } } }
    private var isHovered = false { didSet { if isHovered != oldValue { updateChrome() } } }
    private var isPressed = false
    private let onSelect: () -> Void

    private let imageLayer = CALayer()
    private let borderLayer = CALayer()
    private var fallbackIcon: NSImageView?
    private var badgeView: NSImageView?

    init(item: SlideshowItem, style: SlideshowFilmstripView.Style, onSelect: @escaping () -> Void) {
        self.item = item
        self.style = style
        self.onSelect = onSelect
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = style.tileCornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        imageLayer.contentsGravity = .resizeAspectFill
        imageLayer.masksToBounds = true
        layer?.addSublayer(imageLayer)
        borderLayer.cornerCurve = .continuous
        borderLayer.fillColorIfNeeded()
        layer?.addSublayer(borderLayer)

        if item.kind == .audio || item.kind == .other {
            let icon = NSImageView()
            let symbol = item.kind == .audio ? "waveform" : "doc"
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: item.label)?
                .withSymbolConfiguration(.init(pointSize: 14, weight: .medium))
            icon.contentTintColor = .white.withAlphaComponent(0.75)
            icon.imageScaling = .scaleNone
            addSubview(icon)
            fallbackIcon = icon
        } else if item.kind == .video || item.kind == .pdf {
            let badge = NSImageView()
            let symbol = item.kind == .video ? "play.fill" : "doc.text.fill"
            badge.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 8, weight: .bold))
            badge.contentTintColor = .white
            badge.wantsLayer = true
            badge.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.68).cgColor
            badge.layer?.cornerRadius = 3
            badge.imageScaling = .scaleNone
            addSubview(badge)
            badgeView = badge
        }

        toolTip = item.label
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(item.label)
        updateChrome()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    func setThumbnail(_ image: CGImage) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = image
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let radius = style.tileCornerRadius
        layer?.cornerRadius = radius
        imageLayer.frame = bounds
        borderLayer.frame = bounds
        borderLayer.cornerRadius = radius
        CATransaction.commit()
        fallbackIcon?.frame = bounds
        if let badgeView {
            badgeView.frame = CGRect(x: bounds.width - 16, y: bounds.height - 15, width: 13, height: 12)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) != nil ? self : nil }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false; isPressed = false }

    override func mouseDown(with event: NSEvent) { isPressed = true }
    override func mouseUp(with event: NSEvent) {
        let shouldFire = isPressed && bounds.contains(convert(event.locationInWindow, from: nil))
        isPressed = false
        if shouldFire { onSelect() }
    }

    override func accessibilityPerformPress() -> Bool {
        onSelect()
        return true
    }

    private func updateChrome() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        switch style {
        case .inline(let isDark):
            layer?.backgroundColor = (isDark
                ? NSColor.white.withAlphaComponent(0.06)
                : NSColor.black.withAlphaComponent(0.06)).cgColor
            if isSelected {
                alphaValue = 1.0
                borderLayer.borderWidth = 2
                borderLayer.borderColor = NSColor.controlAccentColor.cgColor
            } else {
                alphaValue = isHovered ? 0.92 : 0.60
                borderLayer.borderWidth = 1
                borderLayer.borderColor = (isDark
                    ? NSColor.white.withAlphaComponent(isHovered ? 0.28 : 0.14)
                    : NSColor.black.withAlphaComponent(isHovered ? 0.24 : 0.12)).cgColor
            }
        case .overlay:
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
            if isSelected {
                alphaValue = 1.0
                borderLayer.borderWidth = 2
                borderLayer.borderColor = NSColor.white.withAlphaComponent(0.95).cgColor
            } else {
                alphaValue = isHovered ? 0.90 : 0.56
                borderLayer.borderWidth = 1
                borderLayer.borderColor = NSColor.white.withAlphaComponent(isHovered ? 0.30 : 0.14).cgColor
            }
        }
        CATransaction.commit()
    }
}

private extension CALayer {
    func fillColorIfNeeded() {
        backgroundColor = NSColor.clear.cgColor
    }
}
