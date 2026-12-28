import AppKit
import IOSurface
import Testing
@testable import Pcode

@MainActor struct DebugSnapshotTests {
    /// Draws a mark along its visual top edge, whichever way its y axis runs.
    private class DrawnView: NSView {
        let flips: Bool

        init(frame: NSRect, flips: Bool) {
            self.flips = flips
            super.init(frame: frame)
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
        override var isFlipped: Bool { flips }

        override func draw(_ dirtyRect: NSRect) {
            NSColor.red.setFill()
            NSRect(x: 0, y: flips ? 0 : bounds.maxY - 5, width: bounds.width, height: 5).fill()
        }
    }

    /// Styles its layer instead of drawing, as most AppKit controls do.
    private final class LayerStyledView: DrawnView {
        override var wantsUpdateLayer: Bool { true }
        override func updateLayer() { layer?.backgroundColor = CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1) }
    }

    private struct Pixels {
        let image: CGImage
        let data: [UInt8]

        init(_ image: CGImage) {
            self.image = image
            var data = [UInt8](repeating: 0, count: image.width * image.height * 4)
            data.withUnsafeMutableBytes { raw in
                let ctx = CGContext(
                    data: raw.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                    bytesPerRow: image.width * 4, space: DebugSnapshot.srgb,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                ctx?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            self.data = data
        }

        /// Red, green and blue at a point counted from the top left.
        func callAsFunction(_ x: Int, _ y: Int) -> [Int] {
            (0..<3).map { Int(data[(y * image.width + x) * 4 + $0]) }
        }
    }

    /// A 100x60 window showing `views` in a container that flips or not, as a snapshot at 1x.
    private func snapshot(
        _ views: [NSView], containerFlips: Bool = false, background: NSColor = .black,
        appearance: NSAppearance.Name = .darkAqua, crop: CGRect? = nil
    ) throws -> Pixels {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 60), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.backgroundColor = background
        let container = FlippableView(frame: NSRect(x: 0, y: 0, width: 100, height: 60))
        container.flips = containerFlips
        container.wantsLayer = true
        window.contentView = container
        for view in views {
            container.addSubview(view)
            view.needsDisplay = true
        }
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        // Layers of views that only style theirs update when the transaction commits.
        CATransaction.flush()
        return Pixels(try DebugSnapshot.render(window, scale: 1, crop: crop))
    }

    private final class FlippableView: NSView {
        var flips = false
        override var isFlipped: Bool { flips }
    }

    private static let full = NSRect(x: 0, y: 0, width: 100, height: 60)

    /// The background shows through translucent parts, such as Settings' search row.
    @Test(arguments: [NSAppearance.Name.darkAqua, .aqua])
    func theBackgroundIsTheWindowsOwnAppearance(name: NSAppearance.Name) throws {
        let other = try #require(NSAppearance(named: name == .aqua ? .darkAqua : .aqua))
        var result: Result<Pixels, Error>?
        other.performAsCurrentDrawingAppearance {
            result = Result { try snapshot([], background: .windowBackgroundColor, appearance: name) }
        }
        let gray = try #require(result).get()(50, 30)[0]
        #expect(name == .aqua ? gray > 200 : gray < 80)
    }

    @Test(arguments: [true, false], [true, false])
    func aDrawnViewIsUprightInAnyParent(flips: Bool, containerFlips: Bool) throws {
        let pixels = try snapshot([DrawnView(frame: Self.full, flips: flips)], containerFlips: containerFlips)
        #expect(pixels(50, 2)[0] > 200)
        #expect(pixels(50, 57)[0] < 50)
    }

