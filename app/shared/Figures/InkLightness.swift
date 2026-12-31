import CoreGraphics

extension CGImage {
    /// How light the part of a see-through image is that needs the right paper behind it (0 to 1),
    /// or nil for one that covers its whole frame. Black lines on nothing disappear in a dark
    /// transcript. A box brings its own paper for the words in it, and there is far more of it
    /// than of the arrows between boxes, so where there are lines, only they count.
    var inkLightness: CGFloat? {
        guard ![.none, .noneSkipFirst, .noneSkipLast].contains(alphaInfo) else { return nil }
        // Large enough to keep a line apart from the box it touches.
        let scale = min(1, 512 / CGFloat(max(width, height)))
        let across = max(1, Int(CGFloat(width) * scale)), down = max(1, Int(CGFloat(height) * scale))
        var pixels = [UInt8](repeating: 0, count: across * down * 4)
        guard let context = CGContext(
            data: &pixels, width: across, height: down, bitsPerComponent: 8, bytesPerRow: across * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(self, in: CGRect(x: 0, y: 0, width: across, height: down))

        let isLine = Self.lines(in: pixels, across: across, down: down)
        var all = Ink(), lines = Ink(), dark = Ink(), light = Ink()
        for index in 0..<across * down where pixels[index * 4 + 3] > 0 {
            let ink = Ink(
                amount: Double(pixels[index * 4 + 3]),
                light: 0.2126 * Double(pixels[index * 4]) + 0.7152 * Double(pixels[index * 4 + 1])
                    + 0.0722 * Double(pixels[index * 4 + 2]))
            all.add(ink)
            guard isLine[index] else { continue }
            lines.add(ink)
            if ink.lightness < 0.35 { dark.add(ink) } else if ink.lightness > 0.75 { light.add(ink) }
        }
        guard all.amount > 0, all.amount < Double(across * down * 255) * 0.9 else { return nil }
        guard lines.amount > all.amount * 0.01 else { return all.lightness }
        // Coloured lines show on either paper, so they have no say when others need one.
        let extreme = dark.amount >= light.amount ? dark : light
        return extreme.amount > lines.amount * 0.1 ? extreme.lightness : lines.lightness
    }

    private struct Ink {
        var amount = 0.0, light = 0.0
        var lightness: Double { light / amount }

        mutating func add(_ other: Ink) {
            amount += other.amount
            light += other.light
        }
    }

    /// Which pixels are in something thin with nothing on both sides: a line, or a letter.
    private static func lines(in pixels: [UInt8], across: Int, down: Int) -> [Bool] {
        let thin = max(2, max(across, down) / 40)
        var isLine = [Bool](repeating: false, count: across * down)
        /// `count` pixels from `start`, each `step` after the last.
        func scan(from start: Int, step: Int, count: Int) {
            var run = 0
            for place in 0...count {
                if place < count, pixels[(start + place * step) * 4 + 3] > 16 {
                    run += 1
                    continue
                }
                if run > 0, run <= thin {
                    for back in 1...run { isLine[start + (place - back) * step] = true }
                }
                run = 0
            }
        }
        for row in 0..<down { scan(from: row * across, step: 1, count: across) }
        for column in 0..<across { scan(from: column, step: across, count: down) }
        return isLine
    }
}
