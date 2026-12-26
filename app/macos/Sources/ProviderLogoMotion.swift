import AppKit
import QuartzCore
import SwiftUI

/// How a provider's logo moves while its model works, picked to suit the artwork.
enum ProviderLogoGesture: Equatable {
    /// Turns steadily and breathes (Claude's sunburst).
    case burst
    /// Clicks round a sixth of a turn at a time, each landing on the logo again (OpenAI's knot).
    case ratchet
    /// Tumbles in depth about its own slash, which stays put (Grok's ring).
    case tumble
    /// Floats up and sways (logos that look wrong turned over).
    case hover
    /// Spins briskly with a light linger upright (Antigravity's arch).
    case spin
    /// Turns, lingering upright (Google's G).
    case turn

    init(_ logo: ProviderLogo) {
        switch logo {
        case .claude: self = .burst
        case .openai: self = .ratchet
        case .grok: self = .tumble
        case .google: self = .turn
        case .antigravity: self = .spin
        case .anthropic, .ollama, .openrouter: self = .hover
        }
    }

    /// Cycles a second at full tempo. A cycle takes the logo back to how it looks at rest.
    var tempo: Double {
        switch self {
        case .burst: 0.45
        case .ratchet: 1.4
        case .tumble: 0.6
        case .hover: 0.9
        case .spin: 0.6
        case .turn: 0.5
        }
    }

    /// The logo's pose, in y-down coordinates about its centre. Whole cycles are the identity
    /// for every gesture but `ratchet`, whose sixths of a turn look the same.
    func transform(cycle: Double, amount: Double, size: CGFloat) -> CATransform3D {
        let turn = 2 * Double.pi * cycle
        switch self {
        case .burst:
            let scale = 1 + 0.08 * amount * sin(3 * turn)
            return CATransform3DScale(CATransform3DMakeRotation(turn, 0, 0, 1), scale, scale, 1)
        case .ratchet:
            // Rests for the first part of each click, then moves.
            let progress = max(0, (cycle - cycle.rounded(.down) - 0.3) / 0.7)
            let eased = progress * progress * (3 - 2 * progress)
            return CATransform3DMakeRotation((cycle.rounded(.down) + eased) * .pi / 3, 0, 0, 1)
        case .tumble:
            var perspective = CATransform3DIdentity
            perspective.m34 = -1 / (size * 3)
            // Edge on, the flat logo would blink out: skip from 80 degrees to 100, so there is
            // always a sliver of it.
            let angle = turn - 0.6 * sin(turn)
            let side = (angle / .pi).rounded() * .pi
            // The slash runs from the bottom left to the top right.
            return CATransform3DConcat(
                CATransform3DMakeRotation(side + (angle - side) * 8 / 9, 1, -1, 0), perspective)
        case .hover:
            let lift = size * 0.14 * amount * (0.5 - 0.5 * cos(turn))
            return CATransform3DRotate(
                CATransform3DMakeTranslation(0, -lift, 0), 0.14 * amount * sin(turn), 0, 0, 1)
        case .spin:
            return CATransform3DMakeRotation(turn - 0.35 * sin(turn), 0, 0, 1)
        case .turn:
            return CATransform3DMakeRotation(turn - 0.6 * sin(turn), 0, 0, 1)
        }
    }
}

/// Where a logo is in its gesture. Changes of tempo are eased, and when the work ends the
/// logo carries on to the end of its cycle and stops there.
struct ProviderLogoMotion {
    /// Seconds to take up most of a new tempo.
    private static let easing = 0.5
    /// How firmly the last cycle is pulled to its end (a critically damped spring's frequency).
    private static let settling = 3.0

    private(set) var cycle = 0.0
    /// Cycles a second.
    private(set) var rate = 0.0
    /// 0 at rest, 1 once under way: scales the parts of a gesture that aren't turning.
    private(set) var amount = 0.0
    private var restCycle: Double?

    var isAtRest: Bool { cycle == 0 && rate == 0 && amount == 0 }

    /// The share of a gesture's tempo for what the session is doing.
    static func pace(_ activity: ActivityState) -> Double {
        switch activity {
        case .waiting: 0.35
        case .thinking: 0.6
        case .responding: 0.8
        case .executing: 1.0
        }
    }

