import AppKit
import VisionKit

/// Draws a box around part of what the large view shows, to ask about just that. Everything
/// outside the box dims; the button that uses it hangs below.
final class AreaSelector: NSView {
    /// The box, in this view's coordinates.
    private(set) var area: CGRect?
    /// Where a box may be: the picture, not the room around it.
    var limits: CGRect = .zero
    var onAsk: (CGRect) -> Void = { _ in }
    /// Closed without asking: Escape, or a click that draws nothing.
    var onCancel: () -> Void = {}
    /// A click instead of a box, where what is under it can be picked.
    var onClick: ((CGPoint) -> Void)?
    /// A box was drawn by hand.
    var onBox: () -> Void = {}
    /// The pointer moved with nothing marked yet; nil when it left.
    var onHover: ((CGPoint?) -> Void)?
    /// A press, which may become a box or a click.
    var onBegin: () -> Void = {}
    /// What is marked is being read: it stays as it is.
    var isLocked = false
    /// Scrolled with nothing marked yet, over something that scrolls.
    var onScroll: ((NSEvent) -> Void)?
    /// What a click would pick.
    var hovered: CGRect? { didSet { if hovered != oldValue { redraw() } } }

    private let shade = CAShapeLayer()
    private let edge = CAShapeLayer()
    private let button = NSButton(title: "Add Area to Message", target: nil, action: nil)
    /// What hangs below the box: the button, unless something else was given.
    private let controls: NSView
    private var start: CGPoint?
    /// Smaller than this is a slip of the hand, not a box.
    private static let least: CGFloat = 8

    init(controls: NSView? = nil) {
        self.controls = controls ?? button
        super.init(frame: .zero)
        wantsLayer = true
        shade.fillRule = .evenOdd
        shade.fillColor = NSColor.black.withAlphaComponent(0.5).cgColor
        edge.fillColor = nil
        edge.strokeColor = NSColor.white.cgColor
        edge.lineWidth = 1.5
        for layer in [shade, edge] { self.layer?.addSublayer(layer) }
        button.bezelStyle = .push
        button.bezelColor = .controlAccentColor
        button.controlSize = .large
        button.keyEquivalent = "\r"
        button.image = NSImage(systemSymbolName: "text.bubble", accessibilityDescription: nil)
        button.imagePosition = .imageLeading
        button.target = self
        button.action = #selector(askPressed)
        self.controls.isHidden = true
        addSubview(self.controls)
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        guard onHover != nil else { return }
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        onHover?(area == nil && limits.contains(point) ? point : nil)
    }
    override func mouseExited(with event: NSEvent) { onHover?(nil) }

    @objc func askPressed() { if let area { onAsk(area) } }

    func clear() {
        start = nil
        area = nil
        redraw()
        window?.invalidateCursorRects(for: self)
    }

    /// Put the box around something picked, as much of it as shows.
    func mark(_ box: CGRect) {
        start = nil
        hovered = nil
        let shown = box.intersection(limits)
        area = shown.isEmpty ? nil : shown
        redraw()
    }

    /// Begin a box at `point`, which may come from a drag another view saw first.
    func begin(at point: CGPoint) {
        guard !isLocked else { return }
        onBegin()
        start = clamped(point)
        hovered = nil
        area = nil
        redraw()
    }

