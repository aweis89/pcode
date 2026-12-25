import AppKit
import QuartzCore
import SwiftUI

// Canvas-drawn activity spinners for the status strip. Each design is one
// continuous system that reshapes itself between waiting, thinking, executing
// and responding, blended by `ActivityMorphEngine`'s weights, rather than
// swapping icons. `dev/spinner-gallery` compiles this file to preview them
// outside the app and to render contact sheets.

private typealias M = SpinMath
private typealias V3 = SpinVec3

enum SpinMath {
    static let tau = 2.0 * Double.pi

    static func clamp01(_ x: Double) -> Double { max(0.0, min(1.0, x)) }
    static func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }
    static func smooth(_ x: Double) -> Double {
        let c = clamp01(x)
        return c * c * (3.0 - 2.0 * c)
    }
    static func fract(_ x: Double) -> Double { x - floor(x) }
}

struct SpinVec3 {
    var x: Double
    var y: Double
    var z: Double

    static let zero = SpinVec3(x: 0, y: 0, z: 0)

    static func + (a: SpinVec3, b: SpinVec3) -> SpinVec3 {
        SpinVec3(x: a.x + b.x, y: a.y + b.y, z: a.z + b.z)
    }
    static func * (a: SpinVec3, k: Double) -> SpinVec3 {
        SpinVec3(x: a.x * k, y: a.y * k, z: a.z * k)
    }
    static func += (a: inout SpinVec3, b: SpinVec3) { a = a + b }
}

/// Everything one spinner needs to draw one frame. Coordinates are normalized
/// so a design scales with its slot: the origin is the centre and one unit is
/// half the slot height (x spans about ±1.27 in the 28x22 strip slot).
struct SpinFrame {
    let size: CGSize
    let t: Double
    let dt: Double
    /// Blend weights for waiting, thinking, executing, responding; they sum to 1.
    let w: [Double]
    let c1: GyroSpinner.RGB
    let c2: GyroSpinner.RGB
    let isLight: Bool
    /// Room around the slot that is still drawable, for glows.
    var bleed: Double = 0
    /// Blend weight (0...1) for sub-agent delegation within the executing state.
    var delegating: Double = 0

    /// The whole drawable area in the frame's coordinates: the slot plus its bleed.
    var bounds: CGRect {
        CGRect(origin: .zero, size: size).insetBy(dx: -bleed, dy: -bleed)
    }

    var s: Double { Double(size.height) * 0.5 }
    var cx: Double { Double(size.width) * 0.5 }
    var cy: Double { Double(size.height) * 0.5 }

    func pt(_ x: Double, _ y: Double) -> CGPoint {
        CGPoint(x: cx + x * s, y: cy + y * s)
    }

    /// One value per state, blended by the current weights.
    func blend(_ wait: Double, _ think: Double, _ exec: Double, _ resp: Double) -> Double {
        wait * w[0] + think * w[1] + exec * w[2] + resp * w[3]
    }

    func rgb(_ mix: Double, lit: Double = 0) -> GyroSpinner.RGB {
        let base = c1.mixed(with: c2, t: M.clamp01(mix))
        return lit > 0 ? base.lit(lit, isLight: isLight) : base
    }

    func color(_ mix: Double, lit: Double = 0, alpha: Double = 1) -> Color {
        rgb(mix, lit: lit).color(opacity: M.clamp01(alpha))
    }

    func disc(_ gc: inout GraphicsContext, _ c: CGPoint, _ r: Double, _ color: Color) {
        gc.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)), with: .color(color))
    }

    func glow(_ gc: inout GraphicsContext, _ c: CGPoint, _ r: Double, _ rgb: GyroSpinner.RGB, _ alpha: Double) {
        guard alpha > 0.004, r > 0 else { return }
        let grad = Gradient(stops: [
            .init(color: rgb.color(opacity: alpha), location: 0),
            .init(color: rgb.color(opacity: 0), location: 1),
        ])
        gc.fill(
            Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)),
            with: .radialGradient(grad, center: c, startRadius: 0, endRadius: r)
        )
    }
}

/// Per-view scratch memory, for phases that must be integrated over time so a
/// speed change between states never makes the motion jump.
final class SpinScratch {
    var v = [Double](repeating: 0, count: 2)
}

typealias SpinDraw = (inout GraphicsContext, SpinFrame, SpinScratch) -> Void

/// Hosts one canvas design on `ActivityMorphEngine`, so it gets the same
/// debounce, ~400ms spring between states, amber shift on retries, off-screen
/// pause as `MorphSpinner`.
struct CanvasMorphSpinner: View {
    let draw: SpinDraw
    let phase: String
    let primary: Color
    let secondary: Color
    let isLight: Bool
    var phaseStabilized: Bool = false

    @Environment(\.pcodeWindowOnScreen) private var onScreen

    var body: some View {
        CanvasMorphSpinnerRepresentable(
            draw: draw,
            rawTarget: ActivityState.classify(phase),
            attention: ActivityState.isAttention(phase),
            delegating: ActivityState.isDelegating(phase),
            baseC1: GyroSpinner.RGB(primary, isLight: isLight),
            baseC2: GyroSpinner.RGB(secondary, isLight: isLight),
            isLight: isLight,
            phaseStabilized: phaseStabilized,
            environmentOnScreen: onScreen
        )
        .accessibilityHidden(true)
    }
}

private struct CanvasMorphSpinnerRepresentable: NSViewRepresentable {
    let draw: SpinDraw
    let rawTarget: ActivityState
    let attention: Bool
    let delegating: Bool
    let baseC1: GyroSpinner.RGB
    let baseC2: GyroSpinner.RGB
    let isLight: Bool
    let phaseStabilized: Bool
    let environmentOnScreen: Bool

    func makeNSView(context: Context) -> CanvasSpinnerHostView {
        let view = CanvasSpinnerHostView(draw: draw)
        view.update(
            draw: draw,
            rawTarget: rawTarget,
            attention: attention,
            delegating: delegating,
            baseC1: baseC1,
            baseC2: baseC2,
            isLight: isLight,
            phaseStabilized: phaseStabilized,
            environmentOnScreen: environmentOnScreen
        )
        return view
    }

    func updateNSView(_ nsView: CanvasSpinnerHostView, context: Context) {
        nsView.update(
            draw: draw,
            rawTarget: rawTarget,
            attention: attention,
            delegating: delegating,
            baseC1: baseC1,
            baseC2: baseC2,
            isLight: isLight,
            phaseStabilized: phaseStabilized,
            environmentOnScreen: environmentOnScreen
        )
    }

    static func dismantleNSView(_ nsView: CanvasSpinnerHostView, coordinator: ()) {
        nsView.teardown()
    }
}

/// AppKit host that renders a `SpinDraw` design off the main SwiftUI `ViewGraph` via
/// `ImageRenderer` into a single `CALayer`, driven by `SharedFrameClock` (30fps active,
/// 8fps inactive, paused when hidden).
final class CanvasSpinnerHostView: NSView {
    /// Glows reach past the 28x22 slot. The bitmap layer is this much larger on every side
    /// without taking more room in the strip, so glows fade out instead of being clipped.
    private static let bleed: CGFloat = 4

    private let contentLayer = CALayer()
    private var draw: SpinDraw
    private var engine = ActivityMorphEngine()
    private let scratch = SpinScratch()
    private var lastTickTime: Double?

