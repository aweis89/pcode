import Accelerate
import AppKit
import CoreGraphics

extension PCodeRevealEffectRenderer {
    /// Glyphs in the leading-edge band start blurred, offset by `rise` and transparent, then
    /// sharpen, settle into place and turn opaque as the frontier moves past.
    ///
    /// CoreGraphics can't blur, so the band (only the part left of the frontier, so hidden text
    /// never bleeds in) is rendered once into a small offscreen bitmap and blurred at full radius
    /// with three vImage box passes (≈ Gaussian). The band is then redrawn as narrow vertical
    /// strips, each a premultiplied linear mix of the sharp and blurred captures
    /// (`blurred·(1-p) + sharp·p` via `.plusLighter`) shifted by `rise·(1-p)`, and the whole
    /// band is faded with one eased `.destinationIn` gradient. Per-run colours survive because
    /// the capture is the fragment's own drawing.
    ///
    /// Per frame: one fragment draw into a ~(featherWidth + 4·blur) × (lineHeight + 4·blur)
    /// point bitmap at backing scale, three box-blur passes over it, and ~featherWidth/3 pairs
    /// of small image draws — all on the one frontier line.
    static func drawBlurRise(_ l: PCodeRevealFrontierLine) {
        let context = l.context
        let params = l.params
        let lineRect = l.lineRect
        let clipRight = min(lineRect.maxX, l.revealX)
        guard clipRight > lineRect.minX else { return }

        let feather = max(8, params.featherWidth)
        let bandStart = max(lineRect.minX, l.revealX - feather)

        // 1. Everything left of the band draws exactly as normal.
        if bandStart > lineRect.minX {
            context.saveGState()
            context.clip(to: CGRect(x: lineRect.minX, y: lineRect.minY, width: bandStart - lineRect.minX, height: lineRect.height))
            l.fragment.draw(at: l.fragmentFrame.origin, in: context)
            context.restoreGState()
        }
        guard clipRight > bandStart else { return }

        // 2. Capture the band (sharp + blurred).
        let captureRect = CGRect(x: bandStart, y: lineRect.minY, width: clipRight - bandStart, height: lineRect.height)
        let scale = min(4, max(1, abs(context.ctm.a)))
        let blur = max(0, params.blurRadius)
        // Treat `blurRadius` as the visible spread: sigma ≈ 0.6·r keeps the 3-pass halo (≈3σ)
        // inside the 2·r overdraw margin.
        let sigmaPx = blur * 0.6 * scale
        let pad = ceil(blur * 2) + 1
        guard let capture = BandCapture(fragment: l.fragment, origin: l.fragmentFrame.origin,
                                        clip: captureRect, pad: pad, scale: scale, sigmaPx: sigmaPx)
        else {
            // Step 1 already drew the run left of the band; feather only the band itself.
            context.saveGState()
            context.clip(to: CGRect(x: bandStart, y: lineRect.minY, width: clipRight - bandStart, height: lineRect.height))
            drawFeather(l)
            context.restoreGState()
            return
        }

        // 3. Redraw the band as strips with per-strip blur mix and offset, then fade it.
        let margin = overdrawMargin(.blurRise, params)
        let layerRect = CGRect(x: bandStart, y: lineRect.minY - margin,
                               width: clipRight - bandStart, height: lineRect.height + margin * 2)
        let stripCount = max(1, min(16, Int(ceil(layerRect.width / 3))))
        let stripWidth = layerRect.width / CGFloat(stripCount)

        context.saveGState()
        context.clip(to: layerRect)
        context.beginTransparencyLayer(in: layerRect, auxiliaryInfo: nil)
        for i in 0..<stripCount {
            let x0 = layerRect.minX + CGFloat(i) * stripWidth
            let progress = min(1, max(0, (l.revealX - (x0 + stripWidth / 2)) / feather))
            let dy = params.rise * (1 - progress)
            let dest = capture.rect.offsetBy(dx: 0, dy: dy)

            context.saveGState()
            context.clip(to: CGRect(x: x0, y: layerRect.minY, width: stripWidth, height: layerRect.height))
            // Images draw bottom-up; flip locally around `dest` for the flipped view.
            context.translateBy(x: 0, y: dest.minY + dest.maxY)
            context.scaleBy(x: 1, y: -1)
            if let blurred = capture.blurred, progress < 1 {
                context.setAlpha(1 - progress)
                context.draw(blurred, in: dest)
                context.setBlendMode(.plusLighter)
                context.setAlpha(progress)
            }
            context.draw(capture.sharp, in: dest)
            context.restoreGState()
        }
        applyEasedTrailingFade(l, feather: feather, in: layerRect)
        context.endTransparencyLayer()
        context.restoreGState()
    }

