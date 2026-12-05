import SwiftUI

// Seven candidate activity indicators. Each is one continuous system that
// reshapes itself between waiting, thinking, executing and responding rather
// than swapping icons, so a state change reads as a transformation.

let spinnerOptions: [SpinnerOption] = [
    SpinnerOption(
        id: "shipped",
        name: "Adaptive 3D (shipped)",
        blurb: "Today's default, for comparison: ten glossy beads.",
        forms: ["halo", "gyro", "octahedron", "helix"],
        kind: .shipped
    ),
    SpinnerOption(
        id: "filament",
        name: "Filament",
        blurb: "One glowing thread and a comet riding it, re-tied into a new shape per state.",
        forms: ["wobbling ring", "trefoil knot", "ticking square", "twisting wave"],
        kind: .custom(Filament.draw)
    ),
    SpinnerOption(
        id: "mercury",
        name: "Mercury",
        blurb: "Liquid metal: droplets that pool, split and re-merge.",
        forms: ["one drop", "orbiting drops", "chase ring", "stream"],
        kind: .custom(Mercury.draw)
    ),
    SpinnerOption(
        id: "gem",
        name: "Gem",
        blurb: "A lit, faceted solid that re-cuts itself. Every state is a different silhouette.",
        forms: ["pearl", "diamond", "ticking cube", "spark"],
        kind: .custom(Gem.draw)
    ),
    SpinnerOption(
        id: "matrix",
        name: "Matrix",
        blurb: "A 7x5 LED panel on the pixel grid. Very terminal.",
        forms: ["sonar ripple", "spiral", "code rain", "typed lines"],
        kind: .custom(Matrix.draw)
    ),
    SpinnerOption(
        id: "nebula",
        name: "Nebula",
        blurb: "A glass orb with colour swirling inside, like an assistant orb.",
        forms: ["orb + ping", "plasma blob", "spinner ring", "wave pill"],
        kind: .custom(Nebula.draw)
    ),
    SpinnerOption(
        id: "glyphs",
        name: "Glyphs",
        blurb: "Three pen strokes that redraw themselves into an icon you can read.",
        forms: ["typing dots", "asterisk", ">_ prompt", "written lines"],
        kind: .custom(Glyphs.draw)
    ),
    SpinnerOption(
        id: "pulse",
        name: "Pulse",
        blurb: "Five capsules, voice-mode style. The quietest of the set.",
        forms: ["rolling dots", "breathing", "staircase", "fast wave"],
        kind: .custom(Pulse.draw)
    ),
]

// MARK: - Filament

enum Filament {
    private static let count = 96

    static func draw(_ gc: inout GraphicsContext, _ f: SpinFrame, _ sc: SpinScratch) {
        sc.v[0] += f.dt * f.blend(1.1, 2.6, 5.4, 3.4)  // comet head, radians of curve per second
        sc.v[1] += f.dt * f.blend(0.0, 0.8, 0.0, 0.0)  // knot spin
        let head = sc.v[0]
        let spin = sc.v[1]
        let t = f.t
        let s = f.s

        let ringR = 0.60 + 0.045 * sin(t * tau / 2.8)
        let psi = t * 1.1
        let tilt = 0.62
        // The square turns a quarter and rests. Only the eased part of the turn
        // is applied: a square looks the same every 90 degrees, and this keeps
        // each point of the thread near the same screen angle in every state, so
        // a morph never folds the curve through its own centre.
        let turn = smooth(fract(t / 0.9) / 0.55) * (.pi / 2)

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
            let r = 0.60 / pow(pow(abs(c), 5.0) + pow(abs(sn), 5.0), 0.2)
            return V3(x: r * cos(u), y: r * sin(u), z: 0)
        }

        func wave(_ u: Double) -> V3 {
            // Out along one strand and back along its mirror image, running the
            // same way round as the ring so the two blend without cancelling.
            let top = u < .pi
            let frac = top ? u / .pi : 1.0 - (u - .pi) / .pi
            let env = pow(max(0.0, sin(.pi * frac)), 0.7)
            let ph = frac * tau * 1.5 + t * 6.5
            let sign = top ? 1.0 : -1.0
            return V3(x: 1.06 - 2.12 * frac, y: sign * env * 0.58 * sin(ph), z: sign * env * cos(ph))
        }

