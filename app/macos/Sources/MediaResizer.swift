import AppKit

/// The edges and corners of what the large view shows. Dragging one sizes it about its middle,
/// so the edge under the pointer stays under it. What is inside gets every other click.
final class MediaResizer: NSView {
    /// How far outside and inside the edge it can be caught.
    static let reach: CGFloat = 10
    private static let overlap: CGFloat = 3
    private static let cornerLength: CGFloat = 24

    /// The drag began: the size now, which the drag's ratios are of.
    var onBegin: () -> CGFloat = { 1 }
    var onResize: (CGFloat) -> Void = { _ in }

    private let corners = CAShapeLayer()
    private var drag: (middle: CGPoint, start: CGVector, scale: CGFloat)?

    /// Where the picture is, in the superview.
    var content: CGRect = .zero {
        didSet {
            guard content != oldValue else { return }
            frame = content.insetBy(dx: -Self.reach, dy: -Self.reach)
            draw()
            window?.invalidateCursorRects(for: self)
        }
    }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        corners.fillColor = nil
        corners.strokeColor = NSColor.white.cgColor
        corners.lineWidth = 2
        corners.lineCap = .round
        corners.opacity = Self.restingOpacity
        layer?.addSublayer(corners)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    // MARK: Look

    private static let restingOpacity: Float = 0.35

    /// A short bracket round each corner, just off the picture.
    private func draw() {
        let line = bounds.insetBy(dx: Self.reach - 4, dy: Self.reach - 4), radius: CGFloat = 10, arm: CGFloat = 6
        let path = CGMutablePath()
        for (x, inX) in [(line.minX, CGFloat(1)), (line.maxX, -1)] {
            for (y, inY) in [(line.minY, CGFloat(1)), (line.maxY, -1)] {
                path.move(to: CGPoint(x: x + inX * (radius + arm), y: y))
                path.addArc(
                    tangent1End: CGPoint(x: x, y: y), tangent2End: CGPoint(x: x, y: y + inY * (radius + arm)), radius: radius)
                path.addLine(to: CGPoint(x: x, y: y + inY * (radius + arm)))
            }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        corners.frame = bounds
        corners.path = path
        CATransaction.commit()
    }

    private func light(_ isLit: Bool) {
        Motion.runLayerTransaction(animated: true) { corners.opacity = isLit ? 0.95 : Self.restingOpacity }
    }

    // MARK: Pointer

    /// Which way the edge or corner at `point` pulls: -1, 0 or 1 on each axis; nil off the edges.
    func pull(at point: CGPoint) -> CGVector? {
        let inside = bounds.insetBy(dx: Self.reach + Self.overlap, dy: Self.reach + Self.overlap)
        guard bounds.contains(point), !inside.contains(point) else { return nil }
        // Near the end of an edge it is the corner that is meant.
        let near = min(Self.cornerLength, bounds.width / 3, bounds.height / 3)
        let x: CGFloat = point.x < near ? -1 : point.x > bounds.width - near ? 1 : 0
        let y: CGFloat = point.y < near ? -1 : point.y > bounds.height - near ? 1 : 0
        return CGVector(dx: x, dy: y)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, pull(at: convert(point, from: superview)) != nil else { return nil }
        return self
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.owner === self }.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect], owner: self))
    }

    override func mouseMoved(with event: NSEvent) { light(pull(at: convert(event.locationInWindow, from: nil)) != nil) }
    override func mouseExited(with event: NSEvent) { if drag == nil { light(false) } }

    override func resetCursorRects() {
        let near = min(Self.cornerLength, bounds.width / 3, bounds.height / 3), band = Self.reach + Self.overlap
        let wide = max(0, bounds.width - near * 2), tall = max(0, bounds.height - near * 2)
        let right = bounds.width - near, bottom = bounds.height - near
        let edges: [(CGRect, NSCursor.FrameResizePosition)] = [
            (CGRect(x: near, y: 0, width: wide, height: band), .top),
            (CGRect(x: near, y: bounds.height - band, width: wide, height: band), .bottom),
            (CGRect(x: 0, y: near, width: band, height: tall), .left),
            (CGRect(x: bounds.width - band, y: near, width: band, height: tall), .right),
        ]
        for (rect, position) in edges { addCursorRect(rect, cursor: .frameResize(position: position, directions: .all)) }
        // Two bands each, since the square between them is the picture's.
        let ends: [(x: CGFloat, y: CGFloat, NSCursor.FrameResizePosition)] = [
            (0, 0, .topLeft), (right, 0, .topRight), (0, bottom, .bottomLeft), (right, bottom, .bottomRight),
        ]
        for (x, y, position) in ends {
            let cursor = NSCursor.frameResize(position: position, directions: .all)
            addCursorRect(
                CGRect(x: x, y: y == 0 ? 0 : bounds.height - band, width: near, height: band), cursor: cursor)
            addCursorRect(
                CGRect(x: x == 0 ? 0 : bounds.width - band, y: y, width: band, height: near), cursor: cursor)
        }
    }

    // MARK: Dragging

    /// Something else shows now, which the drag was not about.
    func letGo() { drag = nil }

    override func mouseDown(with event: NSEvent) {
        guard let superview, let pull = pull(at: convert(event.locationInWindow, from: nil)) else { return }
        let point = superview.convert(event.locationInWindow, from: nil)
        let middle = CGPoint(x: content.midX, y: content.midY)
        drag = (
            middle, CGVector(dx: abs(pull.dx) * (point.x - middle.x), dy: abs(pull.dy) * (point.y - middle.y)), onBegin())
        light(true)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let drag, let superview else { return }
        let point = superview.convert(event.locationInWindow, from: nil), start = drag.start
        let length = start.dx * start.dx + start.dy * start.dy
        guard length > 0 else { return }
        let along = (point.x - drag.middle.x) * start.dx + (point.y - drag.middle.y) * start.dy
        onResize(drag.scale * max(0, along / length))
    }

    override func mouseUp(with event: NSEvent) {
        drag = nil
        light(pull(at: convert(event.locationInWindow, from: nil)) != nil)
    }
}
