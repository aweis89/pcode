import SwiftUI

// What the gallery adds on top of the app's `PCodeCanvasSpinners.swift`: the
// option list's model, preview palettes, the extra vector maths only the
// unshipped candidates need, and a frozen-frame view for contact sheets.

typealias RGB = PCodeGyroSpinner.RGB

/// Deterministic 0..<1 hash of two integers, for stable pseudo-random patterns.
func hash01(_ a: Int, _ b: Int) -> Double {
    PCodeSpinMath.fract(sin(Double(a) * 127.1 + Double(b) * 311.7) * 43758.5453)
}

extension PCodeSpinVec3 {
    static func - (a: PCodeSpinVec3, b: PCodeSpinVec3) -> PCodeSpinVec3 {
        PCodeSpinVec3(x: a.x - b.x, y: a.y - b.y, z: a.z - b.z)
    }

    func dot(_ o: PCodeSpinVec3) -> Double { x * o.x + y * o.y + z * o.z }
    func cross(_ o: PCodeSpinVec3) -> PCodeSpinVec3 {
        PCodeSpinVec3(x: y * o.z - z * o.y, y: z * o.x - x * o.z, z: x * o.y - y * o.x)
    }
    var normalized: PCodeSpinVec3 {
        let l = sqrt(dot(self))
        return l > 1e-9 ? self * (1.0 / l) : .zero
    }

    /// Rotate about Y (yaw), then X (pitch), then Z (roll).
    func rotated(yaw: Double, pitch: Double, roll: Double = 0) -> PCodeSpinVec3 {
        let x1 = x * cos(yaw) + z * sin(yaw)
        let z1 = -x * sin(yaw) + z * cos(yaw)
        let y2 = y * cos(pitch) - z1 * sin(pitch)
        let z2 = y * sin(pitch) + z1 * cos(pitch)
        let x3 = x1 * cos(roll) - y2 * sin(roll)
        let y3 = x1 * sin(roll) + y2 * cos(roll)
        return PCodeSpinVec3(x: x3, y: y3, z: z2)
    }
}

struct SpinnerOption: Identifiable {
    enum Kind {
        /// `PCodeMorphSpinner`, the default.
        case shipped
        case custom(PCodeSpinDraw)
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

/// One frozen frame at explicit weights, for contact sheets. Phases a live
/// view integrates over time are all seeded with `t`, so a frame is a
/// representative pose rather than an instant from a real run.
struct StaticSpinnerView: View {
    let draw: PCodeSpinDraw
    let weights: [Double]
    let t: Double
    let c1: RGB
    let c2: RGB
    let isLight: Bool
    /// Draw the Reduce Motion pose.
    var still = false

    var body: some View {
        Canvas { gc, size in
            let frame = PCodeSpinFrame(
                size: size, t: t, dt: 0, w: weights, c1: c1, c2: c2, isLight: isLight, isStill: still
            )
            let scratch = PCodeSpinScratch()
            scratch.v = scratch.v.map { _ in t }
            draw(&gc, frame, scratch)
        }
    }
}
