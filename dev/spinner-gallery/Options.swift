import SwiftUI

private typealias M = SpinMath
private typealias V3 = SpinVec3

// The morphing activity indicators. Adaptive 3D, Nebula, Filament, Mercury,
// Glyphs, Harmonic Matrix and Astrolabe are the app's own (the strip's
// click-to-cycle styles, drawn by the app's code). The provider logos are
// the app's too, for the model pill above the editor. Gem, Matrix and Pulse are
// candidates that live only here.

let spinnerOptions: [SpinnerOption] = [
    SpinnerOption(
        id: "logo-claude",
        name: "Claude logo",
        blurb: "The burst, with rays that move on their own.",
        forms: ["breathing", "rippling rays", "ticking turn", "voice burst"],
        kind: .custom(ClaudeLogoSpinner.draw),
        colors: { _ in ClaudeLogoSpinner.colors },
        pill: "Claude / opus"
    ),
    SpinnerOption(
        id: "logo-openai",
        name: "OpenAI logo",
        blurb: "The knot, with light running through its strands.",
        forms: ["breathing", "chasing light", "60° steps", "rings of light"],
        kind: .custom(OpenAILogoSpinner.draw),
        colors: OpenAILogoSpinner.colors,
        pill: "OpenAI / gpt"
    ),
    SpinnerOption(
        id: "logo-google",
        name: "Google logo",
        blurb: "The G opens into a ring of its four colours and closes again.",
        forms: ["colours in turn", "spinning ring", "90° steps", "flowing colours"],
        kind: .custom(GoogleLogoSpinner.draw),
        colors: { _ in GoogleLogoSpinner.colors },
        pill: "Google / gemini"
    ),
    SpinnerOption(
        id: "shipped",
        name: "Adaptive 3D",
        blurb: "The default: ten glossy beads.",
        forms: ["halo", "gyro", "octahedron", "helix"],
        kind: .shipped
    ),
    SpinnerOption(
        id: "filament",
        name: "Filament",
        blurb: "One glowing thread and a comet riding it, re-tied into a new shape per state.",
        forms: ["wobbling ring", "trefoil knot", "ticking square", "twisting wave"],
        kind: .custom(FilamentSpinner.draw)
    ),
    SpinnerOption(
        id: "mercury",
        name: "Mercury",
        blurb: "Liquid metal: droplets that pool, split and re-merge.",
        forms: ["one drop", "orbiting drops", "chase ring", "stream"],
        kind: .custom(MercurySpinner.draw)
    ),
    SpinnerOption(
        id: "harmonic-matrix",
        name: "Harmonic Matrix",
        blurb: "Nine micro-cells that breathe, link into synapses, step like a pipeline, then unfold into an equalizer.",
        forms: ["3x3 dots", "synapse web", "pipeline blocks", "9-bar wave"],
        kind: .custom(HarmonicMatrixSpinner.draw)
    ),
    SpinnerOption(
        id: "astrolabe",
        name: "Astrolabe",
        blurb: "Watchmaking arcs that counter-rotate, tick in mechanical detents, and unroll into radar waves.",
        forms: ["bezel + jewel", "astrolabe rings", "detent iris", "signal arcs"],
        kind: .custom(AstrolabeSpinner.draw)
    ),
    SpinnerOption(
        id: "gem",
        name: "Gem (gallery only)",
        blurb: "A lit, faceted solid that re-cuts itself. Every state is a different silhouette.",
        forms: ["pearl", "diamond", "ticking cube", "spark"],
        kind: .custom(Gem.draw)
    ),
    SpinnerOption(
        id: "matrix",
        name: "Matrix (gallery only)",
        blurb: "A 7x5 LED panel on the pixel grid. Very terminal.",
        forms: ["sonar ripple", "spiral", "code rain", "typed lines"],
        kind: .custom(Matrix.draw)
    ),
    SpinnerOption(
        id: "nebula",
        name: "Nebula",
        blurb: "A glass orb with colour swirling inside, like an assistant orb.",
        forms: ["orb + ping", "plasma blob", "spinner ring", "wave pill"],
        kind: .custom(NebulaSpinner.draw)
    ),
    SpinnerOption(
        id: "glyphs",
        name: "Glyphs",
        blurb: "Three pen strokes that redraw themselves into an icon you can read.",
        forms: ["typing dots", "asterisk", ">_ prompt", "written lines"],
        kind: .custom(GlyphsSpinner.draw)
    ),
    SpinnerOption(
        id: "pulse",
        name: "Pulse (gallery only)",
        blurb: "Five capsules, voice-mode style. The quietest of the set.",
        forms: ["rolling dots", "breathing", "staircase", "fast wave"],
        kind: .custom(Pulse.draw)
    ),
]

