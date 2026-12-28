import CoreGraphics

extension CGImage {
    /// How light the drawn part of a see-through image is (0 to 1), or nil for one that covers
    /// its whole frame. Black lines on nothing disappear in a dark transcript.
    var inkLightness: CGFloat? {
        guard ![.none, .noneSkipFirst, .noneSkipLast].contains(alphaInfo) else { return nil }
        let side = 48
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let context = CGContext(
            data: &pixels, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(self, in: CGRect(x: 0, y: 0, width: side, height: side))
        var ink = 0.0, light = 0.0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            ink += Double(pixels[index + 3])
            light += 0.2126 * Double(pixels[index]) + 0.7152 * Double(pixels[index + 1])
                + 0.0722 * Double(pixels[index + 2])
        }
        guard ink > 0, ink < Double(side * side * 255) * 0.9 else { return nil }
        return light / ink
    }
}