    @Test(arguments: [true, false])
    func aViewThatOnlyStylesItsLayerKeepsItsLookAndMask(masked: Bool) throws {
        let view = LayerStyledView(frame: Self.full, flips: true)
        view.wantsLayer = true
        if masked {
            let mask = CALayer()
            mask.frame = CGRect(x: 0, y: 0, width: 50, height: 60)
            mask.backgroundColor = .black
            view.layer?.mask = mask
        }
        let pixels = try snapshot([view])
        for y in [2, 57] {
            #expect(pixels(20, y) == [0, 0, 255])
            #expect(pixels(80, y) == (masked ? [0, 0, 0] : [0, 0, 255]))
        }
    }

    @Test func aMaskThatHidesEverythingHidesAStyledLayer() throws {
        let view = LayerStyledView(frame: Self.full, flips: true)
        view.wantsLayer = true
        let mask = CALayer()
        mask.frame = Self.full
        view.layer?.mask = mask
        #expect(try snapshot([view])(50, 30) == [0, 0, 0])
    }

    /// The text of a field is in a subview: drawing the field too doubled it, upside down.
    @Test(arguments: [true, false])
    func aLabelShowsItsTextOnceTheRightWayUp(containerFlips: Bool) throws {
        let label = NSTextField(labelWithString: "\"\"\"\"")
        label.font = .systemFont(ofSize: 40)
        label.textColor = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.5)
        label.frame = NSRect(x: 0, y: 5, width: 100, height: 50)
        let pixels = try snapshot([label], containerFlips: containerFlips)
        func brightest(_ rows: Range<Int>) -> Int {
            rows.flatMap { y in (0..<100).map { pixels($0, y)[0] } }.max() ?? 0
        }
        #expect((100...140).contains(brightest(5..<30)))
        #expect(brightest(32..<55) == 0)
    }