    private var rawTarget: ActivityState = .thinking
    private var attention: Bool = false
    private var delegating: Bool = false
    private var baseC1 = GyroSpinner.RGB(r: 0.35, g: 0.65, b: 0.95)
    private var baseC2 = GyroSpinner.RGB(r: 0.65, g: 0.45, b: 0.95)
    private var isLight: Bool = false
    private var phaseStabilized: Bool = false
    private var environmentOnScreen: Bool = true
    private var windowState: WindowActivityState = .hidden
    private var hasRenderedOnce = false
    private var lastRenderedSize: CGSize = .zero
    /// Kept for the view's lifetime: each tick swaps its content rather than building and
    /// tearing down a new SwiftUI render graph.
    private var renderer: ImageRenderer<SpinCanvas>?
    /// Bumped per rendered frame so each one is a distinct view value and redraws exactly once.
    private var frameNumber: UInt64 = 0

    private weak var monitor: WindowActivityMonitor?
    private var monitorToken: UUID?
    private var clockToken: UUID?

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    init(draw: @escaping SpinDraw) {
        self.draw = draw
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        contentLayer.isOpaque = false
        contentLayer.contentsGravity = .resize
        // Frames swap in without a cross-fade, inside whatever transaction is open (the run
        // loop's own), instead of each tick committing its own transaction to the render server.
        contentLayer.actions = ["contents": NSNull(), "contentsScale": NSNull()]
        layer?.addSublayer(contentLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        let m = monitor
        let mToken = monitorToken
        let cToken = clockToken
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                if let m, let mToken { m.removeObserver(mToken) }
                if let cToken { SharedFrameClock.shared.unsubscribe(cToken) }
            }
        }
    }

    func teardown() {
        if let monitor, let token = monitorToken {
            monitor.removeObserver(token)
        }
        monitor = nil
        monitorToken = nil
        if let token = clockToken {
            SharedFrameClock.shared.unsubscribe(token)
            clockToken = nil
        }
        renderer = nil
    }

    func update(
        draw: @escaping SpinDraw,
        rawTarget: ActivityState,
        attention: Bool,
        delegating: Bool = false,
        baseC1: GyroSpinner.RGB,
        baseC2: GyroSpinner.RGB,
        isLight: Bool,
        phaseStabilized: Bool,
        environmentOnScreen: Bool
    ) {
        let visualChanged =
            self.rawTarget != rawTarget
            || self.attention != attention
            || self.delegating != delegating
            || self.isLight != isLight
            || self.phaseStabilized != phaseStabilized
            || self.baseC1.r != baseC1.r
            || self.baseC1.g != baseC1.g
            || self.baseC1.b != baseC1.b
            || self.baseC2.r != baseC2.r
            || self.baseC2.g != baseC2.g
            || self.baseC2.b != baseC2.b

        self.draw = draw
        self.rawTarget = rawTarget
        self.attention = attention
        self.delegating = delegating
        self.baseC1 = baseC1
        self.baseC2 = baseC2
        self.isLight = isLight
        self.phaseStabilized = phaseStabilized
        self.environmentOnScreen = environmentOnScreen

        syncClock()
        if visualChanged || !hasRenderedOnce {
            renderFrame(at: CFAbsoluteTimeGetCurrent())
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentLayer.frame = bounds.insetBy(dx: -Self.bleed, dy: -Self.bleed)
        CATransaction.commit()
        let sizeChanged = abs(bounds.width - lastRenderedSize.width) > 0.5
            || abs(bounds.height - lastRenderedSize.height) > 0.5
        if (!hasRenderedOnce || sizeChanged) && bounds.width > 0.5 && bounds.height > 0.5 {
            renderFrame(at: CFAbsoluteTimeGetCurrent())
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let monitor, let token = monitorToken {
            monitor.removeObserver(token)
        }
        monitor = nil
        monitorToken = nil

        if let window {
            let nextMonitor = WindowActivityMonitor.forWindow(window)
            monitor = nextMonitor
            monitorToken = nextMonitor.addObserver(owner: self) { [weak self] state in
                guard let self else { return }
                let wasHidden = !self.windowState.isVisible
                self.windowState = state
                self.syncClock()
                if state.isVisible && wasHidden {
                    self.renderFrame(at: CFAbsoluteTimeGetCurrent())
                }
            }
        } else {
            windowState = .hidden
            syncClock()
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        renderFrame(at: CFAbsoluteTimeGetCurrent())
    }

    private func effectiveTier() -> WindowActivityState {
        guard environmentOnScreen else { return .hidden }
        return windowState
    }

    private func syncClock() {
        let tier = effectiveTier()
        if tier == .hidden {
            if let token = clockToken {
                SharedFrameClock.shared.unsubscribe(token)
                clockToken = nil
            }
        } else if let token = clockToken {
            SharedFrameClock.shared.updateTier(tier, for: token)
        } else {
            clockToken = SharedFrameClock.shared.subscribe(owner: self, tier: tier) { [weak self] now in
                self?.renderFrame(at: now)
            }
        }
    }

    private func renderFrame(at now: CFTimeInterval) {
        let slotSize = bounds.size
        guard slotSize.width > 0.5, slotSize.height > 0.5 else { return }
        let paused = effectiveTier() == .hidden
        let scale = DisplayScale.of(self)

        engine.step(
            rawTarget: rawTarget,
            attention: attention,
            delegating: delegating,
            at: now,
            paused: paused,
            dwellSeconds: phaseStabilized ? 0 : ActivityMorphEngine.dwellSeconds
        )
        let dt = lastTickTime.map { max(0.0, min(now - $0, 0.1)) } ?? 0.0
        lastTickTime = now

        let attn = ActivityState.attentionColors(isLight: isLight)
        let k = engine.attentionWeight
        let frame = SpinFrame(
            size: slotSize,
            t: now,
            dt: dt,
            w: ActivityState.allCases.map { engine.weight(for: $0) },
            c1: baseC1.mixed(with: attn.primary, t: k),
            c2: baseC2.mixed(with: attn.secondary, t: k),
            isLight: isLight,
            bleed: Double(Self.bleed),
            delegating: engine.delegatingWeight
        )
        frameNumber &+= 1
        let canvas = SpinCanvas(
            frameNumber: frameNumber, frame: frame, slotSize: slotSize,
            bleed: Self.bleed, draw: draw, scratch: scratch)
        let renderer: ImageRenderer<SpinCanvas>
        if let existing = self.renderer {
            renderer = existing
            renderer.content = canvas
        } else {
            renderer = ImageRenderer(content: canvas)
            self.renderer = renderer
        }
        if renderer.scale != scale { renderer.scale = scale }
        if let cgImage = renderer.cgImage {
            hasRenderedOnce = true
            lastRenderedSize = slotSize
            if contentLayer.contentsScale != scale { contentLayer.contentsScale = scale }
            contentLayer.contents = cgImage
        }
    }

    /// The renderer in use, for tests that check it is reused across frames.
    var rendererForTesting: AnyObject? { renderer }

    /// Render one frame now, for tests (the clock only runs on screen).
    func renderFrameForTesting(at now: CFTimeInterval) { renderFrame(at: now) }

    /// The bitmap currently on the layer, for tests.
    var contentsForTesting: Any? { contentLayer.contents }
}

/// One spinner frame as a view value, so a host view can keep a single `ImageRenderer`
/// and hand it a new frame each tick.
struct SpinCanvas: View {
    let frameNumber: UInt64
    let frame: SpinFrame
    let slotSize: CGSize
    let bleed: CGFloat
    let draw: SpinDraw
    let scratch: SpinScratch

    var body: some View {
        let bleed = bleed
        let drawFn = draw
        let scratchRef = scratch
        let frame = frame
        let frameNumber = frameNumber
        Canvas { gc, _ in
            _ = frameNumber
            gc.translateBy(x: bleed, y: bleed)
            drawFn(&gc, frame, scratchRef)
        }
        .frame(width: slotSize.width + 2 * bleed, height: slotSize.height + 2 * bleed)
    }
}

// MARK: - Nebula

enum NebulaSpinner {
    static func draw(_ gc: inout GraphicsContext, _ f: SpinFrame, _ sc: SpinScratch) {
        sc.v[0] += f.dt * f.blend(0.7, 3.0, 1.8, 1.3)  // swirl
        sc.v[1] += f.dt * f.blend(0.0, 0.0, 6.4, 0.0)  // spinner ring
        let swirl = sc.v[0]
        let t = f.t
        let s = f.s

        let breath = 0.5 + 0.5 * sin(t * M.tau / 2.8)
        let throb = 0.5 + 0.5 * sin(t * 4.6)
        let hw = f.blend(0.54 + 0.05 * breath, 0.74 + 0.04 * throb, 0.40, 1.16)
        let hh = f.blend(0.54 + 0.05 * breath, 0.74 + 0.04 * throb, 0.40, 0.47)
        let rect = CGRect(x: f.cx - hw * s, y: f.cy - hh * s, width: 2 * hw * s, height: 2 * hh * s)
        // A capsule traced by hand so its outline can ripple: while thinking the
        // glass goes soft and wobbles like a drop of plasma.
        let capR = min(hw, hh)
        let wobble = f.w[1]
        var body = Path()
        let outlineSteps = 72
        for k in 0..<outlineSteps {
            let a = Double(k) / Double(outlineSteps) * M.tau
            let ripple = 0.060 * sin(3.0 * a + t * 3.1) + 0.038 * sin(5.0 * a - t * 4.3)
            let r = capR * (1.0 + wobble * ripple)
            let x = (cos(a) >= 0 ? hw - capR : capR - hw) + r * cos(a)
            let y = (sin(a) >= 0 ? hh - capR : capR - hh) + r * sin(a)
            if k == 0 { body.move(to: f.pt(x, y)) } else { body.addLine(to: f.pt(x, y)) }
        }
        body.closeSubpath()
        let mid = f.rgb(0.5)

        if !f.isLight {
            var halo = gc
            halo.addFilter(.blur(radius: 0.30 * s))
            halo.fill(body, with: .color(mid.color(opacity: 0.38 + 0.24 * f.w[1] * throb)))
        }

        // Waiting: a sonar ping leaves the orb. Like the executing ring below,
        // it only shows once the body has mostly settled into a round orb.
        let ping = M.smooth((f.w[0] - 0.45) / 0.5)
        if ping > 0.01 {
            let fr = M.fract(t / 2.2)
            let r = (0.58 + 0.40 * fr) * s
            let ring = Path(ellipseIn: CGRect(x: f.cx - r, y: f.cy - r, width: 2 * r, height: 2 * r))
            gc.stroke(
                ring,
                with: .color(f.color(0.15, alpha: 0.62 * ping * M.smooth(fr / 0.15) * pow(1.0 - fr, 1.4))),
                lineWidth: 0.075 * s
            )
        }

        // Executing: a comet-tailed ring races around the core. It is the last
        // thing to arrive and the first to go (invisible until the body is
        // mostly a core), so mid-morph it never lies across a changing shape.
        let ring = M.smooth((f.w[2] - 0.45) / 0.5)
        if ring > 0.01 {
            let steps = 40
            let sweep = 1.55 * Double.pi
            let ringR = 0.78 * (0.76 + 0.24 * f.w[2])
            let headAngle = sc.v[1]
            // One stroke shaded by a conic gradient that fades back from the
            // head, so the tail is seamless at any opacity.
            var arc = Path()
            for k in 0...steps {
                let a = headAngle - sweep * (1.0 - Double(k) / Double(steps))
                let p = f.pt(ringR * cos(a), ringR * sin(a))
                if k == 0 { arc.move(to: p) } else { arc.addLine(to: p) }
            }
            let fadeStart = 1.0 - sweep / M.tau
            gc.stroke(
                arc,
                with: .conicGradient(
                    Gradient(stops: [
                        .init(color: f.color(1.0, alpha: 0), location: 0),
                        .init(color: f.color(1.0, alpha: 0), location: fadeStart),
                        .init(color: f.color(0.5, alpha: 0.45 * ring), location: fadeStart + 0.6 * (1.0 - fadeStart)),
                        .init(color: f.color(0.0, lit: 0.25, alpha: ring), location: 1),
                    ]),
                    center: f.pt(0, 0),
                    angle: .radians(headAngle)
                ),
                style: StrokeStyle(lineWidth: 0.135 * s, lineCap: .butt, lineJoin: .round)
            )
            f.disc(
                &gc,
                f.pt(ringR * cos(headAngle), ringR * sin(headAngle)),
                0.085 * s,
                f.color(0.0, lit: 0.45, alpha: ring)
            )
        }

        gc.drawLayer { layer in
            layer.clip(to: body)
            layer.fill(
                body,
                with: .linearGradient(
                    Gradient(colors: [f.color(0.0), f.color(1.0)]),
                    startPoint: CGPoint(x: rect.minX, y: rect.minY),
                    endPoint: CGPoint(x: rect.maxX, y: rect.maxY)
                )
            )

            // Three soft colour lobes churning inside the glass, blurred
            // together in one pass.
            var soft = layer
            soft.addFilter(.blur(radius: 0.16 * s))
            soft.drawLayer { lobes in
            // Mixed towards white by hand: `lit` darkens in light mode, and the
            // inside of the glass should glow in both.
            let white = GyroSpinner.RGB(r: 1, g: 1, b: 1)
            let deep = f.c2.mixed(with: GyroSpinner.RGB(r: 0.10, g: 0.06, b: 0.30), t: f.isLight ? 0.15 : 0.42)
            let tints: [GyroSpinner.RGB] = [
                deep,
                f.c1.mixed(with: white, t: 0.45),
                f.rgb(0.35).mixed(with: white, t: 0.90),
            ]
            for k in 0..<3 {
                let a = swirl * (1.0 + 0.23 * Double(k)) + Double(k) * 2.1
                let sx = hw * 0.52 * cos(a)
                let sy = hh * 0.52 * sin(a * 1.31 + Double(k))
                let r = min(hw, hh) * (k == 2 ? 0.36 : 0.58) * s
                let opacity = k == 2 ? 0.80 : 0.92
                func lobe(_ x: Double, _ y: Double, _ alpha: Double) {
                    guard alpha > 0.004 else { return }
                    let c = f.pt(x, y)
                    lobes.fill(
                        Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)),
                        with: .color(tints[k].color(opacity: opacity * alpha))
                    )
                }
                // Responding: the lobes stop circling and stream left to right.
                // The circling and streaming copies cross-fade, and a streaming
                // lobe fades at both ends of its run, so its wrap never shows.
                let run = M.fract(swirl * 0.42 + Double(k) / 3.0)
                lobe(sx, sy, 1.0 - f.w[3])
                lobe(hw * 1.25 * (2.0 * run - 1.0), sy * 0.6, f.w[3] * M.smooth(min(run, 1.0 - run) / 0.15))
            }
            }

            // Responding: a waveform runs through the pill.
            if f.w[3] > 0.01 {
                var wave = Path()
                let steps = 28
                for k in 0...steps {
                    let fr = Double(k) / Double(steps)
                    let x = (-0.74 + 1.48 * fr) * hw
                    let env = sin(.pi * fr)
                    let y = hh * 0.50 * env * sin(fr * 11.0 - t * 8.5)
                    if k == 0 { wave.move(to: f.pt(x, y)) } else { wave.addLine(to: f.pt(x, y)) }
                }
                layer.stroke(
                    wave,
                    with: .color(Color.white.opacity(0.92 * f.w[3])),
                    style: StrokeStyle(lineWidth: 0.095 * s, lineCap: .round, lineJoin: .round)
                )
            }

            // Glass: a sheen across the top half.
            layer.fill(
                body,
                with: .linearGradient(
                    Gradient(stops: [
                        .init(color: Color.white.opacity(f.isLight ? 0.26 : 0.40), location: 0.0),
                        .init(color: Color.white.opacity(0.0), location: 0.55),
                    ]),
                    startPoint: CGPoint(x: rect.midX, y: rect.minY),
                    endPoint: CGPoint(x: rect.midX, y: rect.maxY)
                )
            )
        }

        gc.stroke(
            body,
            with: .linearGradient(
                Gradient(colors: [
                    Color.white.opacity(f.isLight ? 0.55 : 0.70),
                    Color.white.opacity(0.04),
                ]),
                startPoint: CGPoint(x: rect.minX, y: rect.minY),
                endPoint: CGPoint(x: rect.maxX, y: rect.maxY)
            ),
            lineWidth: 0.06 * s
        )
    }
}

