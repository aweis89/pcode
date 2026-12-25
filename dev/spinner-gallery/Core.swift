import SwiftUI

// What the gallery adds on top of the app's `CanvasSpinners.swift`: the
// option list's model, preview palettes, the extra vector maths only the
// unshipped candidates need, and a frozen-frame view for contact sheets.

typealias RGB = GyroSpinner.RGB

/// Deterministic 0..<1 hash of two integers, for stable pseudo-random patterns.
func hash01(_ a: Int, _ b: Int) -> Double {
    SpinMath.fract(sin(Double(a) * 127.1 + Double(b) * 311.7) * 43758.5453)
}

extension SpinVec3 {
    static func - (a: SpinVec3, b: SpinVec3) -> SpinVec3 {
        SpinVec3(x: a.x - b.x, y: a.y - b.y, z: a.z - b.z)
    }

    func dot(_ o: SpinVec3) -> Double { x * o.x + y * o.y + z * o.z }
    func cross(_ o: SpinVec3) -> SpinVec3 {
        SpinVec3(x: y * o.z - z * o.y, y: z * o.x - x * o.z, z: x * o.y - y * o.x)
    }
    var normalized: SpinVec3 {
        let l = sqrt(dot(self))
        return l > 1e-9 ? self * (1.0 / l) : .zero
    }

    /// Rotate about Y (yaw), then X (pitch), then Z (roll).
    func rotated(yaw: Double, pitch: Double, roll: Double = 0) -> SpinVec3 {
        let x1 = x * cos(yaw) + z * sin(yaw)
        let z1 = -x * sin(yaw) + z * cos(yaw)
        let y2 = y * cos(pitch) - z1 * sin(pitch)
        let z2 = y * sin(pitch) + z1 * cos(pitch)
        let x3 = x1 * cos(roll) - y2 * sin(roll)
        let y3 = x1 * sin(roll) + y2 * cos(roll)
        return SpinVec3(x: x3, y: y3, z: z2)
    }
}

struct SpinnerOption: Identifiable {
    enum Kind {
        /// `MorphSpinner`, the default.
        case shipped
        case custom(SpinDraw)
    }

    let id: String
    let name: String
    let blurb: String
    /// What it becomes while waiting, thinking, executing and responding.
    let forms: [String]
    let kind: Kind
    /// A brand's own colours, used instead of the chosen palette.
    var colors: ((_ isLight: Bool) -> (RGB, RGB))?
    /// The provider and model named beside the logo in a mock-up of the pill above the editor.
    var pill: String?

    func colors(_ palette: SpinPalette, isLight: Bool) -> (RGB, RGB) {
        colors?(isLight) ?? palette.colors(isLight: isLight)
    }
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

/// One frozen frame at explicit weights, for contact sheets. The design first runs
/// unseen from time zero at those weights, so whatever it integrates over time
/// has reached a pose a live view would show.
struct StaticSpinnerView: View {
    /// Live views draw at `CFAbsoluteTimeGetCurrent()`. Sheets use times as large, so a
    /// design that loses precision there looks frozen here too.
    private static let clockStart = 800_000_000.0

    let draw: SpinDraw
    let weights: [Double]
    let t: Double
    let c1: RGB
    let c2: RGB
    let isLight: Bool
    var attention = 0.0

    var body: some View {
        Canvas { gc, size in
            let scratch = SpinScratch()
            let step = 1.0 / 30.0
            func frame(at time: Double) -> SpinFrame {
                SpinFrame(size: size, t: Self.clockStart + time, dt: step, w: weights, c1: c1, c2: c2, isLight: isLight,
                    attention: attention)
            }
            var unseen = gc
            unseen.opacity = 0
            for k in stride(from: Int(t / step), to: 0, by: -1) {
                var pass = unseen
                draw(&pass, frame(at: t - Double(k) * step), scratch)
            }
            draw(&gc, frame(at: t), scratch)
        }
    }
}