// MARK: - Gem

enum Gem {
    private struct Mesh {
        var dirs: [V3] = []
        var tris: [(Int, Int, Int)] = []
    }

    /// A cube with each face cut 2x2 (26 vertices, 48 triangles). Scaling every
    /// vertex along its direction gives an exact cube or octahedron, and a
    /// faceted pearl or six-pointed star, so one solid can morph between all four.
    private static let mesh: Mesh = {
        var mesh = Mesh()
        var index: [Int: Int] = [:]
        func vertex(_ x: Int, _ y: Int, _ z: Int) -> Int {
            let key = (x + 1) * 9 + (y + 1) * 3 + (z + 1)
            if let found = index[key] { return found }
            index[key] = mesh.dirs.count
            mesh.dirs.append(V3(x: Double(x), y: Double(y), z: Double(z)).normalized)
            return mesh.dirs.count - 1
        }
        for axis in 0..<3 {
            for sign in [-1, 1] {
                func corner(_ u: Int, _ v: Int) -> Int {
                    switch axis {
                    case 0: return vertex(sign, u, v)
                    case 1: return vertex(u, sign, v)
                    default: return vertex(u, v, sign)
                    }
                }
                for ku in [-1, 1] {
                    for kv in [-1, 1] {
                        let centre = corner(0, 0)
                        let edgeU = corner(ku, 0)
                        let tip = corner(ku, kv)
                        let edgeV = corner(0, kv)
                        // Split each quad from the face centre to the cube corner,
                        // which is the fold line of both the octahedron and the star.
                        for tri in [(centre, edgeU, tip), (centre, tip, edgeV)] {
                            let a = mesh.dirs[tri.0]
                            let b = mesh.dirs[tri.1]
                            let c = mesh.dirs[tri.2]
                            let outward = (b - a).cross(c - a).dot(a + b + c) > 0
                            mesh.tris.append(outward ? tri : (tri.0, tri.2, tri.1))
                        }
                    }
                }
            }
        }
        return mesh
    }()