// MARK: - Filament

enum FilamentSpinner {
    private static let count = 96

    static func draw(_ gc: inout GraphicsContext, _ f: SpinFrame, _ sc: SpinScratch) {
        sc.v[0] += f.dt * f.blend(1.1, 2.6, 5.4, 3.4)  // comet head, radians of curve per second
        sc.v[1] += f.dt * f.blend(0.0, 0.8, 0.0, 0.0)  // knot spin
        let head = sc.v[0]
        let spin = sc.v[1]
        let t = f.t
        let s = f.s

        // Waiting and executing are both closed loops, so they are kept apart
        // by outline: a small, clearly tilted ellipse against a large square
        // with hard corners that spends most of each beat at rest.
        let ringR = 0.53 + 0.04 * sin(t * M.tau / 2.8)
        let psi = t * 1.1
        let tilt = 0.92
        // The square turns a quarter and rests. Only the eased part of the turn
        // is applied: a square looks the same every 90 degrees, and this keeps
        // each point of the thread near the same screen angle in every state, so
        // a morph never folds the curve through its own centre.
        let turn = M.smooth(M.fract(t / 1.0) / 0.38) * (.pi / 2)

        func ring(_ u: Double) -> V3 {
            let px = ringR * cos(u)
            let py = ringR * sin(u)
            let ax = cos(psi)
            let ay = sin(psi)
            let along = px * ax + py * ay
            let across = -px * ay + py * ax
            let k = cos(tilt)
            return V3(
                x: along * ax - across * ay * k,
                y: along * ay + across * ax * k,
                z: across / ringR * 0.85
            )
        }

        func knot(_ u: Double) -> V3 {
            let kx = (sin(u) + 2.0 * sin(2.0 * u)) / 3.0
            let ky = (cos(u) - 2.0 * cos(2.0 * u)) / 3.0
            return V3(
                x: (kx * cos(spin) - ky * sin(spin)) * 0.80,
                y: (kx * sin(spin) + ky * cos(spin)) * 0.80,
                z: -sin(3.0 * u)
            )
        }

        func square(_ u: Double) -> V3 {
            let c = cos(u - turn)
            let sn = sin(u - turn)
            let r = 0.64 / pow(pow(abs(c), 8.0) + pow(abs(sn), 8.0), 0.125)
            return V3(x: r * cos(u), y: r * sin(u), z: 0)
        }

        func wave(_ u: Double) -> V3 {
            // Out along one strand and back along its mirror image, running the
            // same way round as the ring so the two blend without cancelling.
            let top = u < .pi
            let frac = top ? u / .pi : 1.0 - (u - .pi) / .pi
            let env = pow(max(0.0, sin(.pi * frac)), 0.7)
            let ph = frac * M.tau * 1.5 + t * 6.5
            let sign = top ? 1.0 : -1.0
            return V3(x: 1.06 - 2.12 * frac, y: sign * env * 0.58 * sin(ph), z: sign * env * cos(ph))
        }

        var pts = [V3](repeating: .zero, count: count)
        for i in 0..<count {
            let u = Double(i) / Double(count) * M.tau
            var p = V3.zero
            if f.w[0] > 0.001 { p += ring(u) * f.w[0] }
            if f.w[1] > 0.001 { p += knot(u) * f.w[1] }
            if f.w[2] > 0.001 { p += square(u) * f.w[2] }
            if f.w[3] > 0.001 { p += wave(u) * f.w[3] }
            pts[i] = p
        }

        func project(_ p: V3) -> CGPoint {
            let k = 1.0 / (1.0 - max(-1.0, min(1.0, p.z)) * 0.10)
            return f.pt(p.x * k, p.y * k)
        }
        let screen = pts.map(project)

        if !f.isLight {
            var outline = Path()
            outline.move(to: screen[0])
            for i in 1..<count { outline.addLine(to: screen[i]) }
            outline.closeSubpath()
            var halo = gc
            halo.addFilter(.blur(radius: 0.13 * s))
            halo.stroke(
                outline,
                with: .linearGradient(
                    Gradient(colors: [f.color(0.0, alpha: 0.42), f.color(1.0, alpha: 0.42)]),
                    startPoint: f.pt(-1, -0.6),
                    endPoint: f.pt(1, 0.6)
                ),
                style: StrokeStyle(lineWidth: 0.24 * s, lineCap: .round, lineJoin: .round)
            )
        }

        struct Seg {
            let a: CGPoint
            let b: CGPoint
            let z: Double
            let width: Double
            let color: Color
        }

        // Far strands and the stretch behind the comet are dimmed by colour, not
        // opacity: opaque round-capped segments join without visible beading.
        func dimmed(_ rgb: GyroSpinner.RGB, _ brightness: Double) -> GyroSpinner.RGB {
            let k = M.clamp01(brightness)
            return f.isLight
                ? rgb.mixed(with: GyroSpinner.RGB(r: 1, g: 1, b: 1), t: (1.0 - k) * 0.72)
                : GyroSpinner.RGB(r: rgb.r * k, g: rgb.g * k, b: rgb.b * k)
        }

        var segs: [Seg] = []
        segs.reserveCapacity(count)
        let base = 0.150 * s
        for i in 0..<count {
            let u = (Double(i) + 0.5) / Double(count) * M.tau
            let z = 0.5 * (pts[i].z + pts[(i + 1) % count].z)
            let depth = 0.5 + 0.5 * max(-1.0, min(1.0, z))
            let behind = (head - u).truncatingRemainder(dividingBy: M.tau)
            let tail = exp(-(behind < 0 ? behind + M.tau : behind) / 1.5)
            let cm = 0.5 - 0.5 * cos(u + t * 0.6)
            let brightness = (0.74 + 0.26 * tail) * (0.66 + 0.34 * depth)
            segs.append(Seg(
                a: screen[i],
                b: screen[(i + 1) % count],
                z: z,
                width: base * (0.66 + 0.46 * depth) * (1.0 + 0.45 * tail),
                color: dimmed(f.rgb(cm, lit: 0.50 * tail * tail), brightness).color()
            ))
        }
        segs.sort { $0.z < $1.z }
        for seg in segs {
            var path = Path()
            path.move(to: seg.a)
            path.addLine(to: seg.b)
            gc.stroke(path, with: .color(seg.color), style: StrokeStyle(lineWidth: seg.width, lineCap: .round))
        }

        // The comet head: a bright bead riding the thread.
        let hu = M.fract(head / M.tau) * Double(count)
        let hi = Int(hu) % count
        let hf = hu - floor(hu)
        let pa = pts[hi]
        let pb = pts[(hi + 1) % count]
        let hp = V3(x: M.lerp(pa.x, pb.x, hf), y: M.lerp(pa.y, pb.y, hf), z: M.lerp(pa.z, pb.z, hf))
        let depth = 0.5 + 0.5 * max(-1.0, min(1.0, hp.z))
        let centre = project(hp)
        let headRGB = f.rgb(0.5 - 0.5 * cos(hu / Double(count) * M.tau + t * 0.6), lit: 0.72)
        if !f.isLight {
            f.glow(&gc, centre, 0.34 * s, headRGB, 0.42 * (0.5 + 0.5 * depth))
        }
        f.disc(&gc, centre, (0.105 + 0.045 * depth) * s, dimmed(headRGB, 0.70 + 0.30 * depth).color())
    }
}