    /// Advances by `dt` seconds towards `targetRate` cycles a second, or to rest if nil.
    mutating func step(_ dt: Double, targetRate: Double?) {
        guard dt > 0 else { return }
        let share = 1 - exp(-dt / Self.easing)
        if let targetRate {
            restCycle = nil
            rate += (targetRate - rate) * share
            amount += (1 - amount) * share
            cycle += rate * dt
            return
        }
        guard !isAtRest else { return }
        // Far enough ahead to slow down without running past it and back.
        let end = restCycle ?? (cycle + rate / Self.settling).rounded(.up)
        restCycle = end
        let offset = cycle - end
        let pull = rate + Self.settling * offset
        let decay = exp(-Self.settling * dt)
        cycle = end + (offset + pull * dt) * decay
        rate = (rate - Self.settling * pull * dt) * decay
        amount -= amount * share
        if abs(cycle - end) < 0.002, abs(rate) < 0.01, amount < 0.01 {
            self = ProviderLogoMotion()
        }
    }
}

/// A provider's logo that moves while its model works. Decorative like `ProviderLogoView`:
/// the live heading says what is going on, so this one holds still under Reduce Motion.
struct LiveProviderLogo: View {
    let logo: ProviderLogo
    let size: CGFloat
    let isDark: Bool
    /// Nil while nothing is running or the session waits on the user.
    let activity: ActivityState?
    var needsAttention = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.pcodeWindowOnScreen) private var onScreen
    /// The strip's hidden copy, which only measures.
    @Environment(\.pcodeStripMeasuring) private var measuring

    var body: some View {
        LiveProviderLogoRepresentable(
            logo: logo, isDark: isDark, activity: reduceMotion || measuring ? nil : activity,
            needsAttention: needsAttention, onScreen: onScreen)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }

    /// What the logo shows for a session's phase. A retry still moves; a failed host, which can
    /// leave an unsent message behind it, does not. While the transcript's own spinner is in
    /// view the logo keeps to its calmest pace, so the two don't compete.
    static func activity(phase: String, isRunning: Bool, headingInView: Bool) -> ActivityState? {
        guard isRunning, !ActivityState.needsInput(phase),
              phase != ComposerSession.phaseLabel(.failed("")) else { return nil }
        return headingInView ? .waiting : ActivityState.classify(phase)
    }
}

private struct LiveProviderLogoRepresentable: NSViewRepresentable {
    let logo: ProviderLogo
    let isDark: Bool
    let activity: ActivityState?
    let needsAttention: Bool
    let onScreen: Bool

    func makeNSView(context: Context) -> LiveProviderLogoNSView { LiveProviderLogoNSView() }

    func updateNSView(_ view: LiveProviderLogoNSView, context: Context) {
        view.update(
            logo: logo, isDark: isDark, activity: activity, needsAttention: needsAttention, onScreen: onScreen)
    }

    static func dismantleNSView(_ view: LiveProviderLogoNSView, coordinator: ()) { view.teardown() }
}

/// Moves one bitmap layer by its transform, so a frame costs no drawing and no SwiftUI update.
/// Subscribes to the shared clock only while there is motion to show.
final class LiveProviderLogoNSView: NSView {
    /// Clear space around the bitmap, which keeps the logo's edges smooth as it turns.
    private static let margin: CGFloat = 1

    private let logoLayer = CALayer()
    /// The logo's shape in amber, laid over it. Its opacity fades by Core Animation's default.
    private let attentionLayer = CALayer()
    private var logo: ProviderLogo?
    private var isDark = false
    private var activity: ActivityState?
    private var onScreen = true
    private(set) var motion = ProviderLogoMotion()

    private weak var monitor: WindowActivityMonitor?
    private var monitorToken: UUID?
    private var clockToken: UUID?
    private var windowState: WindowActivityState = .hidden
    private var lastTick: CFTimeInterval?

