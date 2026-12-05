import AppKit
import SwiftUI

/// Native 3D gyroscope boot overlay shown over a pcode pane until pcode
/// finishes starting up and paints its first ready frame.
///
/// Mirrors pcode's `gyro` smooth spinner (`kitty_spinner._render_gyro`) at
/// full Retina vector resolution so startup has a crisp 120fps centerpiece
/// with zero artificial delay: the overlay fades out the instant `isReady`
/// flips to true, and stops its `TimelineView` once dismissed.
struct PCodeStartupOverlay: View {
    @EnvironmentObject var ghostty: Ghostty.App
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let isReady: Bool
    let label: String?
    let resuming: Bool
    /// For a resumed session, the editor card's height: the overlay is then only
    /// a card-shaped placeholder where that card will be, so the saved transcript
    /// above it shows at once and the real card fades in under the same outline.
    let compactCardHeight: CGFloat?

    @State private var appeared = false
    @State private var hiding = false
    @State private var dismissed: Bool

    private static var fadeInDuration: Double { PCodeMotion.scaled(PCodeMotion.startupFadeInDuration) }
    private static var fadeOutDuration: Double { PCodeMotion.scaled(PCodeMotion.startupFadeOutDuration) }

    init(isReady: Bool, label: String?, resuming: Bool, compactCardHeight: CGFloat? = nil) {
        self.isReady = isReady
        self.label = label
        self.resuming = resuming
        self.compactCardHeight = compactCardHeight
        // Start already dismissed for panes that are live when mounted (e.g.
        // pane switches and Live Peek) so there is zero 1-frame flash.
        _dismissed = State(initialValue: isReady)
    }

    var body: some View {
        if !dismissed {
            content
            .opacity(hiding ? 0 : 1)
            .allowsHitTesting(false)
            .onAppear {
                if isReady {
                    dismissed = true
                    return
                }
                withAnimation(reduceMotion ? .easeOut(duration: PCodeMotion.scaled(0.10)) : .easeOut(duration: Self.fadeInDuration)) {
                    appeared = true
                }
            }
            .onChange(of: isReady) { ready in
                guard ready, !hiding else { return }
                let duration = reduceMotion ? PCodeMotion.scaled(0.10) : Self.fadeOutDuration
                withAnimation(.easeOut(duration: duration)) {
                    hiding = true
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.04) {
                    if hiding { dismissed = true }
                }
            }
        }
    }

    @ViewBuilder private var content: some View {
        if let compactCardHeight {
            compactCard(height: compactCardHeight)
        } else {
            fullCover
        }
    }