    /// Like `applyTrailingFade`, but with a cubic ease-out: alpha = 1 - t³ where t runs 0 → 1
    /// across the band towards the frontier.
    private static func applyEasedTrailingFade(_ l: PCodeRevealFrontierLine, feather: CGFloat, in rect: CGRect) {
        let stops = 9
        var colors: [CGColor] = []
        var locations: [CGFloat] = []
        for i in 0..<stops {
            let t = CGFloat(i) / CGFloat(stops - 1)
            colors.append(CGColor(gray: 1, alpha: 1 - t * t * t))
            locations.append(t)
        }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let gradient = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: locations)
        else { return }
        l.context.saveGState()
        l.context.setBlendMode(.destinationIn)
        l.context.drawLinearGradient(
            gradient,
            start: CGPoint(x: l.revealX - feather, y: rect.midY),
            end: CGPoint(x: l.revealX, y: rect.midY),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        l.context.restoreGState()
    }
}

/// A sharp and a blurred offscreen copy of one clipped region of a layout fragment.
private struct BandCapture {
    /// View-space rect (flipped coords) the images cover.
    let rect: CGRect
    let sharp: CGImage
    /// `nil` when the blur is too small to matter at this scale.
    let blurred: CGImage?

    init?(fragment: NSTextLayoutFragment, origin: CGPoint, clip: CGRect, pad: CGFloat, scale: CGFloat, sigmaPx: CGFloat) {
        let rect = clip.insetBy(dx: -pad, dy: -pad).integral
        let width = Int(ceil(rect.width * scale))
        let height = Int(ceil(rect.height * scale))
        guard width > 0, height > 0,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let bitmap = CGContext(
                  data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }

        // Map flipped view coordinates onto the bitmap.
        bitmap.translateBy(x: 0, y: CGFloat(height))
        bitmap.scaleBy(x: scale, y: -scale)
        bitmap.translateBy(x: -rect.minX, y: -rect.minY)
        bitmap.clip(to: clip)

        // Some drawing (dynamic colours, attachments) reads the current NSGraphicsContext.
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmap, flipped: true)
        fragment.draw(at: origin, in: bitmap)
        NSGraphicsContext.restoreGraphicsState()

        guard let sharp = bitmap.makeImage() else { return nil }
        self.rect = rect
        self.sharp = sharp
        self.blurred = Self.blur(bitmap, width: width, height: height, sigmaPx: sigmaPx, space: space)
    }

    /// Three box passes of width `w` approximate a Gaussian with σ² = (w² − 1) / 4.
    private static func blur(_ bitmap: CGContext, width: Int, height: Int, sigmaPx: CGFloat, space: CGColorSpace) -> CGImage? {
        var box = Int((sqrt(4 * sigmaPx * sigmaPx + 1)).rounded())
        if box % 2 == 0 { box += 1 }
        guard box >= 3, let data = bitmap.data else { return nil }

        var src = vImage_Buffer(data: data, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: bitmap.bytesPerRow)
        let rowBytes = width * 4
        let a = UnsafeMutableRawPointer.allocate(byteCount: rowBytes * height, alignment: 16)
        let b = UnsafeMutableRawPointer.allocate(byteCount: rowBytes * height, alignment: 16)
        defer {
            a.deallocate()
            b.deallocate()
        }
        var bufA = vImage_Buffer(data: a, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: rowBytes)
        var bufB = vImage_Buffer(data: b, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: rowBytes)
        let k = UInt32(box)
        let flags = vImage_Flags(kvImageEdgeExtend)
        guard vImageBoxConvolve_ARGB8888(&src, &bufA, nil, 0, 0, k, k, nil, flags) == kvImageNoError,
              vImageBoxConvolve_ARGB8888(&bufA, &bufB, nil, 0, 0, k, k, nil, flags) == kvImageNoError,
              vImageBoxConvolve_ARGB8888(&bufB, &bufA, nil, 0, 0, k, k, nil, flags) == kvImageNoError,
              // Copy out so the image never aliases the scratch buffer freed on return.
              let provider = CGDataProvider(data: Data(bytes: a, count: rowBytes * height) as CFData)
        else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes,
            space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