// MARK: - Mercury

enum MercurySpinner {
    private static let count = 7

    static func draw(_ gc: inout GraphicsContext, _ f: SpinFrame, _ sc: SpinScratch) {
        let t = f.t
        let s = f.s

        struct Blob {
            var x = 0.0
            var y = 0.0
            var r = 0.0
        }

        var blobs = [Blob](repeating: Blob(), count: count)
        func add(_ i: Int, _ x: Double, _ y: Double, _ r: Double, _ w: Double) {
            blobs[i].x += x * w
            blobs[i].y += y * w
            blobs[i].r += r * w
        }

        if f.w[0] > 0.001 {
            // One drop, its outline kept alive by small lobes circling inside it.
            add(0, 0, 0, 0.45 + 0.045 * sin(t * M.tau / 2.8), f.w[0])
            for k in 1..<count {
                let a = t * 0.8 + Double(k) * M.tau / 6.0
                let rad = 0.30 + 0.07 * sin(t * 1.7 + Double(k) * 1.9)
                add(k, rad * cos(a), rad * sin(a), 0.22, f.w[0])
            }
        }
        if f.w[1] > 0.001 {
            // Two trios orbiting against each other, fusing whenever they cross.
            add(0, 0, 0, 0.25 + 0.06 * sin(t * 3.0), f.w[1])
            let orbit = 0.60 + 0.07 * sin(t * 2.1)
            for k in 1..<count {
                let trio = Double((k - 1) / 2) * M.tau / 3.0
                let a = k % 2 == 1 ? t * 1.5 + trio : -t * 1.5 + trio + M.tau / 6.0
                add(k, orbit * cos(a), orbit * sin(a), 0.215, f.w[1])
            }
        }
        if f.w[2] > 0.001 {
            // Six beads on a ring and a fat runner that swallows each as it passes.
            let a0 = t * 5.2
            add(0, 0.64 * cos(a0), 0.64 * sin(a0), 0.27, f.w[2])
            for k in 1..<count {
                let a = -t * 0.35 + Double(k) * M.tau / 6.0
                add(k, 0.64 * cos(a), 0.64 * sin(a), 0.20, f.w[2])
            }
        }
        if f.w[3] > 0.001 {
            // Droplets streaming left to right: three fat heads each dragging a
            // small tail, and one stray drop. This state must stay last: it
            // rebalances the positions the other states have accumulated.
            let lead = [0.0, 0.085, 0.30, 0.385, 0.60, 0.685, 0.86]
            let rest = 1.0 - f.w[3]
            for k in 0..<count {
                let frac = M.fract(t * 0.50 + lead[k])
                let swell = pow(max(0.0, sin(.pi * frac)), 0.55)
                let x = -1.20 + 2.40 * frac
                let y = 0.24 * sin(frac * M.tau * 1.25 + t * 1.6)
                blobs[k].r += (k % 2 == 1 ? 0.27 : 0.18) * swell * f.w[3]
                guard rest > 0.001 else {
                    blobs[k].x = x
                    blobs[k].y = y
                    continue
                }
                // A droplet wraps from the right edge to the left at zero size.
                // Mid-morph the other states still give it size, so near the
                // wrap its position is handed back to them rather than jumping.
                let pull = f.w[3] * M.smooth(min(frac, 1.0 - frac) / 0.12)
                blobs[k].x = blobs[k].x / rest * (1.0 - pull) + x * pull
                blobs[k].y = blobs[k].y / rest * (1.0 - pull) + y * pull
            }
        }

        func circles() -> Path {
            var path = Path()
            for b in blobs where b.r > 0.01 {
                let c = f.pt(b.x, b.y)
                let r = b.r * s
                path.addEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
            }
            return path
        }
        let shape = circles()
        let bounds = f.bounds

        if !f.isLight {
            var halo = gc
            halo.addFilter(.blur(radius: 0.34 * s))
            halo.fill(shape, with: .color(f.color(0.5, alpha: 0.34)))
        }

        gc.drawLayer { layer in
            // Blur then threshold fuses nearby circles into one liquid body
            // (filters run last-added first); the hairline blur on top restores
            // the antialiasing the threshold removes, so it is a fixed fraction
            // of a point rather than scaled with the slot.
            var goo = layer
            goo.addFilter(.blur(radius: 0.3))
            goo.addFilter(.alphaThreshold(min: 0.5, color: .white))
            goo.addFilter(.blur(radius: 0.12 * s))
            goo.drawLayer { inner in
                inner.fill(shape, with: .color(.white))
            }

            var paint = layer
            paint.blendMode = .sourceAtop
            paint.fill(
                Path(bounds),
                with: .linearGradient(
                    Gradient(colors: [f.color(0.0, lit: 0.18), f.color(1.0)]),
                    startPoint: f.pt(-0.9, -0.8),
                    endPoint: f.pt(0.9, 0.8)
                )
            )
            // Top sheen, then a soft shadow underneath, for a wet metallic read.
            paint.fill(
                Path(bounds),
                with: .linearGradient(
                    Gradient(stops: [
                        .init(color: Color.white.opacity(f.isLight ? 0.30 : 0.46), location: 0.0),
                        .init(color: Color.white.opacity(0.0), location: 0.52),
                        .init(color: Color.black.opacity(f.isLight ? 0.10 : 0.20), location: 1.0),
                    ]),
                    startPoint: f.pt(0, -0.85),
                    endPoint: f.pt(0, 0.85)
                )
            )
        }
    }
}