    func extend(to point: CGPoint) {
        guard let start else { return }
        let end = clamped(point)
        area = CGRect(
            x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x), height: abs(end.y - start.y))
        redraw()
    }

    func end() {
        guard let point = start else { return }
        start = nil
        guard let area, area.width >= Self.least, area.height >= Self.least else {
            guard let onClick else { return onCancel() }
            clear()
            return onClick(point)
        }
        redraw()
        window?.invalidateCursorRects(for: self)
        onBox()
    }

    private func clamped(_ point: CGPoint) -> CGPoint {
        CGPoint(x: min(max(point.x, limits.minX), limits.maxX), y: min(max(point.y, limits.minY), limits.maxY))
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        // A window behind another passes the button's first click on to here.
        if !controls.isHidden, controls.frame.contains(point) { return controls === button ? askPressed() : () }
        begin(at: point)
    }
    override func mouseDragged(with event: NSEvent) { extend(to: convert(event.locationInWindow, from: nil)) }
    override func mouseUp(with event: NSEvent) { end() }
    // A box over a picture that moved would mean another part of it.
    override func scrollWheel(with event: NSEvent) {
        guard area == nil, start == nil else { return }
        hovered = nil
        onScroll?(event)
    }
    override func magnify(with event: NSEvent) {}

    override func layout() {
        super.layout()
        redraw()
    }

    private func redraw() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let outside = CGMutablePath()
        // A light veil says the mode is on before there is a box.
        outside.addRect(limits)
        if let area { outside.addRect(area) }
        shade.path = outside
        shade.opacity = area == nil ? 0.35 : 1
        edge.path = (area ?? hovered).map { CGPath(rect: $0, transform: nil) }
        CATransaction.commit()
        controls.isHidden = area == nil || start != nil
        guard let area, !controls.isHidden else { return }
        let size = controls.fittingSize
        let below = area.maxY + 10
        controls.frame = CGRect(
            x: min(max(8, area.midX - size.width / 2), max(8, bounds.width - size.width - 8)),
            // Inside the box when there is no room under it.
            y: below + size.height <= bounds.height ? below : max(8, min(area.maxY, bounds.height) - size.height - 10),
            width: size.width, height: size.height)
    }
}

/// Part of a picture, saved beside pasted ones so a message can carry it.
enum MediaArea {
    /// `unit` of `image` in pixels, whole ones only.
    static func pixels(_ unit: CGRect, of image: CGImage) -> CGRect {
        let whole = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        return CGRect(
            x: unit.minX * whole.width, y: unit.minY * whole.height,
            width: unit.width * whole.width, height: unit.height * whole.height)
            .integral.intersection(whole)
    }

    /// Off the main thread: it encodes and writes.
    static func save(_ area: CGRect, of image: CGImage, backing: CGColor?, directory: URL = PastedImage.pastesDirectory) -> URL? {
        guard area.width >= 1, area.height >= 1, let cut = image.cropping(to: area) else { return nil }
        var part = cut
        // A drawing on nothing would reach the model as lines on black.
        if let backing, let context = CGContext(
            data: nil, width: cut.width, height: cut.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        {
            let whole = CGRect(x: 0, y: 0, width: cut.width, height: cut.height)
            context.setFillColor(backing)
            context.fill(whole)
            context.draw(cut, in: whole)
            part = context.makeImage() ?? cut
        }
        guard let data = NSBitmapImageRep(cgImage: part).representation(using: .png, properties: [:]),
              let saved = PastedImage.save(data, directory: directory), saved.unsendable == nil else { return nil }
        return saved.savedPath
    }

    /// What the message says of it; the cut itself goes along as a picture.
    static func quote(_ area: CGRect, of size: CGSize, in file: URL, at time: Double?, saved: URL) -> ComposerQuote? {
        let moment = time.map { " at \(MarkdownImage.timestamp($0, exact: true))" } ?? ""
        let place = "x \(Int(area.minX)), y \(Int(area.minY)), \(Int(area.width)) × \(Int(area.height))"
        var quote = ComposerQuote(
            text: "\(file.lastPathComponent)\(moment), the area at \(place) of \(Int(size.width)) × \(Int(size.height)) "
                + "pixels (\(file.path))",
            origin: .reply)
        quote?.picture = saved
        return quote
    }
}

/// Text in a picture that can be selected and copied, as in Preview.
@MainActor final class PictureText {
    let overlay = ImageAnalysisOverlayView()
    private static let analyzer = ImageAnalyzer()
    private var reading: Task<Void, Never>?

    init?(_ image: CGImage) {
        guard ImageAnalyzer.isSupported else { return nil }
        overlay.preferredInteractionTypes = .textSelection
        // The large view has buttons of its own.
        overlay.isSupplementaryInterfaceHidden = true
        overlay.autoresizingMask = [.width, .height]
        reading = Task { [weak overlay] in
            let found = try? await Self.analyzer.analyze(
                image, orientation: .up, configuration: .init(.text))
            guard !Task.isCancelled, let found, found.hasResults(for: .text) else { return }
            overlay?.analysis = found
        }
    }

    deinit { reading?.cancel() }

    var selected: String? {
        let text = overlay.selectedText
        return text.isEmpty ? nil : text
    }

    /// Whether a press at `point`, in the overlay's coordinates, is on text.
    func holdsText(at point: CGPoint) -> Bool { overlay.analysis != nil && overlay.hasText(at: point) }
}
