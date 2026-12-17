import AppKit
import QuartzCore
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

        /// A fresh, exact sRGB `CGColor`. Per-frame drawing should use `cachedCGColor`:
        /// creating a `CGColor` goes through ColorSync profile lookups every time.
        func cgColor(opacity: Double = 1.0) -> CGColor {
            CGColor(
                colorSpace: PCodeSpinnerColorCache.srgbSpace,
                components: [CGFloat(r), CGFloat(g), CGFloat(b), CGFloat(max(0.0, min(1.0, opacity)))]
            ) ?? CGColor(gray: 0.5, alpha: CGFloat(opacity))
        }

        /// This color at `opacity`, quantized to 8 bits per channel and shared across frames.
        func cachedCGColor(opacity: Double = 1.0) -> CGColor {
            PCodeSpinnerColorCache.shared.color(r: r, g: g, b: b, opacity: opacity)
        }

        /// A two-stop gradient from this color at `opacity` to fully transparent (a bead's
        /// glow), quantized like `cachedCGColor` and shared across frames.
        func cachedFadeGradient(opacity: Double) -> CGGradient? {
            PCodeSpinnerColorCache.shared.fadeGradient(r: r, g: g, b: b, opacity: opacity)
        }
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        PCodeGyroSpinnerRepresentable(
            c1: RGB(primary, isLight: isLight),
            c2: RGB(secondary, isLight: isLight),
            isLight: isLight,
            environmentOnScreen: onScreen,
            reduceMotion: reduceMotion
        )
        .accessibilityHidden(true)
    }
}

/// Shared sRGB `CGColor`s and glow gradients for the CoreGraphics spinner layers.
///
/// The spinners redraw every frame with a fresh color per ring segment and bead, and each
/// `CGColor(colorSpace:components:)` walks ColorSync profile tags, which made color
/// creation the spinners' main-thread hot spot. Components are quantized to 8 bits (the
/// precision the layer's backing store keeps anyway), so a ring cycling through depths
/// settles on a few hundred reused colors. Each table is cleared when it outgrows its cap,
/// which bounds memory if colors keep drifting (palette or appearance changes).
final class PCodeSpinnerColorCache: @unchecked Sendable {
    static let shared = PCodeSpinnerColorCache()
    static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    static let colorCapacity = 4096
    static let gradientCapacity = 512

    private let lock = NSLock()
    private var colors: [UInt32: CGColor] = [:]
    private var gradients: [UInt32: CGGradient] = [:]

    /// One channel clamped to [0, 1] and rounded to 8 bits.
    static func quantize(_ value: Double) -> UInt32 {
        guard value.isFinite else { return 0 }
        return UInt32((max(0.0, min(1.0, value)) * 255.0).rounded())
    }

    static func key(r: Double, g: Double, b: Double, opacity: Double) -> UInt32 {
        quantize(r) << 24 | quantize(g) << 16 | quantize(b) << 8 | quantize(opacity)
    }

    private static func makeColor(key: UInt32, alpha: UInt32) -> CGColor {
        let component = { (shift: UInt32) in CGFloat((key >> shift) & 0xFF) / 255.0 }
        return CGColor(
            colorSpace: srgbSpace,
            components: [component(24), component(16), component(8), CGFloat(alpha) / 255.0]
        ) ?? CGColor(gray: 0.5, alpha: CGFloat(alpha) / 255.0)
    }

    var cachedColorCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return colors.count
    }

    func color(r: Double, g: Double, b: Double, opacity: Double) -> CGColor {
        let key = Self.key(r: r, g: g, b: b, opacity: opacity)
        lock.lock()
        defer { lock.unlock() }
        if let hit = colors[key] { return hit }
        if colors.count >= Self.colorCapacity { colors.removeAll(keepingCapacity: true) }
        let made = Self.makeColor(key: key, alpha: key & 0xFF)
        colors[key] = made
        return made
    }

    func fadeGradient(r: Double, g: Double, b: Double, opacity: Double) -> CGGradient? {
        let key = Self.key(r: r, g: g, b: b, opacity: opacity)
        lock.lock()
        defer { lock.unlock() }
        if let hit = gradients[key] { return hit }
        let stops = [Self.makeColor(key: key, alpha: key & 0xFF), Self.makeColor(key: key, alpha: 0)] as CFArray
        let locations: [CGFloat] = [0, 1]
        guard let made = CGGradient(colorsSpace: Self.srgbSpace, colors: stops, locations: locations) else {
            return nil
        }
        if gradients.count >= Self.gradientCapacity { gradients.removeAll(keepingCapacity: true) }
        gradients[key] = made
        return made
    }
}

