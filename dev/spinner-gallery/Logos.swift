import Foundation
import SwiftUI

private typealias M = SpinMath

// Provider logos as activity indicators. Each one is its real mark at rest and
// moves the mark's own parts per state: Claude's rays, OpenAI's six-fold knot,
// Google's colour bands. Claude and OpenAI are read from the app's bundled SVGs;
// Google is redrawn as one stroke, so its colours can run along it.
//
// Turns are integrated in `SpinScratch` and pulled back to upright whenever the
// state doesn't turn, so a logo always settles the right way up.

// MARK: - Shared motion

private enum LogoMotion {
    /// Progress rate of one eased step per unit time: moves for the first 45%, then holds.
    /// Integrates to 1 over the unit, so each unit advances exactly one step.
    static func stepRate(_ frac: Double) -> Double {
        let moving = 0.45
        guard frac < moving else { return 0 }
        let x = frac / moving
        return 6 * x * (1 - x) / moving
    }

    /// Moves `value` at `speed` while `pull` eases it onward to the next multiple of `grid`,
    /// no faster than `limit`. One only just past a multiple goes back to it instead of
    /// running all the way round.
    static func advance(
        _ value: inout Double, speed: Double, pull: Double, grid: Double, limit: Double, dt: Double
    ) {
        value += speed * dt
        let target = (value / grid - 0.08).rounded(.up) * grid
        value += min((target - value) * (1 - exp(-9 * pull * dt)), limit * pull * dt)
    }

    /// Turns `value` in steps of `detent` while executing, freely at `spin` while thinking,
    /// and back to a multiple of `rest` otherwise.
    static func turn(
        _ value: inout Double, _ f: SpinFrame, spin: Double, detent: Double, rest: Double, stepsPerSecond: Double
    ) {
        let rate = stepRate(M.fract(f.t * stepsPerSecond))
        value += f.w[2] * detent * rate * stepsPerSecond * f.dt
        if rate == 0 {
            // Between steps, take up whatever the frame timing left over.
            value += ((value / detent).rounded() * detent - value) * (1 - exp(-9 * f.w[2] * f.dt))
        }
        advance(
            &value, speed: f.w[1] * spin, pull: f.w[0] + f.w[3] + (spin == 0 ? f.w[1] : 0),
            grid: rest, limit: 9, dt: f.dt)
    }

    /// 1 at the start of each step, fading as it lands.
    static func stepPulse(_ f: SpinFrame, stepsPerSecond: Double) -> Double {
        exp(-M.fract(f.t * stepsPerSecond) * 5)
    }

    /// The logo's coordinates (origin at the centre, half its size = 1) placed in the slot.
    static func placement(_ f: SpinFrame, scale: Double, angle: Double = 0) -> CGAffineTransform {
        CGAffineTransform(translationX: f.cx, y: f.cy)
            .rotated(by: angle)
            .scaledBy(x: f.s * scale, y: f.s * scale)
    }
}

// MARK: - Claude

enum ClaudeLogoSpinner {
    static let colors = (RGB(r: 0.851, g: 0.467, b: 0.341), RGB(r: 0.96, g: 0.66, b: 0.52))

    /// The burst's outline as polar points around its hub, cut finely enough to bend.
    private static let outline: [(angle: Double, radius: Double)] = {
        let path = LogoArt.path("claude-code", center: CGPoint(x: 128, y: 128.5), half: 128)
        var points: [CGPoint] = []
        path.forEach { element in
            switch element {
            case let .move(to), let .line(to):
                if let from = points.last {
                    let pieces = max(1, Int((hypot(to.x - from.x, to.y - from.y) / 0.06).rounded(.up)))
                    for k in 1...pieces {
                        let u = Double(k) / Double(pieces)
                        points.append(CGPoint(x: from.x + (to.x - from.x) * u, y: from.y + (to.y - from.y) * u))
                    }
                } else {
                    points.append(to)
                }
            case let .curve(to, _, _), let .quadCurve(to, _):
                points.append(to)
            case .closeSubpath:
                break
            }
        }
        return points.map { (atan2($0.y, $0.x), hypot($0.x, $0.y)) }
    }()

