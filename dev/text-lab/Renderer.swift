import AppKit
import Metal
import MetalPerformanceShaders
import simd

/// Keep in step with `Uniforms` in Shaders.metal.
struct Uniforms {
    var view, reveal, look, mouse, accent, accent2, bg, text, screen, screen2, misc: SIMD4<Float>
    var ripple0 = SIMD4<Float>(), ripple1 = SIMD4<Float>(), ripple2 = SIMD4<Float>(), ripple3 = SIMD4<Float>()
}

private struct GlyphInstance { var rect, cell, color, anim: SIMD4<Float> }
private struct ShapeInstance { var rect, color, par, par2: SIMD4<Float> }

// MARK: - Atlas

/// Every glyph shape drawn once by Core Text, then reused as a texture.
final class GlyphAtlas {
    static let size = 4096
    /// Subpixel positions per glyph, so resting text is spaced as finely as Core Graphics does.
    static let phases = 4

    struct Cell {
        /// x, y, w, h in texels.
        let rect: SIMD4<Float>
        /// Pen position to the cell's top-left, in pixels.
        let bearing: Vec2
    }

    private struct Key: Hashable { let font: CTFont; let glyph: CGGlyph; let phase: Int; let scale: CGFloat }

    let texture: MTLTexture
    private var cells: [Key: Cell?] = [:]
    private var x = 1, y = 1, rowHeight = 0
    /// Set when a glyph didn't fit; the renderer then clears the atlas and tries again.
    private(set) var isFull = false

    init(device: MTLDevice) {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: Self.size, height: Self.size, mipmapped: false)
        d.usage = .shaderRead
        texture = device.makeTexture(descriptor: d)!
    }

    func reset() { cells = [:]; x = 1; y = 1; rowHeight = 0; isFull = false }

    func cell(font: CTFont, glyph: CGGlyph, phase: Int, scale: CGFloat) -> Cell? {
        let key = Key(font: font, glyph: glyph, phase: phase, scale: scale)
        if let hit = cells[key] { return hit }
        let made = rasterize(key)
        if !isFull { cells[key] = made }
        return made
    }

    private func rasterize(_ key: Key) -> Cell? {
        var glyph = key.glyph
        let box = CTFontGetBoundingRectsForGlyphs(key.font, .default, &glyph, nil, 1)
        guard box.width > 0, box.height > 0 else { return nil }
        let shift = CGFloat(key.phase) / CGFloat(Self.phases)
        let left = Int(floor(box.minX * key.scale)) - 2, right = Int(ceil(box.maxX * key.scale + shift)) + 2
        let bottom = Int(floor(box.minY * key.scale)) - 2, top = Int(ceil(box.maxY * key.scale)) + 2
        let w = right - left, h = top - bottom
        if x + w + 1 > Self.size { x = 1; y += rowHeight + 1; rowHeight = 0 }
        guard y + h + 1 <= Self.size, w < Self.size else { isFull = true; return nil }

        var pixels = [UInt8](repeating: 0, count: w * h)
        pixels.withUnsafeMutableBytes { raw in
            let context = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
            context.setAllowsFontSubpixelPositioning(true)
            context.setShouldSubpixelPositionFonts(true)
            context.setAllowsFontSubpixelQuantization(false)
            context.setShouldSubpixelQuantizeFonts(false)
            context.setFillColor(gray: 1, alpha: 1)
            context.translateBy(x: CGFloat(-left) + shift, y: CGFloat(-bottom))
            context.scaleBy(x: key.scale, y: key.scale)
            var origin = CGPoint.zero
            CTFontDrawGlyphs(key.font, &glyph, &origin, 1, context)
        }
        texture.replace(region: MTLRegionMake2D(x, y, w, h), mipmapLevel: 0, withBytes: pixels, bytesPerRow: w)
        let cell = Cell(rect: SIMD4(Float(x), Float(y), Float(w), Float(h)), bearing: Vec2(Float(left), Float(-top)))
        x += w + 1
        rowHeight = max(rowHeight, h)
        return cell
    }
}