// MARK: - Glyphs

enum GlyphsSpinner {
    private static let strokes = 3
    /// Enough to bend a stroke smoothly.
    private static let points = 9

    static func draw(_ gc: inout GraphicsContext, _ f: SpinFrame, _ sc: SpinScratch) {
        sc.v[0] += f.dt * f.blend(0.0, 2.4, 0.0, 0.0)  // progress along the loop
        let t = f.t
        let s = f.s

        var pts = [[CGPoint]](
            repeating: [CGPoint](repeating: .zero, count: points),
            count: strokes
        )
        var alpha = [Double](repeating: 0, count: strokes)

        func add(_ k: Int, _ shape: [(Double, Double)], _ a: Double, _ w: Double) {
            for i in 0..<points {
                // Shapes may have fewer corners than a stroke has points.
                let at = Double(i) * Double(shape.count - 1) / Double(points - 1)
                let from = shape[Int(at)], to = shape[min(Int(at) + 1, shape.count - 1)]
                pts[k][i].x += M.lerp(from.0, to.0, M.fract(at)) * w
                pts[k][i].y += M.lerp(from.1, to.1, M.fract(at)) * w
            }
            alpha[k] += a * w
        }
        func line(_ ax: Double, _ ay: Double, _ bx: Double, _ by: Double) -> [(Double, Double)] {
            [(ax, ay), (bx, by)]
        }

        if f.w[0] > 0.001 {
            // Typing dots: each stroke shrinks to a point and hops in turn.
            for k in 0..<strokes {
                let hop = pow(max(0.0, sin(t * M.tau / 1.25 - Double(k) * 0.95)), 1.6)
                let x = (Double(k) - 1.0) * 0.64
                add(k, line(x - 0.004, 0.14 - 0.44 * hop, x + 0.004, 0.14 - 0.44 * hop), 0.64 + 0.36 * hop, f.w[0])
            }
        }
        if f.w[1] > 0.001 {
            // A thought turned over: three strokes chase each other round a figure of eight. Not a
            // star, a knot or a ring, which are the provider logos above the editor.
            for k in 0..<strokes {
                let phase = Double(k) * M.tau / 3.0
                let length = 1.50 + 0.20 * sin(t * 2.2 + phase)
                let loop = (0..<points).map { i -> (Double, Double) in
                    let a = sc.v[0] - phase - length * Double(i) / Double(points - 1)
                    let d = 1.0 + sin(a) * sin(a)
                    return (cos(a) / d, 1.38 * sin(a) * cos(a) / d)
                }
                add(k, loop, 1.0, f.w[1])
            }
        }
        let del = M.clamp01(f.delegating)
        let execCmd = f.w[2] * (1.0 - del)
        let execSub = f.w[2] * del
        if execCmd > 0.001 {
            // A shell prompt: the chevron nudges forward, the cursor blinks.
            let nudge = 0.10 * pow(max(0.0, sin(M.fract(t / 0.9) * M.tau)), 2.0)
            let blink = M.fract(t / 0.9) < 0.55 ? 1.0 : 0.22
            let chevron: [(Double, Double)] = [
                (-0.86 + nudge, -0.50), (-0.58 + nudge, -0.25), (-0.30 + nudge, 0.0),
                (-0.58 + nudge, 0.25), (-0.86 + nudge, 0.50),
            ]
            add(0, chevron, 1.0, execCmd)
            // The prompt needs two strokes; the third hides under the cursor.
            add(1, line(0.08, 0.50, 0.92, 0.50), blink, execCmd)
            add(2, line(0.08, 0.50, 0.92, 0.50), 0.0, execCmd)
        }
        if execSub > 0.001 {
            // A branching fork: the lead trunk splits into two parallel worker tracks
            // with a pulse flowing from trunk to tips.
            let wave = M.fract(t / 1.4) * M.tau
            let p0 = 0.5 + 0.5 * sin(wave)
            let p1 = 0.5 + 0.5 * sin(wave - 1.2)
            let p2 = 0.5 + 0.5 * sin(wave - 2.4)
            let topReach = 0.80 + 0.14 * p1
            let botReach = 0.80 + 0.14 * p2
            add(0, line(-0.96, 0.0, -0.22, 0.0), 0.72 + 0.28 * p0, execSub)
            add(1, [
                (-0.22, 0.0), (-0.04, -0.26), (0.18, -0.48), (0.48, -0.52), (topReach, -0.52),
            ], 0.58 + 0.42 * p1, execSub)
            add(2, [
                (-0.22, 0.0), (-0.04, 0.26), (0.18, 0.48), (0.48, 0.52), (botReach, 0.52),
            ], 0.58 + 0.42 * p2, execSub)
        }
        if f.w[3] > 0.001 {
            // Three lines of text written out one after another, then wiped.
            let cycle = M.fract(t / 1.9)
            let wipe = M.smooth((cycle - 0.84) / 0.16)
            let lengths = [1.70, 1.70, 1.05]
            for k in 0..<strokes {
                let grow = M.smooth(cycle * 3.7 - Double(k) * 1.05)
                let y = (Double(k) - 1.0) * 0.50
                let end = -0.85 + lengths[k] * grow
                let start = M.lerp(-0.85, end, wipe)
                add(k, line(start, y, end, y), M.clamp01((end - start) / 0.12), f.w[3])
            }
        }

        let width = f.blend(0.34, 0.20, 0.20, 0.20) * s
        var visible: [(path: Path, mix: Double, alpha: Double)] = []
        for k in 0..<strokes {
            let a = M.clamp01(alpha[k])
            guard a > 0.01 else { continue }
            var path = Path()
            path.move(to: f.pt(Double(pts[k][0].x), Double(pts[k][0].y)))
            for i in 1..<points {
                path.addLine(to: f.pt(Double(pts[k][i].x), Double(pts[k][i].y)))
            }
            visible.append((path, Double(k) / Double(strokes - 1), a))
        }
        if !f.isLight {
            // One blurred pass for all the halos.
            var halo = gc
            halo.addFilter(.blur(radius: 0.16 * s))
            halo.drawLayer { layer in
                for stroke in visible {
                    layer.stroke(
                        stroke.path,
                        with: .color(f.color(stroke.mix, alpha: 0.50 * stroke.alpha)),
                        style: StrokeStyle(lineWidth: width * 1.15, lineCap: .round, lineJoin: .round)
                    )
                }
            }
        }
        for stroke in visible {
            gc.stroke(
                stroke.path,
                with: .color(f.color(stroke.mix, lit: 0.12, alpha: stroke.alpha)),
                style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round)
            )
        }
    }
}