    /// Terminals and sandboxed apps draw into an IOSurface, whose first row is the top.
    @Test(arguments: [true, false], [true, false])
    func anIOSurfaceIsUprightInAnyParent(flips: Bool, containerFlips: Bool) throws {
        let surface = try #require(IOSurface(properties: [
            .width: 100, .height: 60, .bytesPerElement: 4, .pixelFormat: kCVPixelFormatType_32BGRA,
        ]))
        surface.lock(options: [], seed: nil)
        for y in 0..<60 {
            let row = surface.baseAddress.advanced(by: y * surface.bytesPerRow).assumingMemoryBound(to: UInt32.self)
            for x in 0..<100 { row[x] = y < 5 ? 0xFFFF_0000 : 0xFF00_0000 }
        }
        surface.unlock(options: [], seed: nil)
        let view = FlippableView(frame: Self.full)
        view.flips = flips
        let layer = CALayer()
        layer.contents = surface
        view.layer = layer
        view.wantsLayer = true
        let pixels = try snapshot([view], containerFlips: containerFlips)
        #expect(pixels(50, 2)[0] > 200)
        #expect(pixels(50, 57)[0] < 50)
    }

    /// The app's web pages: pictures in a sublayer of a flipped view.
    @Test(arguments: [true, false])
    func aBrowserPageIsUprightInAnyParent(containerFlips: Bool) throws {
        let side = Int(LiveBrowser.frameScale)
        let ctx = try #require(CGContext(
            data: nil, width: 100 * side, height: 60 * side, bitsPerComponent: 8, bytesPerRow: 0, space: DebugSnapshot.srgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 55 * side, width: 100 * side, height: 5 * side))
        let page = LiveBrowserSurface(frame: Self.full)
        page.layout()
        page.show(ctx.makeImage())
        let pixels = try snapshot([page], containerFlips: containerFlips)
        #expect(pixels(50, 2)[0] > 200 && pixels(50, 2)[1] < 50)
        #expect(pixels(50, 57)[1] > 200)
    }

    /// A red layer covering the window, or a mask over one, stopped halfway through an
    /// animation of `keyPath`.
    private func halfway(_ keyPath: String, from: Any, to: Any, masking: Bool = false) throws -> Pixels {
        let layer = CALayer()
        layer.frame = Self.full
        layer.backgroundColor = CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
        let animation = CABasicAnimation(keyPath: keyPath)
        animation.fromValue = from
        animation.toValue = to
        animation.duration = 1
        animation.speed = 0
        animation.timeOffset = 0.5
        let view = FlippableView(frame: Self.full)
        view.wantsLayer = true
        if masking {
            let content = CALayer()
            content.frame = Self.full
            content.backgroundColor = layer.backgroundColor
            view.layer?.addSublayer(content)
            view.layer?.mask = layer
        } else {
            view.layer?.addSublayer(layer)
        }
        // The layer's own value is where the animation ends, as the app sets it.
        layer.setValue(to, forKeyPath: keyPath)
        layer.add(animation, forKey: "test")
        return try snapshot([view])
    }

    @Test(arguments: [(0, 1), (1, 0)])
    func aRunningFadeShowsPartWay(from: Double, to: Double) throws {
        #expect((120...135).contains(try halfway("opacity", from: from, to: to)(50, 30)[0]))
    }

    @Test func aRunningMoveShowsPartWay() throws {
        let pixels = try halfway("transform.translation.x", from: 100, to: 0)
        #expect(pixels(45, 30)[0] == 0 && pixels(55, 30)[0] == 255)
    }

    @Test func aRunningResizeShowsPartWay() throws {
        // Around its middle, from nothing to the window's width.
        let pixels = try halfway("bounds.size.width", from: 0, to: 100)
        #expect(pixels(20, 30)[0] == 0 && pixels(30, 30)[0] == 255)
        #expect(pixels(70, 30)[0] == 255 && pixels(80, 30)[0] == 0)
    }

    @Test func aRunningMaskShowsPartWay() throws {
        let pixels = try halfway("position.x", from: 150, to: 50, masking: true)
        #expect(pixels(45, 30)[0] == 0 && pixels(55, 30)[0] == 255)
    }

    @Test func aMaskThatIsEmptyForNowHidesEverything() throws {
        let pixels = try halfway("bounds.size.width", from: -100, to: 100, masking: true)
        #expect(pixels(50, 30)[0] == 0 && pixels(90, 30)[0] == 0)
    }

    @Test func aMaskThatIsFadedOutForNowHidesEverything() throws {
        #expect(try halfway("opacity", from: -1, to: 1, masking: true)(50, 30)[0] == 0)
    }

    @Test func aRunningCornerRadiusClipsPartWay() throws {
        let content = CALayer()
        content.frame = Self.full
        content.backgroundColor = CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
        let view = FlippableView(frame: Self.full)
        view.wantsLayer = true
        let clip = CALayer()
        clip.frame = Self.full
        clip.masksToBounds = true
        clip.addSublayer(content)
        view.layer?.addSublayer(clip)
        let animation = CABasicAnimation(keyPath: "cornerRadius")
        animation.fromValue = 60
        animation.toValue = 0
        animation.duration = 1
        animation.speed = 0
        animation.timeOffset = 0.5
        clip.add(animation, forKey: "test")
        let pixels = try snapshot([view])
        #expect(pixels(2, 2)[0] == 0 && pixels(50, 30)[0] == 255)
    }

    @Test func aTranslucentLayerFadesOnce() throws {
        let layer = CALayer()
        layer.frame = Self.full
        layer.backgroundColor = CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
        layer.opacity = 0.5
        let view = FlippableView(frame: Self.full)
        view.wantsLayer = true
        view.layer?.addSublayer(layer)
        #expect((120...135).contains(try snapshot([view])(50, 30)[0]))
    }

    @Test func aCropCountsFromTheTopLeft() throws {
        let pixels = try snapshot(
            [DrawnView(frame: Self.full, flips: true)], crop: CGRect(x: 10, y: 3, width: 30, height: 10))
        #expect(pixels.image.width == 30 && pixels.image.height == 10)
        #expect(pixels(5, 1)[0] > 200)
        #expect(pixels(5, 4)[0] < 50)
    }
}