// MARK: - Renderer

/// Draws one `TextEngine`. Passes: backdrop, fills, cursor, glyphs and particles into an HDR
/// picture plus an emissive picture; blur the emissive one; combine with the screen effects.
final class LabRenderer {
    static let device = MTLCreateSystemDefaultDevice()!
    static let outputFormat = MTLPixelFormat.bgra8Unorm
    private static let sceneFormat = MTLPixelFormat.rgba16Float

    private static let library: MTLLibrary = {
        guard let path = ProcessInfo.processInfo.environment["TEXT_LAB_SHADERS"] else {
            fail("TEXT_LAB_SHADERS is not set; start the lab with dev/text-lab/run.sh")
        }
        do {
            return try device.makeLibrary(source: String(contentsOfFile: path, encoding: .utf8), options: nil)
        } catch { fail("shaders: \(error)") }
    }()

    let queue = LabRenderer.device.makeCommandQueue()!
    private let atlas = GlyphAtlas(device: LabRenderer.device)
    private let backdrop, glyphs, shapes, addShapes, cursor, copy, finish: MTLRenderPipelineState
    private let tightBlur = MPSImageGaussianBlur(device: LabRenderer.device, sigma: 3)
    private let wideBlur = MPSImageGaussianBlur(device: LabRenderer.device, sigma: 14)

    private var scene, emissive, small, tight, wide: MTLTexture?
    private(set) var drawnGlyphs = 0