// MARK: - Harmonic Matrix

enum HarmonicMatrixSpinner {
    private static let cellCount = 9
    /// Clocked perimeter-to-center traversal order for Executing.
    private static let execOrder = [0, 1, 2, 5, 8, 7, 6, 3, 4]
    private static let execSlotForCell: [Int] = {
        var map = [Int](repeating: 0, count: cellCount)
        for (slot, cell) in execOrder.enumerated() { map[cell] = slot }
        return map
    }()
    private static let synapsePairs: [(Int, Int)] = [
        (0, 1), (1, 2), (3, 4), (4, 5), (6, 7), (7, 8),
        (0, 3), (3, 6), (1, 4), (4, 7), (2, 5), (5, 8),
        (0, 4), (4, 8), (2, 4), (4, 6),
    ]

    private struct Cell {
        let sx: Double
        let sy: Double
        let sw: Double
        let sh: Double
        let sr: Double
        let alpha: Double
        let mix: Double
        let thinkPulse: Double
    }

    static func draw(_ gc: inout GraphicsContext, _ f: SpinFrame, _ sc: SpinScratch) {
        let t = f.t
        let s = f.s
        guard s > 0 else { return }
        let wWait = f.w[0]
        let wThink = f.w[1]
        let wExec = f.w[2]
        let wResp = f.w[3]

        // Reduced-period phases keep trigonometry crisp even at large epoch timestamps.
        let waitPhase = M.fract(t / 2.75) * M.tau
        let thinkPhase = M.fract(t / 1.75) * M.tau
        let thinkDriftA = M.fract(t / 3.5) * M.tau
        let thinkDriftB = M.fract(t / 3.9) * M.tau
        let execStep = M.fract(t / 1.06) * Double(cellCount)
        let respFast = M.fract(t / 1.02) * M.tau
        let respSlow = M.fract(t / 2.6) * M.tau

        var cells: [Cell] = []
        cells.reserveCapacity(cellCount)

        for i in 0..<cellCount {
            let col = i % 3
            let row = i / 3
            let gx = Double(col - 1) * 0.52
            let gy = Double(row - 1) * 0.52
            let distCenter = hypot(Double(col - 1), Double(row - 1))

            // Waiting: calm 3x3 micro-dots breathing radially from the centre cell.
            let wWave = 0.5 + 0.5 * sin(waitPhase - distCenter * 1.15)
            let wx = gx * 0.90
            let wy = gy * 0.90
            let ww = 0.19 + 0.07 * wWave
            let wh = ww
            let wr = 0.5
            let wa = 0.26 + 0.68 * (i == 4 ? (0.55 + 0.45 * wWave) : wWave * 0.68)
            let wMix = distCenter / 1.42

            // Thinking: expanded neural lattice pulsing diagonally with synapse edges.
            let diag = Double(col + row) * 0.72
            let tPulse = 0.5 + 0.5 * sin(thinkPhase - diag)
            let driftX = sin(thinkDriftA + Double(i)) * 0.038
            let driftY = cos(thinkDriftB + Double(i) * 1.3) * 0.038
            let tx = gx * 1.08 + driftX
            let ty = gy * 1.08 + driftY
            let tw = 0.18 + 0.12 * tPulse
            let th = tw
            let tr = 0.5
            let ta = 0.30 + 0.70 * tPulse
            let tMix = Double(col + row) / 4.0

            // Executing: sharp-cornered clocked execution pipeline blocks.
            let orderIdx = Double(execSlotForCell[i])
            let rawDelta = execStep - orderIdx
            let delta = rawDelta >= 0 ? rawDelta : rawDelta + Double(cellCount)
            let active = exp(-delta * 0.95)
            let ex = gx * 0.96
            let ey = gy * 0.96
            let ew = 0.25 + 0.085 * active
            let eh = ew
            let er = 0.16
            let ea = 0.24 + 0.76 * active
            let eMix = M.lerp(0.78, 0.08, M.smooth((active - 0.20) / 0.50))

            // Responding: all 9 cells unfold into 9 pill-shaped equalizer bars.
            let frac = Double(i) / Double(cellCount - 1)
            let rx = -1.00 + frac * 2.00
            let ry = 0.0
            let rw = 0.138
            let env = 0.45 + 0.55 * sin(frac * .pi)
            let voice = 0.5 + 0.5 * sin(frac * 5.2 - respFast) * cos(frac * 2.1 - respSlow)
            let rh = (0.30 + 1.18 * voice) * env
            let rr = 0.5
            let ra = 0.44 + 0.56 * voice
            let rMix = frac

            let x = wx * wWait + tx * wThink + ex * wExec + rx * wResp
            let y = wy * wWait + ty * wThink + ey * wExec + ry * wResp
            let cw = ww * wWait + tw * wThink + ew * wExec + rw * wResp
            let ch = wh * wWait + th * wThink + eh * wExec + rh * wResp
            let cr = wr * wWait + tr * wThink + er * wExec + rr * wResp
            let alpha = wa * wWait + ta * wThink + ea * wExec + ra * wResp
            let mix = wMix * wWait + tMix * wThink + eMix * wExec + rMix * wResp

            let pt = f.pt(x, y)
            cells.append(Cell(
                sx: Double(pt.x),
                sy: Double(pt.y),
                sw: cw * s,
                sh: ch * s,
                sr: cr * min(cw, ch) * s,
                alpha: M.clamp01(alpha),
                mix: mix,
                thinkPulse: tPulse
            ))
        }

        // Thinking: synapse filaments connecting adjacent active nodes.
        if wThink > 0.02 {
            for (u, v) in synapsePairs {
                let a = cells[u]
                let b = cells[v]
                let strength = a.thinkPulse * b.thinkPulse
                guard strength > 0.08 else { continue }
                let edgeFade = M.smooth((strength - 0.08) / 0.14)
                var path = Path()
                path.move(to: CGPoint(x: a.sx, y: a.sy))
                path.addLine(to: CGPoint(x: b.sx, y: b.sy))
                gc.stroke(
                    path,
                    with: .color(f.color(0.5 * (a.mix + b.mix), alpha: (0.14 + 0.54 * strength) * edgeFade * wThink)),
                    style: StrokeStyle(lineWidth: max(0.75, (0.042 + 0.038 * strength) * s), lineCap: .round)
                )
            }
        }

        for cell in cells {
            let litRGB = f.rgb(cell.mix, lit: 0.24 * cell.alpha)
            if !f.isLight, cell.alpha > 0.55 {
                let glowR = min(max(cell.sw, cell.sh) * 0.85, 0.48 * s)
                let glowAlpha = ((cell.alpha - 0.55) / 0.45) * 0.28
                f.glow(
                    &gc,
                    CGPoint(x: cell.sx, y: cell.sy),
                    glowR,
                    litRGB,
                    glowAlpha
                )
            }
            let rect = CGRect(
                x: cell.sx - cell.sw * 0.5,
                y: cell.sy - cell.sh * 0.5,
                width: cell.sw,
                height: cell.sh
            )
            let corner = min(cell.sr, min(cell.sw, cell.sh) * 0.5)
            gc.fill(
                Path(roundedRect: rect, cornerRadius: corner, style: .continuous),
                with: .color(litRGB.color(opacity: cell.alpha))
            )
        }
    }
}