private struct PCodeGyroSpinnerRepresentable: NSViewRepresentable {
    let c1: PCodeGyroSpinner.RGB
    let c2: PCodeGyroSpinner.RGB
    let isLight: Bool
    let environmentOnScreen: Bool
    let reduceMotion: Bool

    func makeNSView(context: Context) -> PCodeGyroSpinnerNSView {
        let view = PCodeGyroSpinnerNSView()
        view.update(
            c1: c1,
            c2: c2,
            isLight: isLight,
            environmentOnScreen: environmentOnScreen,
            reduceMotion: reduceMotion
        )
        return view
    }

    func updateNSView(_ nsView: PCodeGyroSpinnerNSView, context: Context) {
        nsView.update(
            c1: c1,
            c2: c2,
            isLight: isLight,
            environmentOnScreen: environmentOnScreen,
            reduceMotion: reduceMotion
        )
    }

    static func dismantleNSView(_ nsView: PCodeGyroSpinnerNSView, coordinator: ()) {
        nsView.teardown()
    }
}

private final class PCodeGyroSpinnerNSView: NSView {
    private let spinnerLayer = PCodeGyroSpinnerLayer()
    private weak var monitor: PCodeWindowActivityMonitor?
    private var monitorToken: UUID?
    private var clockToken: UUID?
    private var windowState: PCodeWindowActivityState = .hidden
    private var environmentOnScreen = true
    private var reduceMotion = false

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        // Inherits `isFlipped = true` from the view's backing layer so `contentsAreFlipped()`
        // stays true and `PCodeGyroSpinnerLayer.draw(in:)` receives y-down coordinates.
        spinnerLayer.isOpaque = false
        spinnerLayer.needsDisplayOnBoundsChange = true
        layer?.addSublayer(spinnerLayer)
        applyBackingScale()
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
                if let cToken { PCodeSharedFrameClock.shared.unsubscribe(cToken) }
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
            PCodeSharedFrameClock.shared.unsubscribe(token)
            clockToken = nil
        }
    }

    func update(
        c1: PCodeGyroSpinner.RGB,
        c2: PCodeGyroSpinner.RGB,
        isLight: Bool,
        environmentOnScreen: Bool,
        reduceMotion: Bool
    ) {
        let changed =
            spinnerLayer.isLight != isLight
            || spinnerLayer.reduceMotion != reduceMotion
            || spinnerLayer.c1.r != c1.r || spinnerLayer.c1.g != c1.g || spinnerLayer.c1.b != c1.b
            || spinnerLayer.c2.r != c2.r || spinnerLayer.c2.g != c2.g || spinnerLayer.c2.b != c2.b
        spinnerLayer.c1 = c1
        spinnerLayer.c2 = c2
        spinnerLayer.isLight = isLight
        spinnerLayer.reduceMotion = reduceMotion
        self.environmentOnScreen = environmentOnScreen
        self.reduceMotion = reduceMotion
        syncClock()
        if changed || !spinnerLayer.hasDrawnOnce {
            spinnerLayer.renderTimestamp = CFAbsoluteTimeGetCurrent()
            spinnerLayer.setNeedsDisplay()
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        spinnerLayer.frame = bounds
        CATransaction.commit()
        applyBackingScale()
        if !spinnerLayer.hasDrawnOnce && bounds.width > 0 && bounds.height > 0 {
            spinnerLayer.renderTimestamp = CFAbsoluteTimeGetCurrent()
            spinnerLayer.setNeedsDisplay()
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
            applyBackingScale()
            let nextMonitor = PCodeWindowActivityMonitor.forWindow(window)
            monitor = nextMonitor
            monitorToken = nextMonitor.addObserver(owner: self) { [weak self] state in
                guard let self else { return }
                let wasHidden = !self.windowState.isVisible
                self.windowState = state
                self.syncClock()
                if state.isVisible && wasHidden {
                    self.spinnerLayer.renderTimestamp = CFAbsoluteTimeGetCurrent()
                    self.spinnerLayer.setNeedsDisplay()
                }
            }
        } else {
            windowState = .hidden
            syncClock()
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyBackingScale()
        spinnerLayer.setNeedsDisplay()
    }

    private func applyBackingScale() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        spinnerLayer.contentsScale = scale
        CATransaction.commit()
    }

    private func syncClock() {
        let tier: PCodeWindowActivityState = (environmentOnScreen && !reduceMotion) ? windowState : .hidden
        if tier == .hidden {
            if let token = clockToken {
                PCodeSharedFrameClock.shared.unsubscribe(token)
                clockToken = nil
            }
        } else if let token = clockToken {
            PCodeSharedFrameClock.shared.updateTier(tier, for: token)
        } else {
            clockToken = PCodeSharedFrameClock.shared.subscribe(owner: self, tier: tier) { [weak self] now in
                guard let self else { return }
                self.spinnerLayer.renderTimestamp = now
                self.spinnerLayer.setNeedsDisplay()
            }
        }
    }
}

