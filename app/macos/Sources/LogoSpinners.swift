import SwiftUI

private typealias M = SpinMath

extension ProviderLogo {
    /// How the logo moves while its model works.
    var spin: SpinDraw {
        switch self {
        case .claude: ClaudeLogoSpinner.draw
        case .openai: OpenAILogoSpinner.draw
        case .google: GoogleLogoSpinner.draw
        case .antigravity: LogoPulse.draw(assetName, hasOwnColors: true)
        case .anthropic, .grok, .ollama, .openrouter: LogoPulse.draw(assetName, hasOwnColors: false)
        }
    }

    /// The colours `spin` draws with. A logo that brings its own only needs them for retries.
    func spinColors(isLight: Bool) -> (GyroSpinner.RGB, GyroSpinner.RGB) {
        switch self {
        case .claude: ClaudeLogoSpinner.colors
        case .google: GoogleLogoSpinner.colors
        default: OpenAILogoSpinner.colors(isLight: isLight)
        }
    }
}

// Provider logos as activity indicators, for the model pill's icon. Each one is its
// real mark at rest and moves the mark's own parts per state: Claude's rays, OpenAI's
// six-fold knot, Google's colour bands. Any other logo pulses as a whole.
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
    static let colors = (GyroSpinner.RGB(r: 0.851, g: 0.467, b: 0.341), GyroSpinner.RGB(r: 0.96, g: 0.66, b: 0.52))

    /// The burst's outline as polar points around its hub, cut finely enough to bend.
    private static let outline: [(angle: Double, radius: Double)] = {
        let path = LogoArt.path(LogoArt.claude, center: CGPoint(x: 128, y: 128.5), half: 128)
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
            burst.applying(LogoMotion.placement(f, scale: 1, angle: sc.v[0])),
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
    static func colors(isLight: Bool) -> (GyroSpinner.RGB, GyroSpinner.RGB) {
        isLight
            ? (GyroSpinner.RGB(r: 0.10, g: 0.10, b: 0.11), GyroSpinner.RGB(r: 0.06, g: 0.50, b: 0.40))
            : (GyroSpinner.RGB(r: 0.94, g: 0.95, b: 0.96), GyroSpinner.RGB(r: 0.40, g: 0.90, b: 0.74))
    }

    private static let knot = LogoArt.path(LogoArt.openAI, center: CGPoint(x: 305.5, y: 305.5), half: 205.5)

    static func draw(_ gc: inout GraphicsContext, _ f: SpinFrame, _ sc: SpinScratch) {
        let t = f.t
        // The knot looks the same every sixth of a turn, so that is all it needs to settle.
        LogoMotion.turn(&sc.v[0], f, spin: 0, detent: .pi / 3, rest: .pi / 3, stepsPerSecond: 1.25)
        let kick = LogoMotion.stepPulse(f, stepsPerSecond: 1.25) * f.w[2]
        let breath = 0.5 + 0.5 * sin(t * 2.1)

        let scale = 1 + f.blend(-0.09 * (1 - breath), -0.02, -0.12 * kick, 0)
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

    private static let blue = GyroSpinner.RGB(r: 0.259, g: 0.522, b: 0.957)
    private static let green = GyroSpinner.RGB(r: 0.204, g: 0.659, b: 0.325)
    private static let yellow = GyroSpinner.RGB(r: 0.984, g: 0.737, b: 0.020)
    private static let red = GyroSpinner.RGB(r: 0.918, g: 0.263, b: 0.208)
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

        gc.translateBy(x: f.cx, y: f.cy)
        gc.rotate(by: .radians(sc.v[0]))
        // The mark leaves this much of its artwork empty around it.
        let mark = 11.0 / 12
        gc.scaleBy(x: f.s * mark, y: f.s * mark)

        // The crossbar goes over the ring, so a colour crossing their corner has a straight edge.
        var ring: [(Path, Color, StrokeStyle, Double)] = []
        var crossbar = ring
        for k in 0..<4 {
            let from = M.lerp(logoEdges[k], Double(k) * 90, open) + gap / 2
            let to = M.lerp(logoEdges[k + 1], Double(k + 1) * 90, open) - gap / 2
            // Colours light up one after another while waiting.
            let turn = 0.5 + 0.5 * cos(t * 2.6 - Double(k) * M.tau / 4)
            let alpha = 1 - f.w[0] * 0.62 * (1 - M.smooth(turn))
            let hue = bands[k].mixed(with: f.c1, t: f.attention)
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
}

// MARK: - Any other logo

enum LogoPulse {
    /// Fades and swells the bundled image `asset`, deeper while there is something to show
    /// than while waiting. One without colours of its own takes the frame's; one with them
    /// is only tinted for attention.
    static func draw(_ asset: String, hasOwnColors: Bool) -> SpinDraw {
        let image = Image(asset)
        return { gc, f, _ in
            let rest = 0.5 - 0.5 * sin(f.t * 3)
            let logo = gc.resolve(image)
            var tinted = logo
            tinted.shading = .color(f.color(0))
            gc.opacity = 1 - f.blend(0.40, 0.60, 0.60, 0.60) * rest
            // Artwork needn't be square: fit it as the still logo does.
            let fit = min(f.size.width / logo.size.width, f.size.height / logo.size.height)
            let scale = fit * (1 - f.blend(0.05, 0.12, 0.12, 0.12) * rest)
            let size = CGSize(width: logo.size.width * scale, height: logo.size.height * scale)
            let rect = CGRect(
                x: f.cx - size.width / 2, y: f.cy - size.height / 2, width: size.width, height: size.height)
            guard hasOwnColors else { return gc.draw(tinted, in: rect) }
            // A true crossfade: laid over the picture, the tint would let its colours through.
            gc.drawLayer { layer in
                layer.opacity = 1 - f.attention
                layer.draw(logo, in: rect)
                layer.opacity = f.attention
                layer.blendMode = .plusLighter
                layer.draw(tinted, in: rect)
            }
        }
    }
}

// MARK: - Artwork

/// The logos' outlines, which an asset catalog can only hand back as pictures. Copied from
/// the SVGs in `Assets.xcassets/Providers`; a test holds the two together.
enum LogoArt {
    static let claude = """
        m50.228 170.321 \
        50.357-28.257.843-2.463-.843-1.361h-2.462l-8.426-.518-28.775-.778-24.952-1.037-24.175-1.296-6.092-1.297L0 \
        125.796l.583-3.759 5.12-3.434 7.324.648 16.202 1.101 24.304 1.685 17.629 1.037 26.118 \
        2.722h4.148l.583-1.685-1.426-1.037-1.101-1.037-25.147-17.045-27.22-18.017-14.258-10.37-7.713-5.25-3.888-4.925-1.685-10.758\
         7-7.713 9.397.649 2.398.648 9.527 7.323 20.35 15.75L94.817 91.9l3.889 3.24 \
        1.555-1.102.195-.777-1.75-2.917-14.453-26.118-15.425-26.572-6.87-11.018-1.814-6.61c-.648-2.723-1.102-4.991-1.102-7.778l7.972-10.823L71.42\
         0 82.05 1.426l4.472 3.888 6.61 15.101 10.694 23.786 16.591 32.34 4.861 9.592 2.592 8.879.973 \
        2.722h1.685v-1.556l1.36-18.211 2.528-22.36 2.463-28.776.843-8.1 4.018-9.722 7.971-5.25 6.222 2.981 5.12 \
        7.324-.713 4.73-3.046 19.768-5.962 30.98-3.889 20.739h2.268l2.593-2.593 10.499-13.934 17.628-22.036 \
        7.778-8.749 9.073-9.657 5.833-4.601h11.018l8.1 12.055-3.628 12.443-11.342 14.388-9.398 12.184-13.48 \
        18.147-8.426 14.518.778 1.166 2.01-.194 30.46-6.481 16.462-2.982 19.637-3.37 8.88 4.148.971 4.213-3.5 \
        8.62-20.998 5.184-24.628 4.926-36.682 8.685-.454.324.519.648 16.526 1.555 7.065.389h17.304l32.21 2.398 8.426\
         5.574 5.055 6.805-.843 5.184-12.962 6.611-17.498-4.148-40.83-9.721-14-3.5h-1.944v1.167l11.666 11.406 21.387\
         19.314 26.767 24.887 1.36 6.157-3.434 \
        4.86-3.63-.518-23.526-17.693-9.073-7.972-20.545-17.304h-1.36v1.814l4.73 6.935 25.017 37.59 1.296 \
        11.536-1.814 3.76-6.481 2.268-7.13-1.297-14.647-20.544-15.1-23.138-12.185-20.739-1.49.843-7.194 77.448-3.37 \
        3.953-7.778 2.981-6.48-4.925-3.436-7.972 3.435-15.749 4.148-20.544 3.37-16.333 3.046-20.285 \
        1.815-6.74-.13-.454-1.49.194-15.295 20.999-23.267 31.433-18.406 19.702-4.407 1.75-7.648-3.954.713-7.064 \
        4.277-6.286 25.47-32.405 15.36-20.092 9.917-11.6-.065-1.686h-.583L44.07 198.125l-12.055 \
        1.555-5.185-4.86.648-7.972 2.463-2.593 20.35-13.999-.064.065Z
        """

    static let openAI = """
        M252.794 108.802C289.191 99.0484 326.265 110.305 351.148 135.135C385.113 126.072 422.85 134.862 449.492 \
        161.505C476.136 188.149 484.925 225.888 475.862 259.85V259.854C500.696 284.735 511.95 321.81 502.198 \
        358.207C492.447 394.602 464.161 421.084 430.215 430.217C421.083 464.162 394.603 492.448 358.206 \
        502.199C321.812 511.951 284.734 500.693 259.852 475.864C225.887 484.927 188.15 476.137 161.507 \
        449.495C134.864 422.851 126.073 385.111 135.136 351.149C110.304 326.266 99.0496 289.192 108.801 \
        252.795C118.552 216.4 146.84 189.918 180.784 180.785C189.917 146.841 216.396 118.553 252.794 \
        108.802ZM374.292 407.145C374.292 411.271 372.092 415.086 368.517 417.148L283.723 466.102C302.487 480.585 \
        327.555 486.459 352.217 479.852C386.997 470.532 410.068 439.312 410.555 405.006V317.717C410.555 315.08 \
        409.125 312.621 406.843 311.303L374.292 292.509V407.145ZM251.868 415.897C248.296 417.959 243.893 417.959 \
        240.317 415.897L155.526 366.942C152.366 390.436 159.811 415.08 177.866 433.136H177.863C203.325 458.594 \
        241.896 462.962 271.85 446.232L347.449 402.586C349.735 401.268 351.148 398.8 351.148 396.163V358.579L251.868\
         415.897ZM368.602 220.628C366.319 219.309 363.474 219.318 361.191 220.637L328.641 239.431L427.921 \
        296.749C431.496 298.811 433.697 302.627 433.697 306.752V404.661C455.622 395.654 473.244 376.881 479.851 \
        352.218C489.169 317.442 473.668 281.85 444.201 264.274L368.602 220.628ZM177.303 206.34C155.377 215.348 \
        137.756 234.122 131.148 258.783C121.832 293.561 137.331 329.153 166.799 346.727L242.398 390.373C244.68 \
        391.692 247.525 391.684 249.807 390.366L282.357 371.572L183.078 314.253C179.504 312.189 177.303 308.375 \
        177.303 304.251V206.34ZM259.849 279.145V331.858L305.5 358.213L351.15 331.858V279.145L305.5 252.789L259.849 \
        279.145ZM327.276 144.9C308.512 130.418 283.445 124.543 258.782 131.15C224.002 140.471 200.931 171.691 \
        200.445 205.995V293.286C200.445 295.923 201.875 298.381 204.158 299.7L236.707 318.493V203.856C236.707 \
        199.731 238.909 195.916 242.483 193.853L327.276 144.9ZM433.137 177.867C407.675 152.407 369.103 148.038 \
        339.149 164.769L263.55 208.415C261.265 209.734 259.852 212.202 259.852 214.838V252.423L359.132 \
        195.105C362.703 193.041 367.108 193.041 370.682 195.105L455.473 244.06C458.635 220.567 451.189 195.922 \
        433.135 177.867H433.137Z
        """

    /// The outline moved and scaled so `center` is the origin and `half` is 1.
    static func path(_ data: String, center: CGPoint, half: Double) -> Path {
        parse(data).applying(
            CGAffineTransform(scaleX: 1 / half, y: 1 / half).translatedBy(x: -center.x, y: -center.y))
    }

    /// Covers the path commands those files use, not SVG in general.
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
            guard i < tokens.count, let value = Double(tokens[i]) else { preconditionFailure("bad path number") }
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
                preconditionFailure("unsupported path command \(command)")
            }
        }
        return path
    }
}