    /// Drawn like `PCodeDockCard` (same margins, corners and shadow), so the swap is a cross-fade.
    private func compactCard(height: CGFloat) -> some View {
        GeometryReader { geometry in
            let horizontal = PCodeDock.horizontalLayout(in: geometry.size.width)
            ZStack(alignment: .bottomTrailing) {
                Color.clear
                let colors = PCodeGyroSpinner.paletteColors(for: ghostty.config)
                HStack(spacing: 12) {
                    PCodeGyroSpinner(
                        primary: colors.primary,
                        secondary: colors.secondary,
                        isLight: colorScheme == .light
                    )
                    .frame(width: 26, height: 26)
                    if let caption {
                        Text(caption)
                            .font(.system(size: 12, weight: .regular, design: .monospaced))
                            .foregroundStyle(ghostty.config.foregroundColor.opacity(0.48))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .frame(maxWidth: .infinity)
                .frame(height: height)
                .opacity(appeared ? 1 : 0)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill(ghostty.config.backgroundColor)
                        .shadow(color: .black.opacity(0.28), radius: 18, x: 0, y: -2)
                )
                .padding(.horizontal, PCodeDock.bottomMargin)
                .padding(.top, PCodeDock.topMargin)
                .padding(.bottom, PCodeDock.bottomMargin)
                .frame(width: horizontal.outerWidth)
                .padding(.trailing, horizontal.trailingInset)
            }
        }
    }

    private var fullCover: some View {
            ZStack {
                ghostty.config.backgroundColor

                let colors = PCodeGyroSpinner.paletteColors(for: ghostty.config)
                VStack(spacing: 18) {
                    PCodeGyroSpinner(
                        primary: colors.primary,
                        secondary: colors.secondary,
                        isLight: colorScheme == .light
                    )
                    .frame(width: 92, height: 92)
                    .scaleEffect(hiding ? 0.94 : (appeared ? 1.0 : 0.90))

                    if let caption {
                        Text(caption)
                            .font(.system(size: 12, weight: .regular, design: .monospaced))
                            .foregroundStyle(ghostty.config.foregroundColor.opacity(0.48))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .opacity(hiding ? 0 : (appeared ? 1 : 0))
            }
    }

    private var caption: String? {
        guard let label, !label.isEmpty else { return nil }
        return resuming ? "Resuming \(label)" : label
    }
}

/// 3D counter-rotating gyroscope rings with orbiting beads and a pulsing core,
/// Z-sorted per frame. Matches `kitty_spinner._render_gyro` in `pcode`.
struct PCodeGyroSpinner: View {
    let primary: Color
    let secondary: Color
    let isLight: Bool
    @Environment(\.pcodeWindowOnScreen) private var onScreen

    private static let period: Double = 2.8

    /// Dual-tone accent colors pulled from the active terminal palette.
    static func paletteColors(for config: Ghostty.Config) -> (primary: Color, secondary: Color) {
        let palette = config.palette([4, 5, 6, 12, 13, 14])
        let primary = palette?[6] ?? palette?[4] ?? palette?[14] ?? palette?[12] ?? .accentColor
        let secondary = palette?[5] ?? palette?[13] ?? palette?[4] ?? palette?[12] ?? config.foregroundColor.opacity(0.8)
        return (primary, secondary)
    }

    struct RGB {
        let r: Double
        let g: Double
        let b: Double

        init(_ color: Color, isLight: Bool) {
            let appearance = NSAppearance(named: isLight ? .aqua : .darkAqua)
            var resolved: NSColor?
            if let appearance {
                appearance.performAsCurrentDrawingAppearance {
                    resolved = NSColor(color).usingColorSpace(.sRGB)
                }
            } else {
                resolved = NSColor(color).usingColorSpace(.sRGB)
            }
            if let srgb = resolved ?? NSColor.controlAccentColor.usingColorSpace(.sRGB) {
                self.r = Double(srgb.redComponent)
                self.g = Double(srgb.greenComponent)
                self.b = Double(srgb.blueComponent)
            } else {
                self.r = 0.35
                self.g = 0.65
                self.b = 0.95
            }
        }

        init(r: Double, g: Double, b: Double) {
            self.r = r
            self.g = g
            self.b = b
        }

        func mixed(with other: RGB, t: Double) -> RGB {
            RGB(
                r: r + (other.r - r) * t,
                g: g + (other.g - g) * t,
                b: b + (other.b - b) * t
            )
        }

        func lit(_ amount: Double, isLight: Bool) -> RGB {
            let target = isLight ? RGB(r: 0.08, g: 0.08, b: 0.12) : RGB(r: 1.0, g: 1.0, b: 1.0)
            let k = max(0.0, min(1.0, isLight ? amount * 0.45 : amount))
            return mixed(with: target, t: k)
        }

        func color(opacity: Double = 1.0) -> Color {
            Color(.sRGB, red: r, green: g, blue: b, opacity: opacity)
        }
    }

    private enum Primitive {
        case segment(ax: Double, ay: Double, bx: Double, by: Double, width: Double, color: Color)
        case disc(x: Double, y: Double, radius: Double, rgb: RGB, alpha: Double, specular: Double, glow: Double)
    }

    var body: some View {
        let c1 = RGB(primary, isLight: isLight)
        let c2 = RGB(secondary, isLight: isLight)

        let steps = 44
        let ringRadius = 0.78
        let glowScale = 2.2

        // Paused while the window is hidden or covered: nobody sees it.
        TimelineView(.animation(paused: !onScreen)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let ang = (t.truncatingRemainder(dividingBy: Self.period) / Self.period) * (2.0 * .pi)

            Canvas { gc, size in
                let scale = Double(min(size.width, size.height)) * 0.5
                let cx = Double(size.width) * 0.5
                let cy = Double(size.height) * 0.5

                var prims: [(z: Double, prim: Primitive)] = []
                prims.reserveCapacity(steps * 2 + 3)

                // Pulsing center core.
                let pulse = 0.5 + 0.5 * sin(ang * 2.0)
                let coreRGB = c1.mixed(with: c2, t: 0.5).lit(0.28 + 0.22 * pulse, isLight: isLight)
                let coreBase = 0.165
                let coreR = (coreBase + 0.045 * pulse) * scale
                prims.append((
                    0.0,
                    .disc(x: cx, y: cy, radius: coreR, rgb: coreRGB, alpha: 0.88, specular: 0.45, glow: 0.30)
                ))

                let rings: [(RGB, Double, Double, Double, Double)] = [
                    (c1, ang, 0.92, 0.38, ang * 2.0),
                    (c2, -ang + 0.8, 1.02, -0.58, -ang * 2.0 + 1.5),
                ]

                let r = ringRadius
                let strokeBase = 0.040
                let strokeSpan = 0.042
                let beadBase = 0.082
                let beadSpan = 0.064
                for (col, yaw, tiltX, roll, beadAng) in rings {
                    let cyw = cos(yaw), syw = sin(yaw)
                    let ctx = cos(tiltX), stx = sin(tiltX)
                    let crl = cos(roll), srl = sin(roll)

                    func project(_ theta: Double) -> (x: Double, y: Double, z: Double) {
                        let x0 = r * cos(theta)
                        let y0 = r * sin(theta)
                        let y1 = y0 * ctx
                        let z1 = y0 * stx
                        let x2 = x0 * cyw + z1 * syw
                        let z2 = -x0 * syw + z1 * cyw
                        let x3 = x2 * crl - y1 * srl
                        let y3 = x2 * srl + y1 * crl
                        return (cx + x3 * scale, cy + y3 * scale, z2 / r)
                    }

                    var prev = project(0)
                    for i in 1...steps {
                        let next = project((Double(i) / Double(steps)) * 2.0 * .pi)
                        let zm = 0.5 * (prev.z + next.z)
                        let depth = 0.5 + 0.5 * zm
                        let width = (strokeBase + strokeSpan * depth) * scale
                        let alpha = 0.20 + 0.76 * pow(depth, 1.25)
                        prims.append((
                            zm,
                            .segment(
                                ax: prev.x, ay: prev.y,
                                bx: next.x, by: next.y,
                                width: width,
                                color: col.color(opacity: alpha)
                            )
                        ))
                        prev = next
                    }

                    let bead = project(beadAng)
                    let bdepth = 0.5 + 0.5 * bead.z
                    let bcol = col.lit(0.35 * bdepth, isLight: isLight)
                    let brad = (beadBase + beadSpan * bdepth) * scale
                    prims.append((
                        bead.z + 0.05,
                        .disc(
                            x: bead.x, y: bead.y,
                            radius: brad,
                            rgb: bcol,
                            alpha: 0.38 + 0.62 * bdepth,
                            specular: 0.42,
                            glow: 0.26
                        )
                    ))
                }

                prims.sort { $0.z < $1.z }

                for item in prims {
                    switch item.prim {
                    case let .segment(ax, ay, bx, by, width, color):
                        var path = Path()
                        path.move(to: CGPoint(x: ax, y: ay))
                        path.addLine(to: CGPoint(x: bx, y: by))
                        gc.stroke(
                            path,
                            with: .color(color),
                            style: StrokeStyle(lineWidth: width, lineCap: .round)
                        )
                    case let .disc(x, y, radius, rgb, alpha, specular, glow):
                        if glow > 0 {
                            let glowR = radius * glowScale
                            let glowRect = CGRect(x: x - glowR, y: y - glowR, width: glowR * 2, height: glowR * 2)
                            let grad = Gradient(stops: [
                                .init(color: rgb.color(opacity: alpha * glow), location: 0),
                                .init(color: rgb.color(opacity: 0), location: 1),
                            ])
                            gc.fill(
                                Path(ellipseIn: glowRect),
                                with: .radialGradient(
                                    grad,
                                    center: CGPoint(x: x, y: y),
                                    startRadius: radius * 0.4,
                                    endRadius: glowR
                                )
                            )
                        }

                        let rect = CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2)
                        gc.fill(Path(ellipseIn: rect), with: .color(rgb.color(opacity: alpha)))

                        if specular > 0 && !isLight {
                            let specR = radius * 0.42
                            let sx = x - radius * 0.28
                            let sy = y - radius * 0.28
                            let specRect = CGRect(x: sx - specR, y: sy - specR, width: specR * 2, height: specR * 2)
                            gc.fill(
                                Path(ellipseIn: specRect),
                                with: .color(Color.white.opacity(alpha * specular))
                            )
                        }
                    }
                }
            }
        }
    }
}

/// Selectable activity-strip spinner styles; clicking the indicator cycles through them.
enum PCodeActivitySpinnerStyle: String, CaseIterable {
    case adaptive = "adaptive"
    case nebula = "nebula"
    case filament = "filament"
    case mercury = "mercury"
    case glyphs = "glyphs"
    case harmonicMatrix = "harmonic-matrix"
    case astrolabe = "astrolabe"
    case shimmerArc = "shimmer+arc"

    var label: String {
        switch self {
        case .adaptive: return "Adaptive 3D"
        case .nebula: return "Nebula"
        case .filament: return "Filament"
        case .mercury: return "Mercury"
        case .glyphs: return "Glyphs"
        case .harmonicMatrix: return "Harmonic Matrix"
        case .astrolabe: return "Astrolabe"
        case .shimmerArc: return "Shimmer + Arc"
        }
    }

    /// The style for a stored preference. One that no longer names a style
    /// (the retired `gyro`, `helix` and `shimmer+dot`) gets the default.
    static func resolve(_ stored: String) -> Self {
        Self(rawValue: stored) ?? .adaptive
    }

    /// Whether the spinner reshapes itself per activity state (and shifts to
    /// amber on retries), rather than looking the same all turn.
    var morphs: Bool { self != .shimmerArc }

    /// The canvas design behind the style, for those `PCodeCanvasMorphSpinner` draws.
    var canvasDraw: PCodeSpinDraw? {
        switch self {
        case .nebula: return PCodeNebulaSpinner.draw
        case .filament: return PCodeFilamentSpinner.draw
        case .mercury: return PCodeMercurySpinner.draw
        case .glyphs: return PCodeGlyphsSpinner.draw
        case .harmonicMatrix: return PCodeHarmonicMatrixSpinner.draw
        case .astrolabe: return PCodeAstrolabeSpinner.draw
        case .adaptive, .shimmerArc: return nil
        }
    }

    func next() -> Self {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self) else { return .adaptive }
        return all[(idx + 1) % all.count]
    }
}

/// Clean 12pt tapered arc spinner for pairing with shimmering phase text.
struct PCodeMinimalArcSpinner: View {
    let primary: Color
    let secondary: Color
    @Environment(\.pcodeWindowOnScreen) private var onScreen

