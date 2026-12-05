import SwiftUI

typealias RGB = PCodeGyroSpinner.RGB

let tau = 2.0 * Double.pi

func clamp01(_ x: Double) -> Double { max(0.0, min(1.0, x)) }
func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }
func smooth(_ x: Double) -> Double {
    let c = clamp01(x)
    return c * c * (3.0 - 2.0 * c)
}
func fract(_ x: Double) -> Double { x - floor(x) }
/// Deterministic 0..<1 hash of two integers, for stable pseudo-random patterns.
func hash01(_ a: Int, _ b: Int) -> Double {
    fract(sin(Double(a) * 127.1 + Double(b) * 311.7) * 43758.5453)
}

struct V3 {
    var x: Double
    var y: Double
    var z: Double

    static let zero = V3(x: 0, y: 0, z: 0)

    static func + (a: V3, b: V3) -> V3 { V3(x: a.x + b.x, y: a.y + b.y, z: a.z + b.z) }
    static func - (a: V3, b: V3) -> V3 { V3(x: a.x - b.x, y: a.y - b.y, z: a.z - b.z) }
    static func * (a: V3, k: Double) -> V3 { V3(x: a.x * k, y: a.y * k, z: a.z * k) }
    static func += (a: inout V3, b: V3) { a = a + b }

    func dot(_ o: V3) -> Double { x * o.x + y * o.y + z * o.z }
    func cross(_ o: V3) -> V3 {
        V3(x: y * o.z - z * o.y, y: z * o.x - x * o.z, z: x * o.y - y * o.x)
    }
    var length: Double { sqrt(dot(self)) }
    var normalized: V3 {
        let l = length
        return l > 1e-9 ? self * (1.0 / l) : .zero
    }

    /// Rotate about Y (yaw), then X (pitch), then Z (roll).
    func rotated(yaw: Double, pitch: Double, roll: Double = 0) -> V3 {
        let x1 = x * cos(yaw) + z * sin(yaw)
        let z1 = -x * sin(yaw) + z * cos(yaw)
        let y2 = y * cos(pitch) - z1 * sin(pitch)
        let z2 = y * sin(pitch) + z1 * cos(pitch)
        let x3 = x1 * cos(roll) - y2 * sin(roll)
        let y3 = x1 * sin(roll) + y2 * cos(roll)
        return V3(x: x3, y: y3, z: z2)
    }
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
    let c1: RGB
    let c2: RGB
    let isLight: Bool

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

    func rgb(_ mix: Double, lit: Double = 0) -> RGB {
        let base = c1.mixed(with: c2, t: clamp01(mix))
        return lit > 0 ? base.lit(lit, isLight: isLight) : base
    }

    func color(_ mix: Double, lit: Double = 0, alpha: Double = 1) -> Color {
        rgb(mix, lit: lit).color(opacity: clamp01(alpha))
    }

    func disc(_ gc: inout GraphicsContext, _ c: CGPoint, _ r: Double, _ color: Color) {
        gc.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)), with: .color(color))
    }

    func glow(_ gc: inout GraphicsContext, _ c: CGPoint, _ r: Double, _ rgb: RGB, _ alpha: Double) {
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
    var v: [Double]

    init(seed: Double = 0) {
        v = Array(repeating: seed, count: 4)
    }
}

typealias SpinDraw = (inout GraphicsContext, SpinFrame, SpinScratch) -> Void

struct SpinnerOption: Identifiable {
    enum Kind {
        /// The shipped `PCodeMorphSpinner`, shown as the baseline.
        case shipped
        case custom(SpinDraw)
    }

    let id: String
    let name: String
    let blurb: String
    /// What it becomes while waiting, thinking, executing and responding.
    let forms: [String]
    let kind: Kind
}

enum SpinPalette: String, CaseIterable, Identifiable {
    case cyanViolet = "Cyan / Violet"
    case tealRose = "Teal / Rose"
    case blueMint = "Blue / Mint"
    case amberCoral = "Amber / Coral"

    var id: String { rawValue }