        var pts = [V3](repeating: .zero, count: count)
        for i in 0..<count {
            let u = Double(i) / Double(count) * tau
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
        func dimmed(_ rgb: RGB, _ brightness: Double) -> RGB {
            let k = clamp01(brightness)
            return f.isLight
                ? rgb.mixed(with: RGB(r: 1, g: 1, b: 1), t: (1.0 - k) * 0.72)
                : RGB(r: rgb.r * k, g: rgb.g * k, b: rgb.b * k)
        }

        var segs: [Seg] = []
        segs.reserveCapacity(count)
        let base = 0.150 * s
        for i in 0..<count {
            let u = (Double(i) + 0.5) / Double(count) * tau
            let z = 0.5 * (pts[i].z + pts[(i + 1) % count].z)
            let depth = 0.5 + 0.5 * max(-1.0, min(1.0, z))
            let behind = (head - u).truncatingRemainder(dividingBy: tau)
            let tail = exp(-(behind < 0 ? behind + tau : behind) / 1.5)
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
        let hu = fract(head / tau) * Double(count)
        let hi = Int(hu) % count
        let hf = hu - floor(hu)
        let pa = pts[hi]
        let pb = pts[(hi + 1) % count]
        let hp = V3(x: lerp(pa.x, pb.x, hf), y: lerp(pa.y, pb.y, hf), z: lerp(pa.z, pb.z, hf))
        let depth = 0.5 + 0.5 * max(-1.0, min(1.0, hp.z))
        let centre = project(hp)
        let headRGB = f.rgb(0.5 - 0.5 * cos(hu / Double(count) * tau + t * 0.6), lit: 0.72)
        if !f.isLight {
            f.glow(&gc, centre, 0.34 * s, headRGB, 0.42 * (0.5 + 0.5 * depth))
        }
        f.disc(&gc, centre, (0.105 + 0.045 * depth) * s, dimmed(headRGB, 0.70 + 0.30 * depth).color())
    }
}

// MARK: - Mercury

enum Mercury {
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
            add(0, 0, 0, 0.45 + 0.045 * sin(t * tau / 2.8), f.w[0])
            for k in 1..<count {
                let a = t * 0.8 + Double(k) * tau / 6.0
                let rad = 0.30 + 0.07 * sin(t * 1.7 + Double(k) * 1.9)
                add(k, rad * cos(a), rad * sin(a), 0.22, f.w[0])
            }
        }
        if f.w[1] > 0.001 {
            // Two trios orbiting against each other, fusing whenever they cross.
            add(0, 0, 0, 0.25 + 0.06 * sin(t * 3.0), f.w[1])
            let orbit = 0.60 + 0.07 * sin(t * 2.1)
            for k in 1..<count {
                let trio = Double((k - 1) / 2) * tau / 3.0
                let a = k % 2 == 1 ? t * 1.5 + trio : -t * 1.5 + trio + tau / 6.0
                add(k, orbit * cos(a), orbit * sin(a), 0.215, f.w[1])
            }
        }
        if f.w[2] > 0.001 {
            // Six beads on a ring and a fat runner that swallows each as it passes.
            let a0 = t * 5.2
            add(0, 0.64 * cos(a0), 0.64 * sin(a0), 0.27, f.w[2])
            for k in 1..<count {
                let a = -t * 0.35 + Double(k) * tau / 6.0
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
                let frac = fract(t * 0.50 + lead[k])
                let swell = pow(max(0.0, sin(.pi * frac)), 0.55)
                let x = -1.20 + 2.40 * frac
                let y = 0.24 * sin(frac * tau * 1.25 + t * 1.6)
                blobs[k].r += (k % 2 == 1 ? 0.27 : 0.18) * swell * f.w[3]
                guard rest > 0.001 else {
                    blobs[k].x = x
                    blobs[k].y = y
                    continue
                }
                // A droplet wraps from the right edge to the left at zero size.
                // Mid-morph the other states still give it size, so near the
                // wrap its position is handed back to them rather than jumping.
                let pull = f.w[3] * smooth(min(frac, 1.0 - frac) / 0.12)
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
        let bounds = CGRect(origin: .zero, size: f.size)

        if !f.isLight {
            var halo = gc
            halo.addFilter(.blur(radius: 0.34 * s))
            halo.fill(shape, with: .color(f.color(0.5, alpha: 0.34)))
        }

        gc.drawLayer { layer in
            // Blur then threshold fuses nearby circles into one liquid body
            // (filters run last-added first); the hairline blur on top restores
            // the antialiasing the threshold removes.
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
        let beat = fract(t / 0.8)
        let tick = beat < 0.5 ? 2.0 * (1.0 - cos(4.0 * .pi * beat)) : 0.0
        // One shared orientation, integrated, with only the spin rate depending
        // on the state. Blending four separately rotated solids would squash the
        // shape flat half-way through a morph.
        sc.v[0] += f.dt * f.blend(0.7, 1.5, (.pi / 2) / 0.8 * tick, 1.3)
        let yaw = sc.v[0]
        let pitch = f.blend(0.45, 0.42 + 0.30 * sin(t * 0.9), 0.52, 0.38)
        let roll = f.blend(0.0, 0.25 * sin(t * 0.6), 0.0, 0.40 * sin(t * 0.8))

        let pearl = 0.70 * (1.0 + 0.045 * sin(t * tau / 2.8))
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
            let base = f.c2.mixed(with: f.c1, t: smooth(lam * 1.2))
            let k = f.isLight ? 0.70 + 0.30 * lam : 0.46 + 0.54 * lam
            let white = RGB(r: 1, g: 1, b: 1)
            let shaded = RGB(r: base.r * k, g: base.g * k, b: base.b * k)
                .mixed(with: white, t: clamp01(0.42 * spec + 0.14 * lam * lam))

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
        let scroll = smooth((col - 7.6) / 1.4)
        let cursorOn = fract(t * 2.2) < 0.6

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
                return i < cursor && !gap ? lerp(0.80, aged[0], scroll) : 0.0
            }
            guard i < length, !gap else { return 0.0 }
            let k = min(age - 1, 3)
            return lerp(aged[k], aged[k + 1], scroll)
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
                    let headRow = fract((t * speed + hash01(i, 7) * 9.5) / 9.5) * 9.5 - 2.0
                    let d = headRow - Double(j)
                    let drop = d >= 0 ? pow(max(0.0, 1.0 - d / 3.4), 1.6) : max(0.0, 1.0 + d * 2.0)
                    b += drop * f.w[2]
                }
                if f.w[3] > 0.001 {
                    let q = line - (rows - 1 - j)
                    b += lerp(textCell(q, i), textCell(q + 1, i), scroll) * f.w[3]
                }
                b = clamp01(b)

                let centre = CGPoint(x: f.cx + dx * pitch, y: f.cy + dy * pitch)
                let mix = clamp01(0.5 + dx / Double(cols) * 0.9 + dy / Double(rows) * 0.5)
                let rgb = f.rgb(mix, lit: 0.42 * b * b * b)
                if !f.isLight, b > 0.35 {
                    f.glow(&gc, centre, pitch * 0.95, rgb, 0.30 * (b - 0.35) / 0.65)
                }
                f.disc(&gc, centre, pitch * (0.17 + 0.25 * b), rgb.color(opacity: 0.15 + 0.85 * b))
            }
        }
    }
}