    private static let period: Double = 1.05

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !onScreen)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let frac = t.truncatingRemainder(dividingBy: Self.period) / Self.period
            let angle = Angle.radians(frac * 2.0 * .pi)

            Circle()
                .trim(from: 0.08, to: 0.82)
                .stroke(
                    AngularGradient(
                        gradient: Gradient(stops: [
                            .init(color: primary.opacity(0.0), location: 0.08),
                            .init(color: secondary.opacity(0.55), location: 0.45),
                            .init(color: primary, location: 0.82),
                        ]),
                        center: .center
                    ),
                    style: StrokeStyle(lineWidth: 1.6, lineCap: .round)
                )
                .padding(1.2)
                .rotationEffect(angle)
        }
    }
}

/// Phase label with an optional sweeping highlight shimmer.
struct PCodePhaseText: View {
    let text: String
    let primary: Color
    let shimmer: Bool
    let isLight: Bool
    var attention: Bool = false
    @Environment(\.pcodeWindowOnScreen) private var onScreen
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let period: Double = 2.1

    private var attentionTextColor: Color {
        isLight
            ? Color(.sRGB, red: 0.68, green: 0.35, blue: 0.02, opacity: 1.0)
            : Color.orange
    }

    private var baseText: some View {
        Text(text)
            .font(.system(size: 11.5, weight: .medium))
            .lineLimit(1)
            .truncationMode(.tail)
    }