    static func draw(_ gc: inout GraphicsContext, _ f: SpinFrame, _ sc: SpinScratch) {
        let t = f.t
        LogoMotion.turn(&sc.v[0], f, spin: 0, detent: .pi / 6, rest: M.tau, stepsPerSecond: 1.7)
        let kick = LogoMotion.stepPulse(f, stepsPerSecond: 1.7) * f.w[2]
        let breath = 0.5 + 0.5 * sin(t * 2.1)

        /// How far the burst reaches in one direction, 1 being the logo itself.
        func reach(_ a: Double) -> Double {
            // Two swells travelling round the burst.
            let think = -0.17 + 0.23 * sin(2 * a - t * 4.2)
            // Neighbouring rays out of step, like a voice meter wrapped in a circle.
            let respond = -0.17 + 0.15 * sin(5 * a + t * 7.3) + 0.12 * sin(3 * a - t * 9.1)
            return 1 + f.blend(-0.16 * (1 - breath), think, -0.13 * kick, respond)
        }

        var burst = Path()
        for (i, point) in outline.enumerated() {
            // The hub holds still and the tips move most.
            let bend = M.smooth((point.radius - 0.18) / 0.5)
            let r = point.radius * M.lerp(1, reach(point.angle), bend)
            let p = CGPoint(x: cos(point.angle) * r, y: sin(point.angle) * r)
            if i == 0 { burst.move(to: p) } else { burst.addLine(to: p) }
        }
        burst.closeSubpath()

        f.glow(&gc, f.pt(0, 0), f.s * 1.15, f.c1, f.blend(0.10 * breath, 0.16, 0.10 + 0.16 * kick, 0.22))
        let lit = f.blend(0, 0.08, 0.30 * kick, 0.10)
        gc.fill(
            burst.applying(LogoMotion.placement(f, scale: 0.94, angle: sc.v[0])),
            with: .radialGradient(
                Gradient(colors: [
                    f.color(f.blend(0, 0.7, 0.2, 0.9), lit: lit, alpha: f.blend(0.6 + 0.4 * breath, 1, 1, 1)),
                    f.color(0, lit: lit, alpha: f.blend(0.6 + 0.4 * breath, 1, 1, 1)),
                ]),
                center: f.pt(0, 0), startRadius: 0, endRadius: f.s * 0.85))
    }
}

// MARK: - OpenAI

enum OpenAILogoSpinner {
    static func colors(isLight: Bool) -> (RGB, RGB) {
        isLight
            ? (RGB(r: 0.10, g: 0.10, b: 0.11), RGB(r: 0.06, g: 0.50, b: 0.40))
            : (RGB(r: 0.94, g: 0.95, b: 0.96), RGB(r: 0.40, g: 0.90, b: 0.74))
    }

    private static let knot = LogoArt.path("openai", center: CGPoint(x: 305.5, y: 305.5), half: 205.5)

    static func draw(_ gc: inout GraphicsContext, _ f: SpinFrame, _ sc: SpinScratch) {
        let t = f.t
        // The knot looks the same every sixth of a turn, so that is all it needs to settle.
        LogoMotion.turn(&sc.v[0], f, spin: 0, detent: .pi / 3, rest: .pi / 3, stepsPerSecond: 1.25)
        let kick = LogoMotion.stepPulse(f, stepsPerSecond: 1.25) * f.w[2]
        let breath = 0.5 + 0.5 * sin(t * 2.1)

        let scale = 0.94 * (1 + f.blend(-0.09 * (1 - breath), -0.02, -0.12 * kick, 0))
        let shape = knot.applying(LogoMotion.placement(f, scale: scale, angle: sc.v[0]))
        let centre = f.pt(0, 0)
        let base = f.blend(0.50 + 0.45 * breath, 0.30, 0.95, 0.30)
        gc.fill(shape, with: .color(f.color(0.6 * kick, alpha: base)), style: FillStyle(eoFill: true))

        // Light that only shows where it falls on the strands.
        var lit = gc
        lit.clip(to: shape, style: FillStyle(eoFill: true))
        let room = Path(f.bounds)
        if f.w[1] > 0.004 {
            // Two comets chasing each other round the knot, brightest at the head.
            let tail = f.color(1, alpha: 0)
            let stops: [Gradient.Stop] = [0.0, 0.5].flatMap { start in
                [
                    Gradient.Stop(color: tail, location: start + 0.04),
                    Gradient.Stop(color: f.color(0.75, alpha: 0.75 * f.w[1]), location: start + 0.34),
                    Gradient.Stop(color: f.color(0, alpha: f.w[1]), location: start + 0.46),
                    Gradient.Stop(color: tail, location: start + 0.5),
                ]
            }
            // Wrapped: a gradient angle as large as the live clock is too coarse to move.
            let angle = M.fract(t * 3.6 / M.tau) * M.tau
            lit.fill(
                room, with: .conicGradient(Gradient(stops: stops), center: centre, angle: .radians(angle)))
        }
        if f.w[3] > 0.004 {
            // Rings of light leaving the middle, one always on its way out.
            for k in 0..<2 {
                let u = M.fract(t * 0.95 + Double(k) * 0.5)
                let front = 0.12 + 1.05 * u
                let alpha = f.w[3] * M.smooth(u * 5) * (1 - 0.25 * u)
                let clear = f.color(0.5, alpha: 0)
                lit.fill(
                    room,
                    with: .radialGradient(
                        Gradient(stops: [
                            .init(color: clear, location: 0),
                            .init(color: f.color(0.5 * u, alpha: alpha), location: 0.55),
                            .init(color: clear, location: 1),
                        ]),
                        center: centre, startRadius: f.s * max(0, front - 0.24), endRadius: f.s * (front + 0.18)))
            }
        }
    }
}

