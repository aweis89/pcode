import CoreGraphics

/// The pure arithmetic behind the GUI Sandbox: where the display goes, how agent
/// coordinates map onto it, and where windows land. All rects are in global display
/// space (top-left origin, y down), as `CGEvent`, `CGDisplayBounds` and AX use.
enum VirtualDisplayGeometry {
    /// The fixed space agents see: every screenshot is this size, and tree bounds and
    /// click coordinates are in it.
    static let agentSize = CGSize(width: 1440, height: 810)

    /// Top-left corner for the virtual display: diagonally off the bottom-right corner
    /// of all the physical displays, so it touches them at a single point and the
    /// pointer can't drift onto it across a shared edge.
    static func diagonalOrigin(beside displays: [CGRect]) -> CGPoint {
        guard let first = displays.first else { return .zero }
        let union = displays.dropFirst().reduce(first) { $0.union($1) }
        return CGPoint(x: union.maxX, y: union.maxY)
    }

    /// Where on `displays` a pointer at `point` belongs: the closest place, a little in from the edge
    /// so that it shows.
    static func nearest(to point: CGPoint, on displays: [CGRect]) -> CGPoint? {
        displays
            .map { clamp(point, to: $0.insetBy(dx: 8, dy: 8)) }
            .min { hypot($0.x - point.x, $0.y - point.y) < hypot($1.x - point.x, $1.y - point.y) }
    }

    /// An agent-space point as a global point on `display`, or nil when it lies outside
    /// the agent space. The result is always strictly inside the display.
    static func global(fromAgent point: CGPoint, display: CGRect, agentSize: CGSize = agentSize) -> CGPoint? {
        guard point.x.isFinite, point.y.isFinite,
              point.x >= 0, point.y >= 0,
              point.x < agentSize.width, point.y < agentSize.height,
              display.width > 0, display.height > 0 else { return nil }
        let x = display.minX + point.x * display.width / agentSize.width
        let y = display.minY + point.y * display.height / agentSize.height
        return clamp(CGPoint(x: x, y: y), to: display)
    }

    /// `point` pulled inside `display` (at least half a point in from every edge).
    static func clamp(_ point: CGPoint, to display: CGRect) -> CGPoint {
        CGPoint(
            x: min(max(point.x, display.minX + 0.5), display.maxX - 0.5),
            y: min(max(point.y, display.minY + 0.5), display.maxY - 0.5)
        )
    }

    /// A global rect in agent space, rounded to whole pixels.
    static func agentRect(fromGlobal rect: CGRect, display: CGRect, agentSize: CGSize = agentSize) -> CGRect {
        guard display.width > 0, display.height > 0 else { return .zero }
        let sx = agentSize.width / display.width, sy = agentSize.height / display.height
        return CGRect(
            x: ((rect.minX - display.minX) * sx).rounded(),
            y: ((rect.minY - display.minY) * sy).rounded(),
            width: (rect.width * sx).rounded(),
            height: (rect.height * sy).rounded()
        )
    }

    /// Where a window of `frame` should sit on `display`: kept if already fully on it,
    /// else cascaded from the top-left by `index` and shrunk to fit. Beside those at `taken`
    /// if it can be.
    static func placement(for frame: CGRect, on display: CGRect, index: Int = 0, taken: [CGRect] = []) -> CGRect {
        if display.contains(frame) { return frame }
        let inset: CGFloat = 24
        let step = CGFloat(index % 8) * 28
        let width = min(max(frame.width, 200), display.width - inset * 2)
        let height = min(max(frame.height, 150), display.height - inset * 2)
        let x = min(display.minX + inset + step, display.maxX - width)
        let y = min(display.minY + inset + step, display.maxY - height)
        let place = CGRect(x: x, y: y, width: width, height: height)
        let taken = taken.filter { overlaps($0, display) }
        // Left edges worth trying: its own, and just past each window in the way.
        let free = ([x] + taken.map { $0.maxX + inset }.sorted())
            .map { CGRect(x: $0, y: y, width: width, height: height) }
            .first { spot in spot.maxX <= display.maxX && !taken.contains { overlaps($0, spot) } }
        return free ?? place
    }

    /// Whether `frame` lies at least partly on `display`.
    static func overlaps(_ frame: CGRect, _ display: CGRect) -> Bool {
        frame.intersects(display) && !frame.intersection(display).isEmpty
    }
}