    var isTicking: Bool { clockToken != nil }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        attentionLayer.opacity = 0
        logoLayer.addSublayer(attentionLayer)
        layer?.addSublayer(logoLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var showsAttention: Bool { attentionLayer.opacity > 0 }

    func update(
        logo: ProviderLogo, isDark: Bool, activity: ActivityState?, needsAttention: Bool = false, onScreen: Bool
    ) {
        let redraws = logo != self.logo || isDark != self.isDark
        self.logo = logo
        self.isDark = isDark
        self.activity = activity
        self.onScreen = onScreen
        if redraws { redraw() }
        let opacity: Float = needsAttention ? 1 : 0
        if attentionLayer.opacity != opacity { attentionLayer.opacity = opacity }
        syncClock()
    }

    func teardown() {
        if let monitorToken { monitor?.removeObserver(monitorToken) }
        monitor = nil
        monitorToken = nil
        windowState = .hidden
        syncClock()
    }

    override func layout() {
        super.layout()
        redraw()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        teardown()
        guard let window else { return }
        let next = WindowActivityMonitor.forWindow(window)
        monitor = next
        monitorToken = next.addObserver(owner: self) { [weak self] state in
            self?.windowState = state
            self?.syncClock()
        }
        redraw()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        redraw()
    }

    private func syncClock() {
        let tier = onScreen ? windowState : .hidden
        guard tier.isVisible, activity != nil || !motion.isAtRest else {
            if let clockToken { SharedFrameClock.shared.unsubscribe(clockToken) }
            clockToken = nil
            lastTick = nil
            return
        }
        if let clockToken {
            SharedFrameClock.shared.updateTier(tier, for: clockToken)
        } else {
            clockToken = SharedFrameClock.shared.subscribe(owner: self, tier: tier) { [weak self] now in
                self?.tick(now)
            }
        }
    }

    func tick(_ now: CFTimeInterval) {
        guard let logo else { return }
        // A stalled main thread resumes the motion rather than skipping ahead.
        let dt = min(0.25, max(0, now - (lastTick ?? now)))
        lastTick = now
        let tempo = ProviderLogoGesture(logo).tempo
        motion.step(dt, targetRate: activity.map { tempo * ProviderLogoMotion.pace($0) })
        applyPose()
        if motion.isAtRest { syncClock() }
    }

    private func applyPose() {
        guard let logo else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        logoLayer.transform = ProviderLogoGesture(logo).transform(
            cycle: motion.cycle, amount: motion.amount, size: bounds.width)
        CATransaction.commit()
    }

    private func redraw() {
        guard let logo, bounds.width > 1, bounds.height > 1 else { return }
        let scale = DisplayScale.of(self)
        let side = bounds.insetBy(dx: -Self.margin, dy: -Self.margin).size
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        logoLayer.bounds = CGRect(origin: .zero, size: side)
        logoLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        logoLayer.contentsScale = scale
        // The black-and-white logos take the color of the provider's name beside them.
        logoLayer.contents = Self.image(logo, size: side, scale: scale, isDark: isDark, templateTint: .secondaryLabelColor)
        let amber = ActivityState.attentionColors(isLight: !isDark).primary
        attentionLayer.frame = logoLayer.bounds
        attentionLayer.contentsScale = scale
        attentionLayer.contents = Self.image(
            logo, size: side, scale: scale, isDark: isDark, tint: NSColor(cgColor: amber.cgColor()))
        CATransaction.commit()
        applyPose()
    }

    /// `tint` recolors any logo, `templateTint` only one without colors of its own.
    private static func image(
        _ logo: ProviderLogo, size: CGSize, scale: CGFloat, isDark: Bool, tint: NSColor? = nil,
        templateTint: NSColor? = nil
    ) -> CGImage? {
        guard let art = NSImage(named: logo.assetName), art.size.width > 0, art.size.height > 0,
              let context = CGContext(
                data: nil, width: Int((size.width * scale).rounded()), height: Int((size.height * scale).rounded()),
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.scaleBy(x: scale, y: scale)
        context.interpolationQuality = .high
        let whole = CGRect(origin: .zero, size: size)
        let box = whole.insetBy(dx: margin, dy: margin)
        let fit = min(box.width / art.size.width, box.height / art.size.height)
        let drawn = CGSize(width: art.size.width * fit, height: art.size.height * fit)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        art.draw(in: CGRect(
            x: box.midX - drawn.width / 2, y: box.midY - drawn.height / 2,
            width: drawn.width, height: drawn.height))
        if let color = tint ?? (art.isTemplate ? templateTint : nil) {
            NSAppearance(named: isDark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
                context.setBlendMode(.sourceIn)
                context.setFillColor(color.cgColor)
                context.fill(whole)
            }
        }
        return context.makeImage()
    }
}