// MARK: - Google

enum GoogleLogoSpinner {
    static let colors = (blue, red)

    private static let blue = RGB(r: 0.259, g: 0.522, b: 0.957)
    private static let green = RGB(r: 0.204, g: 0.659, b: 0.325)
    private static let yellow = RGB(r: 0.984, g: 0.737, b: 0.020)
    private static let red = RGB(r: 0.918, g: 0.263, b: 0.208)
    private static let bands = [blue, green, yellow, red]

    private static let radius = 0.80
    private static let thickness = 0.40
    /// The crossbar's length, from the centre to the outer edge, as degrees of the ring:
    /// it is the start of the same stroke.
    private static let bar = 71.6
    /// Where each band of the G begins, clockwise from the crossbar, and where red ends.
    private static let logoEdges = [-bar, 49, 153, 207, 311]

    static func draw(_ gc: inout GraphicsContext, _ f: SpinFrame, _ sc: SpinScratch) {
        let t = f.t
        LogoMotion.turn(&sc.v[0], f, spin: 5.2, detent: .pi / 2, rest: M.tau, stepsPerSecond: 1.6)
        // How far the colours have run along the stroke, in whole trips.
        LogoMotion.advance(
            &sc.v[1], speed: 0.85 * f.w[3], pull: 1 - f.w[3], grid: 1, limit: 1.5, dt: f.dt)
        let kick = LogoMotion.stepPulse(f, stepsPerSecond: 1.6) * f.w[2]

        // `open` turns the G into a ring of four arcs: the crossbar slides out and the
        // mouth closes up.
        let open = M.smooth(f.w[1] + f.w[2])
        let start = -bar * (1 - open)
        let end = M.lerp(311, 360, open)
        let length = end - start
        let flow = M.fract(sc.v[1]) * length
        // The gaps breathe while thinking and snap wide on each step while executing.
        let gap = open * (15 + f.w[1] * 16 * sin(t * 4.4) + 24 * kick)
        let attention = attentionAmount(f)

        gc.translateBy(x: f.cx, y: f.cy)
        gc.rotate(by: .radians(sc.v[0]))
        gc.scaleBy(x: f.s * 0.88, y: f.s * 0.88)

        // The crossbar goes over the ring, so a colour crossing their corner has a straight edge.
        var ring: [(Path, Color, StrokeStyle, Double)] = []
        var crossbar = ring
        for k in 0..<4 {
            let from = M.lerp(logoEdges[k], Double(k) * 90, open) + gap / 2
            let to = M.lerp(logoEdges[k + 1], Double(k + 1) * 90, open) - gap / 2
            // Colours light up one after another while waiting.
            let turn = 0.5 + 0.5 * cos(t * 2.6 - Double(k) * M.tau / 4)
            let alpha = 1 - f.w[0] * 0.62 * (1 - M.smooth(turn))
            let hue = bands[k].mixed(with: f.c1, t: attention)
            let stroke = StrokeStyle(
                lineWidth: thickness * (1 + f.blend(0.10 * (turn - 0.5), 0, 0.12 * kick, 0)), lineCap: .butt)

            // A band pushed past the end of the stroke comes back in at its start.
            for shift in [flow, flow - length] {
                let a = max(from + shift, start)
                let b = min(to + shift, end)
                guard b - a > 0.05 else { continue }
                // Below zero is the crossbar, then the ring runs clockwise from three o'clock.
                if b > 0 {
                    let arc = Path { path in
                        path.addArc(
                            center: .zero, radius: radius, startAngle: .degrees(max(a, 0)),
                            endAngle: .degrees(b), clockwise: false)
                    }
                    ring.append((arc, hue.color(), stroke, alpha))
                }
                if a < 0 {
                    // Just short of the outer edge, where the ring curves away from its corner.
                    let line = Path { path in
                        path.move(to: CGPoint(x: 0.98 * (1 + a / bar), y: 0))
                        path.addLine(to: CGPoint(x: 0.98 * (1 + min(b, 0) / bar), y: 0))
                    }
                    crossbar.append((line, hue.color(), stroke, alpha))
                }
            }
        }
        for (path, color, stroke, alpha) in ring + crossbar {
            // Replace what is underneath, so a dimmed blue isn't darker where its pieces overlap.
            var hole = gc
            hole.blendMode = .destinationOut
            hole.stroke(path, with: .color(.black), style: stroke)
            gc.stroke(path, with: .color(color.opacity(alpha)), style: stroke)
        }
    }