    init() {
        func pipeline(_ vertex: String, _ fragment: String, additive: Bool = false, blend: Bool = true, to format: MTLPixelFormat? = nil) -> MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = Self.library.makeFunction(name: vertex)
            d.fragmentFunction = Self.library.makeFunction(name: fragment)
            let targets = format.map { [$0] } ?? [Self.sceneFormat, Self.sceneFormat]
            for (i, f) in targets.enumerated() {
                let a = d.colorAttachments[i]!
                a.pixelFormat = f
                a.isBlendingEnabled = blend
                a.sourceRGBBlendFactor = .one
                a.sourceAlphaBlendFactor = .one
                a.destinationRGBBlendFactor = i == 1 || additive ? .one : .oneMinusSourceAlpha
                a.destinationAlphaBlendFactor = a.destinationRGBBlendFactor
            }
            do { return try Self.device.makeRenderPipelineState(descriptor: d) } catch { fail("\(fragment): \(error)") }
        }
        backdrop = pipeline("fullVertex", "backdropFragment", blend: false)
        glyphs = pipeline("glyphVertex", "glyphFragment")
        shapes = pipeline("shapeVertex", "shapeFragment")
        addShapes = pipeline("shapeVertex", "shapeFragment", additive: true)
        cursor = pipeline("cursorVertex", "cursorFragment")
        copy = pipeline("fullVertex", "copyFragment", blend: false, to: Self.sceneFormat)
        finish = pipeline("fullVertex", "finishFragment", blend: false, to: Self.outputFormat)
        tightBlur.edgeMode = .clamp
        wideBlur.edgeMode = .clamp
    }

    private func resize(_ w: Int, _ h: Int) {
        guard scene?.width != w || scene?.height != h else { return }
        func make(_ w: Int, _ h: Int, _ usage: MTLTextureUsage) -> MTLTexture? {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.sceneFormat, width: max(1, w), height: max(1, h), mipmapped: false)
            d.usage = usage
            d.storageMode = .private
            return Self.device.makeTexture(descriptor: d)
        }
        scene = make(w, h, [.renderTarget, .shaderRead])
        emissive = make(w, h, [.renderTarget, .shaderRead])
        small = make(w / 4, h / 4, [.renderTarget, .shaderRead])
        tight = make(w / 4, h / 4, [.shaderRead, .shaderWrite])
        wide = make(w / 4, h / 4, [.shaderRead, .shaderWrite])
    }

    /// Encode one frame of `engine` into `target`. `dt` is engine time since the last frame.
    func render(_ engine: TextEngine, scale: CGFloat, dt: Double, to target: MTLTexture, in buffer: MTLCommandBuffer) {
        resize(target.width, target.height)
        guard let scene, let emissive, let small, let tight, let wide else { return }
        let style = engine.style
        var u = uniforms(engine, scale: Float(scale), target)
        var glyphData = glyphInstances(engine, scale: scale)
        if atlas.isFull {
            // Start over with just this frame's glyphs. A frame still in flight may read the
            // old cells; that beats dropping letters or stalling.
            atlas.reset()
            glyphData = glyphInstances(engine, scale: scale)
        }
        let fillData = fillInstances(engine, scale: Float(scale), dt: Float(dt))
        let particleData = particleInstances(engine, scale: Float(scale))
        drawnGlyphs = glyphData.count

        let pass = MTLRenderPassDescriptor()
        for (i, t) in [scene, emissive].enumerated() {
            pass.colorAttachments[i].texture = t
            pass.colorAttachments[i].loadAction = .dontCare
            pass.colorAttachments[i].storeAction = .store
        }
        let e = buffer.makeRenderCommandEncoder(descriptor: pass)!
        e.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
        e.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
        e.setRenderPipelineState(backdrop)
        e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        draw(fillData, with: shapes, e)
        if engine.showsCursor {
            let c = engine.cursorCorners.map { ($0 + engine.pageOffset) * Float(scale) }
            let accent = style.theme.theme.accent
            var data = [SIMD4(c[0].x, c[0].y, c[1].x, c[1].y), SIMD4(c[2].x, c[2].y, c[3].x, c[3].y), accent]
            e.setRenderPipelineState(cursor)
            e.setVertexBytes(&data, length: 48, index: 0)
            e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        e.setFragmentTexture(atlas.texture, index: 0)
        draw(glyphData, with: glyphs, e)
        draw(particleData, with: style.theme.theme.isLight ? shapes : addShapes, e)
        e.endEncoding()

        fullScreen(copy, to: small, reading: [emissive], &u, buffer)
        tightBlur.encode(commandBuffer: buffer, sourceTexture: small, destinationTexture: tight)
        wideBlur.encode(commandBuffer: buffer, sourceTexture: small, destinationTexture: wide)
        fullScreen(finish, to: target, reading: [scene, tight, wide], &u, buffer)
    }

    private func draw<T: BitwiseCopyable>(_ data: [T], with pipeline: MTLRenderPipelineState, _ e: MTLRenderCommandEncoder) {
        guard !data.isEmpty,
              let b = Self.device.makeBuffer(bytes: data, length: MemoryLayout<T>.stride * data.count, options: .storageModeShared)
        else { return }
        e.setRenderPipelineState(pipeline)
        e.setVertexBuffer(b, offset: 0, index: 0)
        e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: data.count)
    }

    private func fullScreen(_ pipeline: MTLRenderPipelineState, to target: MTLTexture, reading: [MTLTexture],
                            _ u: inout Uniforms, _ buffer: MTLCommandBuffer) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        let e = buffer.makeRenderCommandEncoder(descriptor: pass)!
        e.setRenderPipelineState(pipeline)
        e.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
        for (i, t) in reading.enumerated() { e.setFragmentTexture(t, index: i) }
        e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        e.endEncoding()
    }

    // MARK: Frame data

    private func uniforms(_ engine: TextEngine, scale: Float, _ target: MTLTexture) -> Uniforms {
        let s = engine.style, t = s.theme.theme
        let mouse = (engine.mouse ?? Vec2(-9999, -9999)) * scale
        func f(_ d: Double) -> Float { Float(d) }
        var u = Uniforms(
            view: SIMD4(Float(target.width), Float(target.height), Float(engine.now), scale),
            reveal: SIMD4(Float(s.reveal.rawValue), f(s.duration), f(s.travel) * scale, f(s.blur) * scale),
            look: SIMD4(f(s.heat), f(s.glow), f(s.aurora), f(s.wave) * scale),
            mouse: SIMD4(mouse.x, mouse.y, f(s.repel), f(s.lens)),
            accent: t.accent, accent2: t.accent2, bg: t.bg, text: t.text,
            screen: SIMD4(f(s.scanlines), f(s.curvature), f(s.chroma), f(s.grain)),
            screen2: SIMD4(f(s.vignette), f(s.bloom), t.isLight ? 1 : 0, f(s.backdrop)),
            misc: SIMD4(s.spotlight && engine.mouse != nil ? 1 : 0, Float(GlyphAtlas.size),
                        -engine.pageOffset.y * scale, 3 / max(0.05, f(s.cooling))))
        let r = engine.ripples.suffix(4).map {
            SIMD4($0.at.x * scale, $0.at.y * scale, Float(engine.now - $0.start), $0.strength)
        }
        if r.count > 0 { u.ripple0 = r[0] }
        if r.count > 1 { u.ripple1 = r[1] }
        if r.count > 2 { u.ripple2 = r[2] }
        if r.count > 3 { u.ripple3 = r[3] }
        return u
    }

    private static let cipher = Array("ABCDEFGHJKLMNPQRSTUVWXYZ0123456789#$%&*+=<>/?".utf16)

    private func glyphInstances(_ engine: TextEngine, scale: CGFloat) -> [GlyphInstance] {
        let s = Float(scale)
        let style = engine.style, theme = style.theme.theme
        let height = Float(engine.viewSize.height)
        // Whole pixels at rest keep settled text exactly as sharp as Core Graphics.
        var page = engine.pageOffset * s
        if !engine.isScrolling { page = Vec2(page.x.rounded(), page.y.rounded()) }
        var out: [GlyphInstance] = []
        out.reserveCapacity(engine.glyphs.count + engine.ghosts.count)

        func add(_ g: LaidGlyph, at pos: Vec2, resting: Bool, color: RGBA, glyph: CGGlyph? = nil, age: Float, seed: Float, exit: Float) {
            var pen = pos * s
            var phase = 0
            if resting {
                let q = (pen.x * Float(GlyphAtlas.phases)).rounded() / Float(GlyphAtlas.phases)
                pen.x = floor(q)
                phase = Int((q - pen.x) * Float(GlyphAtlas.phases))
                pen.y = pen.y.rounded()
            }
            guard let cell = atlas.cell(font: g.font, glyph: glyph ?? g.glyph, phase: phase, scale: scale) else { return }
            let origin = pen + page + cell.bearing
            out.append(GlyphInstance(rect: SIMD4(origin.x, origin.y, cell.rect.z, cell.rect.w), cell: cell.rect,
                                     color: color, anim: SIMD4(age, seed, exit, 0)))
        }

        for g in engine.glyphs {
            guard let age = engine.age(of: g.char) else { continue }
            let (pos, resting) = engine.position(of: g)
            let y = pos.y + engine.pageOffset.y
            guard y > -80, y < height + 80 else { continue }
            let seed = engine.seed(engine.id(of: g.char))
            var color = g.color
            var stand: CGGlyph?
            if style.reveal == .decode, age < style.duration * Double(0.35 + 0.65 * seed) {
                let tick = Int(engine.now * 22)
                var char = Self.cipher[Int(engine.seed(engine.id(of: g.char) &* 31 &+ tick) * Float(Self.cipher.count - 1))]
                var glyph = CGGlyph()
                if CTFontGetGlyphsForCharacters(g.font, &char, &glyph, 1) { stand = glyph }
                color = mix(theme.accent, theme.accent2, seed)
            }
            if engine.invertedChar == g.char { color = theme.bg }
            add(g, at: pos, resting: resting, color: color, glyph: stand, age: Float(age), seed: seed, exit: -1)
        }
        for ghost in engine.ghosts {
            add(ghost.glyph, at: ghost.pos, resting: false, color: ghost.glyph.color, age: 99, seed: ghost.seed,
                exit: Float(engine.now - ghost.died))
        }
        return out
    }

    private func fillInstances(_ engine: TextEngine, scale s: Float, dt: Float) -> [ShapeInstance] {
        let theme = engine.style.theme.theme
        return engine.fills.compactMap { fill in
            guard let height = engine.height(of: fill, dt: dt), let age = engine.age(of: fill.first) else { return nil }
            let r = fill.rect
            let origin = (Vec2(Float(r.minX), Float(r.minY)) + engine.drift(of: fill) + engine.pageOffset) * s
            let size = Vec2(Float(r.width), height) * s
            var color = theme.fill
            color.w = min(1, Float(age / max(0.12, engine.style.duration)))
            return ShapeInstance(rect: SIMD4(origin.x + size.x / 2, origin.y + size.y / 2, size.x, size.y), color: color,
                                 par: SIMD4((fill.isBlock ? 9 : 4.5) * s, 0, 0, 0), par2: .zero)
        }
    }

    private func particleInstances(_ engine: TextEngine, scale s: Float) -> [ShapeInstance] {
        engine.particles.map { p in
            let life = p.life / p.span
            let at = (p.pos + engine.pageOffset) * s
            var color = p.color
            var size = Vec2(repeating: p.size * s), softness: Float = 0.6, angle: Float = 0, ring: Float = 0
            var emissive: Float = 1.2
            switch p.kind {
            case .sonic:
                let grow = 1 - pow(life, 3)
                size = Vec2(repeating: p.size * grow * s)
                ring = max(1, 5 * life) * s
                color.w = life * life * 0.8
            case .sparks:
                // Stretch along the direction of flight.
                size = Vec2(p.size + simd_length(p.vel) * 0.028, p.size) * s
                angle = atan2(p.vel.y, p.vel.x)
                color.w = min(1, life * 2)
                emissive = 2
            case .pixie:
                let twinkle = 0.5 + 0.5 * sin(Float(engine.now) * 14 + p.phase * 5)
                color.w = min(1, life * 2) * min(1, (1 - life) * 6) * (0.25 + 0.75 * twinkle)
                emissive = 1.8
            case .bubbles:
                ring = 1.2 * s
                color.w = min(1, life * 2) * 0.8
            case .railgun, .none:
                color.w = life
            }
            return ShapeInstance(rect: SIMD4(at.x, at.y, size.x, size.y), color: color,
                                 par: SIMD4(max(size.x, size.y), softness * s, angle, emissive), par2: SIMD4(ring, 0, 0, 0))
        }
    }

    /// Render to an image without a window, for snapshots.
    func image(_ engine: TextEngine, size: CGSize, scale: CGFloat) -> CGImage {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.outputFormat, width: Int(size.width * scale),
                                                         height: Int(size.height * scale), mipmapped: false)
        d.usage = [.renderTarget]
        d.storageMode = .shared
        let target = Self.device.makeTexture(descriptor: d)!
        let buffer = queue.makeCommandBuffer()!
        render(engine, scale: scale, dt: 1.0 / 120, to: target, in: buffer)
        buffer.commit()
        buffer.waitUntilCompleted()
        if let error = buffer.error { fail("render: \(error)") }
        let context = CGContext(data: nil, width: target.width, height: target.height, bitsPerComponent: 8, bytesPerRow: target.width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)!
        target.getBytes(context.data!, bytesPerRow: target.width * 4,
                        from: MTLRegionMake2D(0, 0, target.width, target.height), mipmapLevel: 0)
        return context.makeImage()!
    }
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("text-lab: \(message)\n".utf8))
    exit(1)
}