    static func draw(_ gc: inout GraphicsContext, _ f: SpinFrame, _ sc: SpinScratch) {
        let t = f.t
        let s = f.s
        let mesh = Self.mesh

        // The cube turns a quarter and rests: all of its spin is packed into the
        // first half of each beat. The bump integrates to 1 over a beat.
        let beat = M.fract(t / 0.8)
        let tick = beat < 0.5 ? 2.0 * (1.0 - cos(4.0 * .pi * beat)) : 0.0
        // One shared orientation, integrated, with only the spin rate depending
        // on the state. Blending four separately rotated solids would squash the
        // shape flat half-way through a morph.
        sc.v[0] += f.dt * f.blend(0.7, 1.5, (.pi / 2) / 0.8 * tick, 1.3)
        let yaw = sc.v[0]
        let pitch = f.blend(0.45, 0.42 + 0.30 * sin(t * 0.9), 0.52, 0.38)
        let roll = f.blend(0.0, 0.25 * sin(t * 0.6), 0.0, 0.40 * sin(t * 0.8))

        let pearl = 0.70 * (1.0 + 0.045 * sin(t * M.tau / 2.8))
        let starP = 0.57 + 0.07 * sin(t * 4.4)

        var pos = [V3](repeating: .zero, count: mesh.dirs.count)
        for (i, d) in mesh.dirs.enumerated() {
            let ax = abs(d.x)
            let ay = abs(d.y)
            let az = abs(d.z)
            var radius = 0.0
            if f.w[0] > 0.001 { radius += pearl * f.w[0] }
            if f.w[1] > 0.001 { radius += 0.90 / (ax + ay + az) * f.w[1] }
            if f.w[2] > 0.001 { radius += 0.50 / max(ax, max(ay, az)) * f.w[2] }
            if f.w[3] > 0.001 {
                radius += 0.88 / pow(pow(ax, starP) + pow(ay, starP) + pow(az, starP), 1.0 / starP) * f.w[3]
            }
            pos[i] = (d * radius).rotated(yaw: yaw, pitch: pitch, roll: roll)
        }

        if !f.isLight {
            f.glow(&gc, f.pt(0, 0), 1.08 * s, f.rgb(0.5), 0.20)
        }

        let light = V3(x: -0.45, y: -0.65, z: 0.62).normalized
        let half = (light + V3(x: 0, y: 0, z: 1)).normalized
        func project(_ p: V3) -> CGPoint {
            let k = 1.0 / (1.0 - max(-1.0, min(1.0, p.z)) * 0.14)
            return f.pt(p.x * k, p.y * k)
        }

        struct Face {
            let path: Path
            let z: Double
            let color: Color
        }

        var faces: [Face] = []
        faces.reserveCapacity(mesh.tris.count)
        for tri in mesh.tris {
            let a = pos[tri.0]
            let b = pos[tri.1]
            let c = pos[tri.2]
            let n = (b - a).cross(c - a).normalized
            guard n.z > 0.0 else { continue }
            let lam = max(0.0, n.dot(light))
            let spec = pow(max(0.0, n.dot(half)), 16.0)
            let base = f.c2.mixed(with: f.c1, t: M.smooth(lam * 1.2))
            let k = f.isLight ? 0.70 + 0.30 * lam : 0.46 + 0.54 * lam
            let white = RGB(r: 1, g: 1, b: 1)
            let shaded = RGB(r: base.r * k, g: base.g * k, b: base.b * k)
                .mixed(with: white, t: M.clamp01(0.42 * spec + 0.14 * lam * lam))

            var path = Path()
            path.move(to: project(a))
            path.addLine(to: project(b))
            path.addLine(to: project(c))
            path.closeSubpath()
            faces.append(Face(path: path, z: (a.z + b.z + c.z) / 3.0, color: shaded.color()))
        }
        faces.sort { $0.z < $1.z }
        for face in faces {
            gc.fill(face.path, with: .color(face.color))
            // A hairline in the face's own colour closes the antialiasing seams.
            gc.stroke(face.path, with: .color(face.color), style: StrokeStyle(lineWidth: 0.035 * s, lineJoin: .round))
        }
    }
}

// MARK: - Matrix

enum Matrix {
    private static let cols = 7
    private static let rows = 5