    func colors(isLight: Bool) -> (RGB, RGB) {
        switch (self, isLight) {
        case (.cyanViolet, false): return (RGB(r: 0.36, g: 0.80, b: 0.98), RGB(r: 0.76, g: 0.56, b: 0.98))
        case (.cyanViolet, true): return (RGB(r: 0.08, g: 0.48, b: 0.78), RGB(r: 0.55, g: 0.25, b: 0.78))
        case (.tealRose, false): return (RGB(r: 0.45, g: 0.90, b: 0.80), RGB(r: 0.98, g: 0.52, b: 0.68))
        case (.tealRose, true): return (RGB(r: 0.05, g: 0.55, b: 0.50), RGB(r: 0.80, g: 0.20, b: 0.42))
        case (.blueMint, false): return (RGB(r: 0.42, g: 0.62, b: 1.00), RGB(r: 0.50, g: 0.95, b: 0.72))
        case (.blueMint, true): return (RGB(r: 0.14, g: 0.36, b: 0.86), RGB(r: 0.06, g: 0.58, b: 0.38))
        case (.amberCoral, false): return (RGB(r: 1.00, g: 0.78, b: 0.36), RGB(r: 1.00, g: 0.48, b: 0.44))
        case (.amberCoral, true): return (RGB(r: 0.78, g: 0.48, b: 0.02), RGB(r: 0.82, g: 0.24, b: 0.20))
        }
    }
}

/// The amber pair the shipped spinner shifts to on retries and trust waits.
/// Copied from `PCodeMorphSpinner.body`, where it is inline; keep in step.
func attentionColors(isLight: Bool) -> (RGB, RGB) {
    isLight
        ? (RGB(r: 0.84, g: 0.46, b: 0.04), RGB(r: 0.92, g: 0.62, b: 0.12))
        : (RGB(r: 0.98, g: 0.67, b: 0.18), RGB(r: 0.99, g: 0.85, b: 0.44))
}

/// Hosts one custom design on the production `PCodeActivityMorphEngine`, so it
/// gets the same debounce and ~400ms spring between states as the shipped
/// spinner, and the same static pose under Reduce Motion.
struct MorphSpinnerView: View {
    let draw: SpinDraw
    let phase: String
    let c1: RGB
    let c2: RGB
    let isLight: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var box = Box()

    private final class Box {
        var engine = PCodeActivityMorphEngine()
        let scratch = SpinScratch()
        var last: Double?
    }

    var body: some View {
        let target = PCodeActivityState.classify(phase)
        let attention = PCodeActivityState.isAttention(phase)
        let attn = attentionColors(isLight: isLight)

        // 30fps, the cap the status strip uses.
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reduceMotion)) { context in
            let now = context.date.timeIntervalSinceReferenceDate
            Canvas { gc, size in
                box.engine.step(
                    rawTarget: target,
                    attention: attention,
                    at: now,
                    reduceMotion: reduceMotion,
                    paused: reduceMotion
                )
                let dt = reduceMotion ? 0.0 : box.last.map { max(0.0, min(now - $0, 0.1)) } ?? 0.0
                box.last = now
                let k = box.engine.attentionWeight
                let frame = SpinFrame(
                    size: size,
                    t: reduceMotion ? 0.65 : now,
                    dt: dt,
                    w: PCodeActivityState.allCases.map { box.engine.weight(for: $0) },
                    c1: c1.mixed(with: attn.0, t: k),
                    c2: c2.mixed(with: attn.1, t: k),
                    isLight: isLight
                )
                draw(&gc, frame, box.scratch)
            }
        }
        .accessibilityHidden(true)
    }
}

/// One frozen frame at explicit weights, for contact sheets. Phases a live
/// view integrates over time are all seeded with `t`, so a frame is a
/// representative pose rather than an instant from a real run.
struct StaticSpinnerView: View {
    let draw: SpinDraw
    let weights: [Double]
    let t: Double
    let c1: RGB
    let c2: RGB
    let isLight: Bool

    var body: some View {
        Canvas { gc, size in
            let frame = SpinFrame(size: size, t: t, dt: 0, w: weights, c1: c1, c2: c2, isLight: isLight)
            draw(&gc, frame, SpinScratch(seed: t))
        }
    }
}