private final class PCodeGyroSpinnerLayer: CALayer {
    private static let period: Double = 2.8
    private static let white = PCodeGyroSpinner.RGB(r: 1, g: 1, b: 1)

    private enum Primitive {
        case segment(ax: Double, ay: Double, bx: Double, by: Double, width: Double, color: CGColor)
        case disc(x: Double, y: Double, radius: Double, rgb: PCodeGyroSpinner.RGB, alpha: Double, specular: Double, glow: Double)
    }

    var c1 = PCodeGyroSpinner.RGB(r: 0.35, g: 0.65, b: 0.95)
    var c2 = PCodeGyroSpinner.RGB(r: 0.65, g: 0.45, b: 0.95)
    var isLight: Bool = false
    var reduceMotion: Bool = false
    var renderTimestamp: CFTimeInterval = CFAbsoluteTimeGetCurrent()
    private(set) var hasDrawnOnce = false

    override func draw(in ctx: CGContext) {
        let size = bounds.size
        guard size.width > 0.5, size.height > 0.5 else { return }
        hasDrawnOnce = true

        let t = reduceMotion ? 0.65 : renderTimestamp
        let ang = (t.truncatingRemainder(dividingBy: Self.period) / Self.period) * (2.0 * .pi)
        let steps = 44
        let ringRadius = 0.78
        let glowScale = 2.2

        let scale = Double(min(size.width, size.height)) * 0.5
        let cx = Double(size.width) * 0.5
        let cy = Double(size.height) * 0.5

        var prims: [(z: Double, prim: Primitive)] = []
        prims.reserveCapacity(steps * 2 + 3)

        let pulse = 0.5 + 0.5 * sin(ang * 2.0)
        let coreRGB = c1.mixed(with: c2, t: 0.5).lit(0.28 + 0.22 * pulse, isLight: isLight)
        let coreR = (0.165 + 0.045 * pulse) * scale
        prims.append((
            0.0,
            .disc(x: cx, y: cy, radius: coreR, rgb: coreRGB, alpha: 0.88, specular: 0.45, glow: 0.30)
        ))

        let rings: [(PCodeGyroSpinner.RGB, Double, Double, Double, Double)] = [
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
            let ctxCos = cos(tiltX), stx = sin(tiltX)
            let crl = cos(roll), srl = sin(roll)

            func project(_ theta: Double) -> (x: Double, y: Double, z: Double) {
                let x0 = r * cos(theta)
                let y0 = r * sin(theta)
                let y1 = y0 * ctxCos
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
                        color: col.cachedCGColor(opacity: alpha)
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

        ctx.setShouldAntialias(true)
        ctx.setAllowsAntialiasing(true)
        ctx.setLineCap(.round)

        for item in prims {
            switch item.prim {
            case let .segment(ax, ay, bx, by, width, color):
                ctx.setLineWidth(width)
                ctx.setStrokeColor(color)
                ctx.beginPath()
                ctx.move(to: CGPoint(x: ax, y: ay))
                ctx.addLine(to: CGPoint(x: bx, y: by))
                ctx.strokePath()
            case let .disc(x, y, radius, rgb, alpha, specular, glow):
                if glow > 0 {
                    let glowR = radius * glowScale
                    let center = CGPoint(x: x, y: y)
                    if let grad = rgb.cachedFadeGradient(opacity: alpha * glow) {
                        ctx.drawRadialGradient(
                            grad,
                            startCenter: center,
                            startRadius: radius * 0.4,
                            endCenter: center,
                            endRadius: glowR,
                            options: []
                        )
                    }
                }

                let rect = CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2)
                ctx.setFillColor(rgb.cachedCGColor(opacity: alpha))
                ctx.fillEllipse(in: rect)

                if specular > 0 && !isLight {
                    let specR = radius * 0.42
                    let sx = x - radius * 0.28
                    let sy = y - radius * 0.28
                    let specRect = CGRect(x: sx - specR, y: sy - specR, width: specR * 2, height: specR * 2)
                    ctx.setFillColor(Self.white.cachedCGColor(opacity: alpha * specular))
                    ctx.fillEllipse(in: specRect)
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

    static let defaultStyle: Self = .nebula

    /// The style for a stored preference. One that no longer names a style
    /// (the retired `gyro`, `helix` and `shimmer+dot`) gets the default.
    static func resolve(_ stored: String) -> Self {
        Self(rawValue: stored) ?? .defaultStyle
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
        guard let idx = all.firstIndex(of: self) else { return .defaultStyle }
        return all[(idx + 1) % all.count]
    }
}

/// Clean 12pt tapered arc spinner for pairing with shimmering phase text.
/// Spun by Core Animation over a cached `CGImage` so no SwiftUI ticks or offscreen masks run.
struct PCodeMinimalArcSpinner: View {
    let primary: Color
    let secondary: Color
    @Environment(\.pcodeWindowOnScreen) private var onScreen
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isLight = colorScheme == .light
        let p = PCodeGyroSpinner.RGB(primary, isLight: isLight)
        let s = PCodeGyroSpinner.RGB(secondary, isLight: isLight)
        PCodeMinimalArcRepresentable(
            startColor: PCodeTaperedArcImageCache.RGBA(r: p.r, g: p.g, b: p.b, a: 0),
            midColor: PCodeTaperedArcImageCache.RGBA(r: s.r, g: s.g, b: s.b, a: 0.55),
            endColor: PCodeTaperedArcImageCache.RGBA(r: p.r, g: p.g, b: p.b, a: 1.0),
            environmentOnScreen: onScreen
        )
        .accessibilityHidden(true)
    }
}

private struct PCodeMinimalArcRepresentable: NSViewRepresentable {
    let startColor: PCodeTaperedArcImageCache.RGBA
    let midColor: PCodeTaperedArcImageCache.RGBA
    let endColor: PCodeTaperedArcImageCache.RGBA
    let environmentOnScreen: Bool

    func makeNSView(context: Context) -> PCodeMinimalArcNSView {
        let view = PCodeMinimalArcNSView()
        view.update(
            startColor: startColor,
            midColor: midColor,
            endColor: endColor,
            environmentOnScreen: environmentOnScreen
        )
        return view
    }

    func updateNSView(_ nsView: PCodeMinimalArcNSView, context: Context) {
        nsView.update(
            startColor: startColor,
            midColor: midColor,
            endColor: endColor,
            environmentOnScreen: environmentOnScreen
        )
    }

    static func dismantleNSView(_ nsView: PCodeMinimalArcNSView, coordinator: ()) {
        nsView.teardown()
    }
}

private final class PCodeMinimalArcNSView: NSView {
    private static let period: CFTimeInterval = 1.05
    private static let spinKey = "pcode.minimalArc.spin"

    private let spinnerLayer = CALayer()
    private var animationController: PCodeRepeatingAnimationController?
    private var startColor = PCodeTaperedArcImageCache.RGBA(r: 0, g: 0, b: 0, a: 0)
    private var midColor = PCodeTaperedArcImageCache.RGBA(r: 0, g: 0, b: 0, a: 0.55)
    private var endColor = PCodeTaperedArcImageCache.RGBA(r: 0, g: 0, b: 0, a: 1)

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        spinnerLayer.isGeometryFlipped = true
        spinnerLayer.contentsGravity = .resizeAspect
        layer?.addSublayer(spinnerLayer)

        animationController = PCodeRepeatingAnimationController(
            layer: spinnerLayer,
            key: Self.spinKey,
            activeFrameRate: CAFrameRateRange(minimum: 10, maximum: 30, preferred: 30),
            inactiveFrameRate: CAFrameRateRange(minimum: 5, maximum: 10, preferred: 10),
            respectsReduceMotion: true,
            makeAnimation: { _ in
                let spin = CABasicAnimation(keyPath: "transform.rotation.z")
                spin.fromValue = 0
                spin.toValue = 2 * Double.pi
                spin.duration = Self.period
                spin.repeatCount = .infinity
                spin.isRemovedOnCompletion = false
                spin.beginTime = 0
                spin.timeOffset = CACurrentMediaTime().truncatingRemainder(dividingBy: Self.period)
                return spin
            }
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        let controller = animationController
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                controller?.detach()
            }
        }
    }

    func teardown() {
        animationController?.detach()
    }

    func update(
        startColor: PCodeTaperedArcImageCache.RGBA,
        midColor: PCodeTaperedArcImageCache.RGBA,
        endColor: PCodeTaperedArcImageCache.RGBA,
        environmentOnScreen: Bool
    ) {
        let colorChanged = startColor != self.startColor || midColor != self.midColor || endColor != self.endColor
        self.startColor = startColor
        self.midColor = midColor
        self.endColor = endColor
        animationController?.setEnvironmentVisible(environmentOnScreen)
        animationController?.setRequested(true)
        if colorChanged || spinnerLayer.contents == nil {
            refreshImage()
        }
    }

    override func layout() {
        super.layout()
        let side = min(bounds.width, bounds.height)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        spinnerLayer.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        spinnerLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
        refreshImage()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        animationController?.attach(to: window)
        refreshImage()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        refreshImage()
    }

    private func refreshImage() {
        let side = min(bounds.width, bounds.height)
        guard side > 1 else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let img = PCodeTaperedArcImageCache.image(
            side: side,
            scale: scale,
            inset: 1.2,
            lineWidth: 1.6,
            startFrac: 0.08,
            endFrac: 0.82,
            startColor: startColor,
            midColor: midColor,
            endColor: endColor
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        spinnerLayer.contentsScale = scale
        spinnerLayer.contents = img
        CATransaction.commit()
    }
}

/// Phase label with an optional GPU-composited sweeping highlight shimmer.
struct PCodePhaseText: View {
    let text: String
    let primary: Color
    let shimmer: Bool
    let isLight: Bool
    var attention: Bool = false
    @Environment(\.pcodeWindowOnScreen) private var onScreen
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var attentionTextColor: Color {
        isLight
            ? Color(.sRGB, red: 0.68, green: 0.35, blue: 0.02, opacity: 1.0)
            : Color.orange
    }

    private var attentionNSColor: NSColor {
        isLight
            ? NSColor(srgbRed: 0.68, green: 0.35, blue: 0.02, alpha: 1.0)
            : NSColor.systemOrange
    }

    private var baseText: some View {
        Text(text)
            .font(.system(size: 11.5, weight: .medium))
            .lineLimit(1)
            .truncationMode(.tail)
    }

    var body: some View {
        if shimmer && !reduceMotion {
            let appearance = NSAppearance(named: isLight ? .aqua : .darkAqua)
            let resolved: (base: NSColor, highlight: NSColor, steady: NSColor) = {
                var baseNS: NSColor = .labelColor
                var highlightNS: NSColor = .white
                var steadyNS: NSColor = .labelColor
                let work = {
                    baseNS = attention
                        ? attentionNSColor.withAlphaComponent(isLight ? 0.80 : 0.70)
                        : NSColor.labelColor.withAlphaComponent(0.52)
                    highlightNS = attention
                        ? (isLight
                            ? NSColor(srgbRed: 0.48, green: 0.22, blue: 0.0, alpha: 1.0)
                            : NSColor(srgbRed: 1.0, green: 0.88, blue: 0.56, alpha: 0.98))
                        : (isLight ? NSColor(primary) : NSColor.white).withAlphaComponent(0.95)
                    steadyNS = attention
                        ? attentionNSColor.withAlphaComponent(0.94)
                        : NSColor.labelColor.withAlphaComponent(0.82)
                }
                if let appearance {
                    appearance.performAsCurrentDrawingAppearance(work)
                } else {
                    work()
                }
                return (baseNS, highlightNS, steadyNS)
            }()

            PCodeShimmerTextRepresentable(
                text: text,
                fontSize: 11.5,
                fontWeight: .medium,
                baseColor: resolved.base,
                highlightColor: resolved.highlight,
                steadyColor: resolved.steady,
                isLight: isLight,
                shimmerEnabled: true,
                environmentOnScreen: onScreen
            )
            .accessibilityLabel(text)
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
    private var styleRaw: String = PCodeActivitySpinnerStyle.defaultStyle.rawValue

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
            let label = PCodeActivityState.needsInput(phase) ? "Needs input"
                : PCodeActivityState.isParallel(phase) ? "Parallel work" : activityState.label
            return "\(style.label) (\(label)) — click to switch spinner style"
        }
        return "\(style.label) — click to switch spinner style"
    }

    @ViewBuilder private var spinner: some View {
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
    }

    var body: some View {
        HStack(spacing: style.morphs ? 5 : 6) {
            spinner.overlay(alignment: .bottomTrailing) {
                if style.morphs && PCodeActivityState.isParallel(phase) {
                    HStack(spacing: 1) {
                        Circle().fill(primary).frame(width: 3, height: 3)
                        Circle().fill(secondary).frame(width: 3, height: 3)
                    }
                    .accessibilityHidden(true)
                }
            }
            PCodePhaseText(
                text: phase.isEmpty ? "Working" : phase,
                primary: primary,
                shimmer: !isAttention && (!style.morphs || activityState == .waiting),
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