    static func draw(_ gc: inout GraphicsContext, _ f: SpinFrame, _ sc: SpinScratch) {
        let t = f.t
        // A whole-point pitch (4pt in the 28x22 slot) keeps every LED on the
        // pixel grid, so the panel stays sharp at 1x.
        let pitch = max(1.0, floor(min(Double(f.size.width) / Double(cols), Double(f.size.height) / (Double(rows) + 0.5))))

        // Typed lines: a cursor writes the bottom row, then everything scrolls up.
        let cellsPerLine = 9.0
        let typed = t * 15.0
        let line = Int(floor(typed / cellsPerLine))
        let col = typed - Double(line) * cellsPerLine
        let scroll = M.smooth((col - 7.6) / 1.4)
        let cursorOn = M.fract(t * 2.2) < 0.6

        // Lines dim as they age. Every brightness below is eased by `scroll`
        // towards what the line will be once `line` advances, so nothing pops
        // at the moment the scroll completes.
        let aged = [0.62, 0.48, 0.38, 0.30, 0.30]
        func lineLength(_ q: Int) -> Int { 4 + Int(hash01(q, 17) * 3.99) }
        func textCell(_ q: Int, _ i: Int) -> Double {
            let length = lineLength(q)
            let age = line - q
            // The next line, scrolling in: only the cursor it will start with.
            if age < 0 { return i == 0 ? 1.0 : 0.0 }
            let gap = i > 0 && i < length - 1 && hash01(q, i + 31) < 0.20
            if age == 0 {
                let cursor = min(Int(col), length)
                if i == cursor {
                    let lit = cursorOn || col < Double(length) ? 1.0 : 0.25
                    return lit * (1.0 - scroll)
                }
                return i < cursor && !gap ? M.lerp(0.80, aged[0], scroll) : 0.0
            }
            guard i < length, !gap else { return 0.0 }
            let k = min(age - 1, 3)
            return M.lerp(aged[k], aged[k + 1], scroll)
        }

        for j in 0..<rows {
            for i in 0..<cols {
                let dx = Double(i) - Double(cols - 1) / 2.0
                let dy = Double(j) - Double(rows - 1) / 2.0
                let r = hypot(dx, dy)
                var b = 0.0

                if f.w[0] > 0.001 {
                    let ripple = pow(0.5 + 0.5 * cos(r * 1.55 - t * 2.4), 3.0)
                    b += ripple * (1.0 - 0.07 * r) * f.w[0]
                }
                if f.w[1] > 0.001 {
                    let theta = atan2(dy, dx)
                    let arm = pow(0.5 + 0.5 * cos(2.0 * theta + r * 0.95 - t * 3.6), 2.4)
                    b += (r < 0.5 ? 0.85 : arm) * f.w[1]
                }
                if f.w[2] > 0.001 {
                    let speed = 5.0 + 3.5 * hash01(i, 3)
                    // 9.5 rows per lap: the tail has left the panel before the head wraps.
                    let headRow = M.fract((t * speed + hash01(i, 7) * 9.5) / 9.5) * 9.5 - 2.0
                    let d = headRow - Double(j)
                    let drop = d >= 0 ? pow(max(0.0, 1.0 - d / 3.4), 1.6) : max(0.0, 1.0 + d * 2.0)
                    b += drop * f.w[2]
                }
                if f.w[3] > 0.001 {
                    let q = line - (rows - 1 - j)
                    b += M.lerp(textCell(q, i), textCell(q + 1, i), scroll) * f.w[3]
                }
                b = M.clamp01(b)

                let centre = CGPoint(x: f.cx + dx * pitch, y: f.cy + dy * pitch)
                let mix = M.clamp01(0.5 + dx / Double(cols) * 0.9 + dy / Double(rows) * 0.5)
                let rgb = f.rgb(mix, lit: 0.42 * b * b * b)
                if !f.isLight, b > 0.35 {
                    f.glow(&gc, centre, pitch * 0.95, rgb, 0.30 * (b - 0.35) / 0.65)
                }
                f.disc(&gc, centre, pitch * (0.17 + 0.25 * b), rgb.color(opacity: 0.15 + 0.85 * b))
            }
        }
    }
}

// MARK: - Pulse

enum Pulse {
    private static let count = 5

    static func draw(_ gc: inout GraphicsContext, _ f: SpinFrame, _ sc: SpinScratch) {
        let t = f.t
        let s = f.s
        let barW = 0.27 * s
        let fill = M.fract(t / 1.5) * 7.0
        let reset = 1.0 - M.smooth((fill - 5.8) / 1.0)

        for k in 0..<count {
            let kd = Double(k)
            let fromCentre = abs(kd - 2.0)
            let waiting = 0.135 + 0.16 * pow(max(0.0, sin(t * 2.6 - kd * 0.75)), 2.0)
            let envelope = [0.50, 0.78, 1.0, 0.78, 0.50][k]
            let thinking = 0.15 + 0.68 * envelope * (0.5 + 0.5 * sin(t * 4.0 - fromCentre * 1.15))
            let executing = 0.135 + (0.20 + 0.135 * kd) * M.smooth(fill - kd) * reset
            let responding = 0.20 + 0.58 * (0.5 + 0.5 * sin(t * 9.0 - kd * 1.25)) * (0.72 + 0.28 * sin(t * 2.3 + kd))
            let h = f.blend(waiting, thinking, executing, responding) * s

            let x = f.cx + (kd - 2.0) * 0.46 * s
            let rect = CGRect(x: x - barW / 2, y: f.cy - h, width: barW, height: 2 * h)
            let path = Path(roundedRect: rect, cornerRadius: barW / 2, style: .circular)
            let mix = kd / Double(count - 1)
            let energy = M.clamp01((h / s - 0.135) / 0.6)
            if !f.isLight {
                var halo = gc
                halo.addFilter(.blur(radius: 0.20 * s))
                halo.fill(path, with: .color(f.color(mix, alpha: 0.30 + 0.25 * energy)))
            }
            gc.fill(
                path,
                with: .linearGradient(
                    Gradient(colors: [f.color(mix, lit: 0.10 + 0.34 * energy), f.color(mix)]),
                    startPoint: CGPoint(x: x, y: rect.minY),
                    endPoint: CGPoint(x: x, y: rect.maxY)
                )
            )
        }
    }
}