// MARK: - Nebula

enum Nebula {
    static func draw(_ gc: inout GraphicsContext, _ f: SpinFrame, _ sc: SpinScratch) {
        sc.v[0] += f.dt * f.blend(0.7, 3.0, 1.8, 1.3)  // swirl
        sc.v[1] += f.dt * f.blend(0.0, 0.0, 6.4, 0.0)  // spinner ring
        let swirl = sc.v[0]
        let t = f.t
        let s = f.s

        let breath = 0.5 + 0.5 * sin(t * tau / 2.8)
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
            let a = Double(k) / Double(outlineSteps) * tau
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

        // Waiting: a sonar ping leaves the orb.
        if f.w[0] > 0.01 {
            let fr = fract(t / 2.2)
            let r = (0.58 + 0.40 * fr) * s
            let ring = Path(ellipseIn: CGRect(x: f.cx - r, y: f.cy - r, width: 2 * r, height: 2 * r))
            gc.stroke(
                ring,
                with: .color(f.color(0.15, alpha: 0.62 * f.w[0] * smooth(fr / 0.15) * pow(1.0 - fr, 1.4))),
                lineWidth: 0.075 * s
            )
        }

        // Executing: a comet-tailed ring races around the core.
        if f.w[2] > 0.01 {
            let steps = 40
            let sweep = 1.55 * Double.pi
            let ringR = 0.78
            let headAngle = sc.v[1]
            // One stroke shaded by a conic gradient that fades back from the
            // head, so the tail is seamless at any opacity.
            var arc = Path()
            for k in 0...steps {
                let a = headAngle - sweep * (1.0 - Double(k) / Double(steps))
                let p = f.pt(ringR * cos(a), ringR * sin(a))
                if k == 0 { arc.move(to: p) } else { arc.addLine(to: p) }
            }
            let fadeStart = 1.0 - sweep / tau
            gc.stroke(
                arc,
                with: .conicGradient(
                    Gradient(stops: [
                        .init(color: f.color(1.0, alpha: 0), location: 0),
                        .init(color: f.color(1.0, alpha: 0), location: fadeStart),
                        .init(color: f.color(0.5, alpha: 0.45 * f.w[2]), location: fadeStart + 0.6 * (1.0 - fadeStart)),
                        .init(color: f.color(0.0, lit: 0.25, alpha: f.w[2]), location: 1),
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
                f.color(0.0, lit: 0.45, alpha: f.w[2])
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

            // Three soft colour lobes churning inside the glass.
            var lobes = layer
            lobes.addFilter(.blur(radius: 0.16 * s))
            // Mixed towards white by hand: `lit` darkens in light mode, and the
            // inside of the glass should glow in both.
            let white = RGB(r: 1, g: 1, b: 1)
            let deep = f.c2.mixed(with: RGB(r: 0.10, g: 0.06, b: 0.30), t: f.isLight ? 0.15 : 0.42)
            let tints: [RGB] = [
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
                let run = fract(swirl * 0.42 + Double(k) / 3.0)
                lobe(sx, sy, 1.0 - f.w[3])
                lobe(hw * 1.25 * (2.0 * run - 1.0), sy * 0.6, f.w[3] * smooth(min(run, 1.0 - run) / 0.15))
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

// MARK: - Glyphs

enum Glyphs {
    private static let strokes = 3
    private static let points = 5

    static func draw(_ gc: inout GraphicsContext, _ f: SpinFrame, _ sc: SpinScratch) {
        sc.v[0] += f.dt * f.blend(0.0, 1.7, 0.0, 0.0)  // asterisk rotation
        let t = f.t
        let s = f.s

        var pts = [[CGPoint]](
            repeating: [CGPoint](repeating: .zero, count: points),
            count: strokes
        )
        var alpha = [Double](repeating: 0, count: strokes)

        func add(_ k: Int, _ shape: [(Double, Double)], _ a: Double, _ w: Double) {
            for i in 0..<points {
                pts[k][i].x += shape[i].0 * w
                pts[k][i].y += shape[i].1 * w
            }
            alpha[k] += a * w
        }
        func line(_ ax: Double, _ ay: Double, _ bx: Double, _ by: Double) -> [(Double, Double)] {
            (0..<points).map { i in
                let fr = Double(i) / Double(points - 1)
                return (lerp(ax, bx, fr), lerp(ay, by, fr))
            }
        }

        if f.w[0] > 0.001 {
            // Typing dots: each stroke shrinks to a point and hops in turn.
            for k in 0..<strokes {
                let hop = pow(max(0.0, sin(t * tau / 1.25 - Double(k) * 0.95)), 1.6)
                let x = (Double(k) - 1.0) * 0.64
                add(k, line(x - 0.004, 0.14 - 0.44 * hop, x + 0.004, 0.14 - 0.44 * hop), 0.64 + 0.36 * hop, f.w[0])
            }
        }
        if f.w[1] > 0.001 {
            // A six-armed asterisk, turning, its arms breathing out of step.
            for k in 0..<strokes {
                let a = sc.v[0] + Double(k) * .pi / 3.0
                let len = 0.70 * (0.84 + 0.16 * sin(t * 3.4 + Double(k) * tau / 3.0))
                add(k, line(-len * cos(a), -len * sin(a), len * cos(a), len * sin(a)), 1.0, f.w[1])
            }
        }
        if f.w[2] > 0.001 {
            // A shell prompt: the chevron nudges forward, the cursor blinks.
            let nudge = 0.10 * pow(max(0.0, sin(t * tau / 0.9)), 2.0)
            let blink = fract(t / 0.9) < 0.55 ? 1.0 : 0.22
            let chevron: [(Double, Double)] = [
                (-0.86 + nudge, -0.50), (-0.58 + nudge, -0.25), (-0.30 + nudge, 0.0),
                (-0.58 + nudge, 0.25), (-0.86 + nudge, 0.50),
            ]
            add(0, chevron, 1.0, f.w[2])
            // The prompt needs two strokes; the third hides under the cursor.
            add(1, line(0.08, 0.50, 0.92, 0.50), blink, f.w[2])
            add(2, line(0.08, 0.50, 0.92, 0.50), 0.0, f.w[2])
        }
        if f.w[3] > 0.001 {
            // Three lines of text written out one after another, then wiped.
            let cycle = fract(t / 1.9)
            let wipe = smooth((cycle - 0.84) / 0.16)
            let lengths = [1.70, 1.70, 1.05]
            for k in 0..<strokes {
                let grow = smooth(cycle * 3.7 - Double(k) * 1.05)
                let y = (Double(k) - 1.0) * 0.50
                let end = -0.85 + lengths[k] * grow
                let start = lerp(-0.85, end, wipe)
                add(k, line(start, y, end, y), clamp01((end - start) / 0.12), f.w[3])
            }
        }

        let width = f.blend(0.34, 0.20, 0.20, 0.20) * s
        for k in 0..<strokes {
            var path = Path()
            path.move(to: f.pt(Double(pts[k][0].x), Double(pts[k][0].y)))
            for i in 1..<points {
                path.addLine(to: f.pt(Double(pts[k][i].x), Double(pts[k][i].y)))
            }
            let a = clamp01(alpha[k])
            let mix = Double(k) / Double(strokes - 1)
            if !f.isLight {
                var halo = gc
                halo.addFilter(.blur(radius: 0.16 * s))
                halo.stroke(
                    path,
                    with: .color(f.color(mix, alpha: 0.50 * a)),
                    style: StrokeStyle(lineWidth: width * 1.15, lineCap: .round, lineJoin: .round)
                )
            }
            gc.stroke(
                path,
                with: .color(f.color(mix, lit: 0.12, alpha: a)),
                style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round)
            )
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
        let fill = fract(t / 1.5) * 7.0
        let reset = 1.0 - smooth((fill - 5.8) / 1.0)

        for k in 0..<count {
            let kd = Double(k)
            let fromCentre = abs(kd - 2.0)
            let waiting = 0.135 + 0.16 * pow(max(0.0, sin(t * 2.6 - kd * 0.75)), 2.0)
            let envelope = [0.50, 0.78, 1.0, 0.78, 0.50][k]
            let thinking = 0.15 + 0.68 * envelope * (0.5 + 0.5 * sin(t * 4.0 - fromCentre * 1.15))
            let executing = 0.135 + (0.20 + 0.135 * kd) * smooth(fill - kd) * reset
            let responding = 0.20 + 0.58 * (0.5 + 0.5 * sin(t * 9.0 - kd * 1.25)) * (0.72 + 0.28 * sin(t * 2.3 + kd))
            let h = f.blend(waiting, thinking, executing, responding) * s

            let x = f.cx + (kd - 2.0) * 0.46 * s
            let rect = CGRect(x: x - barW / 2, y: f.cy - h, width: barW, height: 2 * h)
            let path = Path(roundedRect: rect, cornerRadius: barW / 2, style: .circular)
            let mix = kd / Double(count - 1)
            let energy = clamp01((h / s - 0.135) / 0.6)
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