    var body: some View {
        if shimmer && !reduceMotion {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !onScreen)) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                let frac = t.truncatingRemainder(dividingBy: Self.period) / Self.period
                // Sweep endpoints outside [0, 1] so the highlight enters and exits smoothly.
                let center = -0.35 + frac * 1.7
                let band = 0.24
                let baseColor = attention
                    ? attentionTextColor.opacity(isLight ? 0.80 : 0.70)
                    : Color.primary.opacity(0.52)
                let highlightColor = attention
                    ? (isLight
                        ? Color(.sRGB, red: 0.48, green: 0.22, blue: 0.0, opacity: 1.0)
                        : Color(red: 1.0, green: 0.88, blue: 0.56).opacity(0.98))
                    : (isLight ? primary : Color.white).opacity(0.95)

                baseText
                    .foregroundStyle(
                        LinearGradient(
                            stops: [
                                .init(color: baseColor, location: 0),
                                .init(color: highlightColor, location: 0.5),
                                .init(color: baseColor, location: 1),
                            ],
                            startPoint: UnitPoint(x: center - band, y: 0.5),
                            endPoint: UnitPoint(x: center + band, y: 0.5)
                        )
                    )
            }
        } else {
            baseText
                .foregroundStyle(attention ? attentionTextColor.opacity(0.94) : Color.primary.opacity(0.82))
        }
    }
}

