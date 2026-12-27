import AppKit

/// The panel width that shows a session's apps at their own size, changing only when they
/// have clearly settled on another one: every change reflows the conversation beside it.
struct GUIStageFit {
    static let smallestChange: CGFloat = 32
    static let growAfter: TimeInterval = 0.75
    static let shrinkAfter: TimeInterval = 1.5

    private var width: CGFloat?
    private var pending: (width: CGFloat, since: Date)?

    /// The width for apps of `size` in a stage `height` tall, which may be what limits them.
    static func width(for size: CGSize, height: CGFloat) -> CGFloat? {
        let room = height - 2 * GUIStageLayout.inset
        guard size.width > 0, size.height > 0, room > 0 else { return nil }
        return (size.width * min(1, room / size.height)).rounded(.up) + 2 * GUIStageLayout.inset
    }

    /// The width to change to now that the apps want `wanted`, if any.
    mutating func settle(on wanted: CGFloat, at now: Date) -> CGFloat? {
        guard let width else {
            self.width = wanted
            return wanted
        }
        guard abs(wanted - width) >= Self.smallestChange else {
            pending = nil
            return nil
        }
        guard let pending, abs(pending.width - wanted) < Self.smallestChange else {
            pending = (wanted, now)
            return nil
        }
        guard now.timeIntervalSince(pending.since) >= (wanted > width ? Self.growAfter : Self.shrinkAfter) else { return nil }
        self.width = wanted
        self.pending = nil
        return wanted
    }
}

extension GUISandboxSession {
    /// The width that fits `windows`; a menu opening is no reason to resize.
    func fit(_ windows: [GUIWindow], height: CGFloat) -> CGFloat? {
        guard let display = VirtualDisplay.shared.bounds,
              let crop = GUIStageLayout.crop(
                  windows: windows.filter { !$0.isTransient }.map(\.frame), display: display) else { return nil }
        return GUIStageFit.width(for: crop.size, height: height)
    }

    /// Before the panel opens; once it is up, its surface measures the room there really is.
    func measureFit(height: CGFloat?) -> CGFloat? {
        guard surface.window == nil else { return nil }
        fitWidth = fit(onScreenWindows(), height: height ?? .greatestFiniteMagnitude)
        return fitWidth
    }
}

extension NSImage {
    /// The color an app icon is remembered by: its vivid parts, not its white or gray plate.
    var tint: NSColor? {
        let side = 24
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
            let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()
        var (red, green, blue, total): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        for x in 0..<side {
            for y in 0..<side {
                guard let color = bitmap.colorAt(x: x, y: y) else { continue }
                let weight = color.alphaComponent * color.saturationComponent * color.brightnessComponent
                red += color.redComponent * weight
                green += color.greenComponent * weight
                blue += color.blueComponent * weight
                total += weight
            }
        }
        guard total > CGFloat(side * side) * 0.03 else { return nil }
        return NSColor(deviceRed: red / total, green: green / total, blue: blue / total, alpha: 1)
    }
}