// MARK: - Precision Astrolabe

enum AstrolabeSpinner {
    private static let arcCount = 6
    private static let arcSamples = 14
    private static let ringRadii = [0.38, 0.63, 0.86]
    private static let ringSpeeds = [1.85, -1.25, 0.88]

    /// Smooth Swiss mechanical detent: brisk ease-out jump then micro-settle hold.
    private static func steppedDetent(ticks: Double) -> (angleSteps: Double, pulse: Double) {
        let whole = floor(ticks)
        let frac = ticks - whole
        let eased = 1.0 - pow(1.0 - min(1.0, frac * 2.2), 3.0)
        return (whole + eased, exp(-frac * 6.5))
    }

    static func draw(_ gc: inout GraphicsContext, _ f: SpinFrame, _ sc: SpinScratch) {
        let t = f.t
        let s = f.s
        guard s > 0 else { return }
        let wWait = f.w[0]
        let wThink = f.w[1]
        let wExec = f.w[2]
        let wResp = f.w[3]

        let peak = f.w.max() ?? 1.0
        let morphEnergy = M.clamp01(2.0 * (1.0 - peak))

        let breathPhase = M.fract(t / 3.0) * M.tau
        let breath = (0.5 + 0.5 * sin(breathPhase))
        let waitSpin = M.fract(t / 16.5) * M.tau

        // 6 ticks per full revolution (4.2 ticks/sec); wrap modulo 6 so the
        // angle stays in [0, tau) even at large epoch timestamps.
        let tickCycle = M.fract(t * 4.2 / 6.0) * 6.0
        let (detentSteps, rawDetentPulse) = steppedDetent(ticks: tickCycle)
        let detentPulse = rawDetentPulse
        let respWaveShift = M.fract(t * 2.6 / Double(arcCount)) * Double(arcCount)
        let respJewelPulse = (0.5 + 0.5 * sin(M.fract(t / 1.25) * M.tau))

        let swirl = morphEnergy * 0.38
        let cosSwirl = cos(swirl)
        let sinSwirl = sin(swirl)

        // Sample each of the 6 arcs in Cartesian space so morphs between circular
        // rings and rightward radar wavefronts glide cleanly without angular unwinding.
        for i in 0..<arcCount {
            let pair = i / 2
            let side = i % 2
            let id = Double(i)

            // Waiting: calm breathing watch bezel divided into 6 gentle segments.
            let wRad = 0.64 + 0.045 * breath
            let wAng = (id / Double(arcCount)) * M.tau + waitSpin
            let wSweep = Double.pi * 0.24
            let wThick = 0.088
            let wAlpha = (0.40 + 0.34 * (0.5 + 0.5 * sin(breathPhase + id)))
            let wMix = (side == 0) ? 0.20 : 0.75

            // Thinking: 3 concentric counter-rotating astrolabe rings.
            let tRad = ringRadii[pair]
            let speed = ringSpeeds[pair]
            let tPeriod = M.tau / abs(speed)
            let tSpin = (speed >= 0 ? 1.0 : -1.0) * M.fract(t / tPeriod) * M.tau
            let tAng = tSpin + Double(side) * .pi + Double(pair) * 0.7
            let tSweep = pair == 0 ? 1.55 : (pair == 1 ? 1.25 : 1.05)
            let tThick = pair == 1 ? 0.105 : 0.085
            let tAlpha = pair == 2 ? 0.76 : 0.94
            let tMix = Double(pair) / 2.0

            // Executing: 6 interlocked escapement blades advancing in mechanical detents.
            let eRad = 0.68 - 0.04 * detentPulse
            let eAng = detentSteps * (.pi / 3.0) + (id / Double(arcCount)) * M.tau
            let eSweep = 0.68
            let eThick = 0.135
            let eAlpha = (side == 0) ? 0.96 : 0.78
            let eMix = (side == 0) ? 0.05 : 0.92

            // Responding: rightward-propagating concentric radar/signal arcs from left emitter.
            let waveFrac = M.fract((id + respWaveShift) / Double(arcCount))
            let rOx = -0.82
            let rRad = 0.24 + waveFrac * 1.62
            let rAng = -0.58
            let rSweep = 1.16
            let rThick = 0.11 * (1.0 - waveFrac * 0.35)
            let rAlpha = sin(waveFrac * .pi) * 0.95
            let rMix = waveFrac

            let thick = wThick * wWait + tThick * wThink + eThick * wExec + rThick * wResp
            let alpha = M.clamp01(wAlpha * wWait + tAlpha * wThink + eAlpha * wExec + rAlpha * wResp)
            let mix = wMix * wWait + tMix * wThink + eMix * wExec + rMix * wResp
            let col = f.rgb(mix, lit: 0.18)

            // When a radar wave wraps near waveFrac 0 or 1, its own alpha is 0,
            // but mid-morph the other states still make the arc visible. Hand its
            // position smoothly back to the other states near the wrap, and fade
            // that handback out as `rest` approaches 0 so settling into Responding
            // never distorts or snaps arcs in the wrap zone.
            let rest = wWait + wThink + wExec
            let wrapSmooth = M.smooth(min(waveFrac, 1.0 - waveFrac) / 0.12)
            let pullFactor = M.lerp(1.0, wrapSmooth, M.smooth(rest / 0.15))
            let respPull = rest > 0.001 ? wResp * pullFactor : 1.0
            let otherScale = rest > 0.001 ? (1.0 - respPull) / rest : 0.0

            var path = Path()
            var tip = CGPoint.zero
            for k in 0...arcSamples {
                let u = Double(k) / Double(arcSamples)
                let wa = wAng + u * wSweep
                let ta = tAng + u * tSweep
                let ea = eAng + u * eSweep
                let ra = rAng + u * rSweep

                let ox = (cos(wa) * wRad) * wWait
                    + (cos(ta) * tRad) * wThink
                    + (cos(ea) * eRad) * wExec
                let oy = (sin(wa) * wRad) * wWait
                    + (sin(ta) * tRad) * wThink
                    + (sin(ea) * eRad) * wExec
                var x = ox * otherScale + (rOx + cos(ra) * rRad) * respPull
                var y = oy * otherScale + (sin(ra) * rRad) * respPull

                if swirl > 0.002 {
                    let nx = x * cosSwirl - y * sinSwirl
                    let ny = x * sinSwirl + y * cosSwirl
                    x = nx
                    y = ny
                }
                let pt = f.pt(x, y)
                if k == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
                if k == arcSamples { tip = pt }
            }

            if alpha > 0.008 {
                gc.stroke(
                    path,
                    with: .color(col.color(opacity: alpha)),
                    style: StrokeStyle(lineWidth: max(0.9, thick * s), lineCap: .round, lineJoin: .round)
                )

                // Vernier jewel pip at the arc tip during Thinking & Executing.
                let pipWeight = wThink * 0.90 + wExec * 0.65
                if pipWeight > 0.05 {
                    let pipR = (0.075 + 0.025 * wExec) * s
                    let pipCol = f.rgb(mix, lit: 0.42)
                    let pipAlpha = M.clamp01(alpha * pipWeight)
                    if !f.isLight {
                        f.glow(&gc, tip, pipR * 1.9, pipCol, pipAlpha * 0.35)
                    }
                    f.disc(&gc, tip, pipR, pipCol.color(opacity: pipAlpha))
                }
            }
        }

        // Centre watch jewel (glides left to anchor the radar emitter during Responding).
        let jewelPt = f.pt(-0.82 * wResp, 0.0)
        let jewelR = (0.17 + 0.04 * breath * wWait + 0.05 * detentPulse * wExec + 0.04 * respJewelPulse * wResp) * s
        let jewelRGB = f.rgb(0.35, lit: 0.32 + 0.25 * detentPulse * wExec)
        if !f.isLight {
            f.glow(&gc, jewelPt, jewelR * 1.9, jewelRGB, 0.44)
        }
        f.disc(&gc, jewelPt, jewelR, jewelRGB.color(opacity: 0.94))
        if !f.isLight {
            let specR = jewelR * 0.40
            f.disc(
                &gc,
                CGPoint(x: jewelPt.x - jewelR * 0.26, y: jewelPt.y - jewelR * 0.26),
                specR,
                Color.white.opacity(0.52)
            )
        }
    }
}