/// Click-to-cycle activity indicator shown in the status strip while the agent is busy.
struct PCodeStripActivityIndicator: View {
    let phase: String
    let primary: Color
    let secondary: Color
    let isLight: Bool
    var phaseStabilized: Bool = false

    @AppStorage("pcode.activitySpinnerStyle")
    private var styleRaw: String = PCodeActivitySpinnerStyle.adaptive.rawValue

    private var style: PCodeActivitySpinnerStyle {
        PCodeActivitySpinnerStyle.resolve(styleRaw)
    }

    private var activityState: PCodeActivityState {
        PCodeActivityState.classify(phase)
    }

    private var isAttention: Bool {
        PCodeActivityState.isAttention(phase)
    }

    private var helpText: String {
        if style.morphs {
            return "\(style.label) (\(activityState.label)) — click to switch spinner style"
        }
        return "\(style.label) — click to switch spinner style"
    }

    var body: some View {
        HStack(spacing: style.morphs ? 5 : 6) {
            if let draw = style.canvasDraw {
                PCodeCanvasMorphSpinner(
                    draw: draw,
                    phase: phase,
                    primary: primary,
                    secondary: secondary,
                    isLight: isLight,
                    phaseStabilized: phaseStabilized
                )
                // Each style keeps its own engine and integrated phases.
                .id(style)
                .frame(width: 28, height: 22)
            } else if style == .adaptive {
                PCodeMorphSpinner(
                    phase: phase,
                    primary: primary,
                    secondary: secondary,
                    isLight: isLight,
                    phaseStabilized: phaseStabilized
                )
                .frame(width: 28, height: 22)
            } else {
                PCodeMinimalArcSpinner(primary: primary, secondary: secondary)
                    .frame(width: 12, height: 12)
            }

            PCodePhaseText(
                text: phase.isEmpty ? "Working" : phase,
                primary: primary,
                shimmer: !style.morphs || activityState == .waiting,
                isLight: isLight,
                attention: style.morphs && isAttention
            )
        }
        .contentShape(Rectangle())
        .onTapGesture {
            styleRaw = style.next().rawValue
        }
        .accessibilityAddTraits(.isButton)
        .help(helpText)
    }
}