    /// How far the engine has shifted `c1` from Google's blue to the retry amber. The app's
    /// `SpinFrame` only carries the mixed colours, which is enough for every other design;
    /// shipping this one should pass the weight in instead.
    private static func attentionAmount(_ f: SpinFrame) -> Double {
        let amber = ActivityState.attentionColors(isLight: f.isLight).primary
        return M.clamp01((f.c1.r - blue.r) / (amber.r - blue.r))
    }
}

// MARK: - Artwork

/// Reads the single path of a bundled provider SVG. Covers the commands those files use,
/// not SVG in general.
enum LogoArt {
    private static let folder = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("../../app/macos/App/Assets.xcassets/Providers")

    /// The logo's outline, moved and scaled so `center` is the origin and `half` is 1.
    static func path(_ name: String, center: CGPoint, half: Double) -> Path {
        let file = folder.appendingPathComponent("\(name).imageset/\(name).svg")
        guard let svg = try? String(contentsOf: file, encoding: .utf8),
              let open = svg.range(of: " d=\""),
              let close = svg.range(of: "\"", range: open.upperBound..<svg.endIndex)
        else { fail("cannot read \(file.path)") }
        return parse(String(svg[open.upperBound..<close.lowerBound])).applying(
            CGAffineTransform(scaleX: 1 / half, y: 1 / half).translatedBy(x: -center.x, y: -center.y))
    }

    private static func parse(_ data: String) -> Path {
        let token = try! NSRegularExpression(pattern: "[A-Za-z]|-?(?:\\d+\\.?\\d*|\\.\\d+)(?:e-?\\d+)?")
        let tokens = token.matches(in: data, range: NSRange(data.startIndex..., in: data))
            .map { String(data[Range($0.range, in: data)!]) }
        var path = Path()
        var at = CGPoint.zero
        var first = CGPoint.zero
        var command = ""
        var i = 0

        func number() -> Double {
            guard i < tokens.count, let value = Double(tokens[i]) else { fail("bad number in \(command) path data") }
            i += 1
            return value
        }
        func point(_ relative: Bool) -> CGPoint {
            let x = number()
            let y = number()
            return relative ? CGPoint(x: at.x + x, y: at.y + y) : CGPoint(x: x, y: y)
        }

        while i < tokens.count {
            if Double(tokens[i]) == nil {
                command = tokens[i]
                i += 1
            }
            let relative = command == command.lowercased()
            switch command.lowercased() {
            case "m":
                at = point(relative)
                first = at
                path.move(to: at)
                command = relative ? "l" : "L"
            case "l":
                at = point(relative)
                path.addLine(to: at)
            case "h":
                at.x = number() + (relative ? at.x : 0)
                path.addLine(to: at)
            case "v":
                at.y = number() + (relative ? at.y : 0)
                path.addLine(to: at)
            case "c":
                let c1 = point(relative)
                let c2 = point(relative)
                at = point(relative)
                path.addCurve(to: at, control1: c1, control2: c2)
            case "z":
                path.closeSubpath()
                at = first
            default:
                fail("unsupported path command \(command)")
            }
        }
        return path
    }
}
