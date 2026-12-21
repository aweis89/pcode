import AppKit
import QuartzCore
import SwiftUI

/// High-level visual state for the adaptive morphing activity indicator.
enum PCodeActivityState: Int, CaseIterable, Equatable {
    case waiting = 0
    case thinking = 1
    case executing = 2
    case responding = 3

    var label: String {
        switch self {
        case .waiting: return "Waiting"
        case .thinking: return "Thinking"
        case .executing: return "Executing"
        case .responding: return "Responding"
        }
    }

    /// Classify a status strip phase string into one of the four visual states.
    static func classify(_ rawPhase: String) -> PCodeActivityState {
        let phase = rawPhase
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if phase.isEmpty { return .thinking }

        if phase.hasPrefix("responding") || phase.hasPrefix("streaming") {
            return .responding
        }

        // Check command-execution phrases before `.waiting`'s generic `"starting"` / `"waiting"` prefixes.
        if phase.hasPrefix("starting command")
            || phase.hasPrefix("waiting on command")
            || phase.hasPrefix("waiting for command")
            || phase.hasPrefix("running")
            || phase.hasPrefix("checking")
            || phase.hasPrefix("stopping command")
            || phase.hasPrefix("delegating")
            || phase.hasPrefix("reading")
            || phase.hasPrefix("writing")
            || phase.hasPrefix("editing")
            || phase.hasPrefix("searching")
            || phase.hasPrefix("finding")
            || phase.hasPrefix("working")
            || phase.hasPrefix("executing")
            || phase.hasPrefix("building")
            || phase.hasPrefix("testing")
            || phase.hasPrefix("preparing")
            || phase.hasPrefix("cleaning")
            || phase.hasPrefix("merging")
            || phase.hasPrefix("removing")
            || phase.hasPrefix("finishing")
        {
            return .executing
        }

        if phase.hasPrefix("waiting")
            || phase.hasPrefix("starting")
            || phase.hasPrefix("resuming")
            || phase.hasPrefix("reconnect")
            || phase.hasPrefix("retrying")
            || phase.hasPrefix("recreating")
            || phase.hasPrefix("connecting")
            || phase.hasPrefix("initializing")
            || phase.hasPrefix("loading")
            || phase.hasPrefix("enabling")
            || phase.hasPrefix("signing")
            || phase.hasPrefix("session host")
        {
            return .waiting
        }

        return .thinking
    }

    /// Parallel work shares the executing motion, with a pair of satellites in the strip.
    static func isParallel(_ phase: String) -> Bool {
        phase.hasPrefix("Working with ") && (phase.hasSuffix(" agent") || phase.hasSuffix(" agents"))
            || phase.hasPrefix("Running ") && phase.hasSuffix(" tools")
    }

    /// Sub-agent delegation or active worker coordination, distinct from local command execution.
    static func isDelegating(_ rawPhase: String) -> Bool {
        let phase = rawPhase
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if phase.hasPrefix("delegating") { return true }
        return phase.hasPrefix("working with ")
            && (phase.hasSuffix(" agent") || phase.hasSuffix(" agents"))
    }

    static func needsInput(_ phase: String) -> Bool {
        let lower = phase.lowercased()
        return lower.hasPrefix("waiting for trust") || lower.hasPrefix("waiting for approval")
            || lower.hasPrefix("waiting for input") || lower.hasPrefix("waiting for user")
    }

    /// Whether the phase signals a stall, retry, or user-attention condition
    /// that benefits from a warm amber accent shift.
    static func isAttention(_ rawPhase: String) -> Bool {
        let phase = rawPhase
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return phase.hasPrefix("retrying")
            || needsInput(phase)
            || phase.hasPrefix("session host failed")
            || phase.contains("failed")
    }

    /// The amber pair a morphing spinner's palette shifts to while `isAttention`.
    static func attentionColors(isLight: Bool) -> (primary: PCodeGyroSpinner.RGB, secondary: PCodeGyroSpinner.RGB) {
        isLight
            ? (PCodeGyroSpinner.RGB(r: 0.84, g: 0.46, b: 0.04), PCodeGyroSpinner.RGB(r: 0.92, g: 0.62, b: 0.12))
            : (PCodeGyroSpinner.RGB(r: 0.98, g: 0.67, b: 0.18), PCodeGyroSpinner.RGB(r: 0.99, g: 0.85, b: 0.44))
    }
}

/// Critically-damped state blender with transition dwell debounce so rapid tool
/// bursts do not strobe while genuine state changes morph fluidly over ~400ms.
struct PCodeActivityMorphEngine: Equatable {
    static let stateCount = PCodeActivityState.allCases.count
    static let dwellSeconds: Double = 0.20
    static let springOmega: Double = 10.5
    static let maxStepDT: Double = 0.08
    /// Gap longer than this implies the animation clock was paused (e.g. window
    /// covered/offscreen); snap cleanly instead of replaying a stale state.
    static let resumeSnapGap: Double = 0.60

    private(set) var weights: [Double]
    private(set) var velocities: [Double]
    private(set) var attentionWeight: Double
    private(set) var attentionVelocity: Double
    private(set) var delegatingWeight: Double
    private(set) var delegatingVelocity: Double
    private(set) var settledTarget: PCodeActivityState
    private(set) var pendingTarget: PCodeActivityState?
    private(set) var pendingSince: Double?
    private(set) var lastTime: Double?

    init(
        initial: PCodeActivityState = .thinking,
        attention: Bool = false,
        delegating: Bool = false
    ) {
        var w = Array(repeating: 0.0, count: Self.stateCount)
        w[initial.rawValue] = 1.0
        self.weights = w
        self.velocities = Array(repeating: 0.0, count: Self.stateCount)
        self.attentionWeight = attention ? 1.0 : 0.0
        self.attentionVelocity = 0.0
        self.delegatingWeight = delegating ? 1.0 : 0.0
        self.delegatingVelocity = 0.0
        self.settledTarget = initial
        self.pendingTarget = nil
        self.pendingSince = nil
        self.lastTime = nil
    }

    func weight(for state: PCodeActivityState) -> Double {
        weights[state.rawValue]
    }

    /// Peaks near 1.0 at the midpoint of a transition and settles at 0.0 when steady.
    var morphEnergy: Double {
        let peak = weights.max() ?? 1.0
        return max(0.0, min(1.0, 2.0 * (1.0 - peak)))
    }

    mutating func step(
        rawTarget: PCodeActivityState,
        attention: Bool,
        delegating: Bool = false,
        at time: Double,
        paused: Bool = false,
        dwellSeconds: Double = Self.dwellSeconds
    ) {
        let shouldSnap: Bool
        if let prev = lastTime {
            shouldSnap = paused || (time - prev) >= Self.resumeSnapGap
        } else {
            shouldSnap = true
        }

        if shouldSnap {
            // Snap cleanly on first paint, while paused offscreen, or after a
            // long pause so stale formations never flash on reveal.
            weights = Array(repeating: 0.0, count: Self.stateCount)
            weights[rawTarget.rawValue] = 1.0
            velocities = Array(repeating: 0.0, count: Self.stateCount)
            attentionWeight = attention ? 1.0 : 0.0
            attentionVelocity = 0.0
            delegatingWeight = delegating ? 1.0 : 0.0
            delegatingVelocity = 0.0
            settledTarget = rawTarget
            pendingTarget = nil
            pendingSince = nil
            lastTime = time
            return
        }

        let prev = lastTime!

        if time < prev {
            // Guard against wall-clock jumps backwards (e.g. NTP adjustment).
            if pendingTarget != nil {
                pendingSince = time
            }
        }
        let dt = max(0.0, min(time - prev, Self.maxStepDT))
        lastTime = time

        // Commit `.responding` and attention states immediately so streaming and
        // retries feel instant; debounce other transitions briefly so fast tool
        // bursts don't flicker. When the caller already stabilized the phase
        // (`dwellSeconds <= 0`), morph on the same frame the label commits.
        if rawTarget == settledTarget {
            pendingTarget = nil
            pendingSince = nil
        } else if dwellSeconds <= 0 || rawTarget == .responding || attention {
            settledTarget = rawTarget
            pendingTarget = nil
            pendingSince = nil
        } else if pendingTarget == rawTarget, let since = pendingSince {
            if time - since >= dwellSeconds {
                settledTarget = rawTarget
                pendingTarget = nil
                pendingSince = nil
            }
        } else {
            pendingTarget = rawTarget
            pendingSince = time
        }

        guard dt > 0 else { return }

        let omega = Self.springOmega
        let expTerm = exp(-omega * dt)

        // Update the sub-agent blend only while settled on and targeting executing:
        // hold during dwell out of executing so leaving `Working with N agents` never
        // flashes `>_`, snap before executing becomes visible, and spring smoothly
        // when switching between command and sub-agent.
        if settledTarget == .executing && rawTarget == .executing {
            let delTarget = delegating ? 1.0 : 0.0
            if weights[PCodeActivityState.executing.rawValue] < 0.01 {
                delegatingWeight = delTarget
                delegatingVelocity = 0.0
            } else {
                let (nextDel, nextDelV) = Self.springStep(
                    x: delegatingWeight,
                    v: delegatingVelocity,
                    target: delTarget,
                    omega: omega,
                    dt: dt,
                    expTerm: expTerm
                )
                delegatingWeight = max(0.0, min(1.0, nextDel))
                delegatingVelocity = nextDelV
            }
        } else {
            delegatingVelocity = 0.0
        }

        var sum = 0.0
        for i in 0..<Self.stateCount {
            let target = (i == settledTarget.rawValue) ? 1.0 : 0.0
            let (nextX, nextV) = Self.springStep(
                x: weights[i],
                v: velocities[i],
                target: target,
                omega: omega,
                dt: dt,
                expTerm: expTerm
            )
            let clamped = max(0.0, nextX)
            weights[i] = clamped
            velocities[i] = nextV
            sum += clamped
        }

        if sum > 1e-6 {
            let inv = 1.0 / sum
            for i in 0..<Self.stateCount {
                weights[i] *= inv
            }
        } else {
            weights = Array(repeating: 0.0, count: Self.stateCount)
            weights[settledTarget.rawValue] = 1.0
        }

        let attnTarget = attention ? 1.0 : 0.0
        let (nextAttn, nextAttnV) = Self.springStep(
            x: attentionWeight,
            v: attentionVelocity,
            target: attnTarget,
            omega: omega,
            dt: dt,
            expTerm: expTerm
        )
        attentionWeight = max(0.0, min(1.0, nextAttn))
        attentionVelocity = nextAttnV
    }

    private static func springStep(
        x: Double,
        v: Double,
        target: Double,
        omega: Double,
        dt: Double,
        expTerm: Double
    ) -> (Double, Double) {
        let y0 = x - target
        let c = v + omega * y0
        let y1 = (y0 + c * dt) * expTerm
        let v1 = (v - c * omega * dt) * expTerm
        return (target + y1, v1)
    }
}

/// Entry debounce and minimum display hold for the status strip's phase text and
/// elapsed clock.
///
/// Fast commands (under `entryDebounceSeconds`) never flash onto the status line,
/// and once a non-urgent phase commits it stays readable for at least
/// `minHoldSeconds` so a 250ms command does not appear for a single frame and vanish.
/// Turn start/end, leaving `"Starting"`, `Responding`, and attention/retry phases
/// bypass both timers so real progress and errors stay immediate.
struct PCodeStatusPhaseStabilizer: Equatable, Sendable {
    static let entryDebounceSeconds: TimeInterval = 0.22
    static let minHoldSeconds: TimeInterval = 0.50

    let entryDebounceSeconds: TimeInterval
    let minHoldSeconds: TimeInterval

    private(set) var isActive: Bool = false
    private(set) var displayedPhase: String = ""
    /// When the displayed phase actually began (its pending arrival time when
    /// committed after debounce, or commit time when committed immediately).
    private(set) var phaseStartedAt: Date?
    /// When `displayedPhase` became visible on screen, for enforcing `minHoldSeconds`.
    private(set) var committedAt: Date?
    private(set) var pendingPhase: String?
    private(set) var pendingSince: Date?

    init(
        entryDebounceSeconds: TimeInterval = Self.entryDebounceSeconds,
        minHoldSeconds: TimeInterval = Self.minHoldSeconds
    ) {
        self.entryDebounceSeconds = max(0, entryDebounceSeconds)
        self.minHoldSeconds = max(0, minHoldSeconds)
    }

    /// Phases that should never wait behind debounce or a previous phase's hold.
    static func isImmediate(_ phase: String) -> Bool {
        PCodeActivityState.classify(phase) == .responding
            || PCodeActivityState.isAttention(phase)
    }

    /// Startup labels that should yield immediately once real turn work begins.
    /// Excludes `"Starting command"`, which classifies as `.executing`.
    static func isStartup(_ phase: String) -> Bool {
        if phase == PCodeComposerStatus.startupPhase { return true }
        guard PCodeActivityState.classify(phase) == .waiting else { return false }
        let lower = phase.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.hasPrefix("starting ") || lower.hasPrefix("resuming ")
    }

    /// Displayed phases that should clear immediately when a new phase arrives.
    static func shouldLeaveImmediately(_ phase: String) -> Bool {
        phase.isEmpty || isStartup(phase) || PCodeActivityState.isAttention(phase)
    }

    /// The exact wall-clock deadline for the currently pending transition, if any.
    var nextCommitDeadline: Date? {
        guard isActive, pendingPhase != nil, let since = pendingSince else { return nil }
        let committed = committedAt ?? since
        return max(
            since.addingTimeInterval(entryDebounceSeconds),
            committed.addingTimeInterval(minHoldSeconds)
        )
    }

    /// Feed the latest raw status into the stabilizer. Returns the delay until the
    /// next pending commit should be checked with `tick(at:)`, or `nil` when settled.
    @discardableResult
    mutating func update(active: Bool, phase rawPhase: String, at now: Date) -> TimeInterval? {
        guard active else {
            isActive = false
            displayedPhase = ""
            phaseStartedAt = nil
            committedAt = nil
            pendingPhase = nil
            pendingSince = nil
            return nil
        }

        guard isActive else {
            isActive = true
            displayedPhase = rawPhase
            phaseStartedAt = now
            committedAt = now
            pendingPhase = nil
            pendingSince = nil
            return nil
        }

        // Guard against backward wall-clock jumps (e.g. NTP adjustment).
        if let committed = committedAt, now < committed {
            committedAt = now
        }
        if let started = phaseStartedAt, now < started {
            phaseStartedAt = now
        }
        if let since = pendingSince, now < since {
            pendingSince = now
        }

        if rawPhase == displayedPhase {
            pendingPhase = nil
            pendingSince = nil
            return nil
        }

        let immediate = Self.isImmediate(rawPhase) || Self.shouldLeaveImmediately(displayedPhase)
        if immediate {
            displayedPhase = rawPhase
            phaseStartedAt = now
            committedAt = now
            pendingPhase = nil
            pendingSince = nil
            return nil
        }

        if pendingPhase != rawPhase {
            pendingPhase = rawPhase
            pendingSince = now
        }

        let since = pendingSince ?? now
        let committed = committedAt ?? now
        let deadline = max(
            since.addingTimeInterval(entryDebounceSeconds),
            committed.addingTimeInterval(minHoldSeconds)
        )
        let remaining = deadline.timeIntervalSince(now)
        if remaining <= 1e-6 {
            displayedPhase = rawPhase
            phaseStartedAt = since
            committedAt = now
            pendingPhase = nil
            pendingSince = nil
            return nil
        }
        return remaining
    }

    /// Re-evaluate any pending transition at `now` (called when the scheduled timer fires).
    @discardableResult
    mutating func tick(at now: Date) -> TimeInterval? {
        guard isActive, let pending = pendingPhase else { return nil }
        return update(active: true, phase: pending, at: now)
    }
}

/// Unified 10-particle 3D activity indicator that morphs seamlessly between states:
/// - Waiting: calm breathing orbital halo (amber beacon on retries / trust waits)
/// - Thinking: full-height 3D counter-precessing gyroscope with luminous comet wakes
/// - Executing: tumbling 3D wireframe octahedron with a spinning inner core
/// - Responding: flowing 3D DNA helix with delicate base-pair rungs
struct PCodeMorphSpinner: View {
    let phase: String
    let primary: Color
    let secondary: Color
    let isLight: Bool
    var phaseStabilized: Bool = false

    @Environment(\.pcodeWindowOnScreen) private var onScreen

    var body: some View {
        PCodeMorphSpinnerRepresentable(
            rawTarget: PCodeActivityState.classify(phase),
            attention: PCodeActivityState.isAttention(phase),
            baseC1: PCodeGyroSpinner.RGB(primary, isLight: isLight),
            baseC2: PCodeGyroSpinner.RGB(secondary, isLight: isLight),
            isLight: isLight,
            phaseStabilized: phaseStabilized,
            environmentOnScreen: onScreen
        )
        .accessibilityHidden(true)
    }
}

private struct PCodeMorphSpinnerRepresentable: NSViewRepresentable {
    let rawTarget: PCodeActivityState
    let attention: Bool
    let baseC1: PCodeGyroSpinner.RGB
    let baseC2: PCodeGyroSpinner.RGB
    let isLight: Bool
    let phaseStabilized: Bool
    let environmentOnScreen: Bool

    func makeNSView(context: Context) -> PCodeMorphSpinnerNSView {
        let view = PCodeMorphSpinnerNSView()
        view.update(
            rawTarget: rawTarget,
            attention: attention,
            baseC1: baseC1,
            baseC2: baseC2,
            isLight: isLight,
            phaseStabilized: phaseStabilized,
            environmentOnScreen: environmentOnScreen
        )
        return view
    }

    func updateNSView(_ nsView: PCodeMorphSpinnerNSView, context: Context) {
        nsView.update(
            rawTarget: rawTarget,
            attention: attention,
            baseC1: baseC1,
            baseC2: baseC2,
            isLight: isLight,
            phaseStabilized: phaseStabilized,
            environmentOnScreen: environmentOnScreen
        )
    }

    static func dismantleNSView(_ nsView: PCodeMorphSpinnerNSView, coordinator: ()) {
        nsView.teardown()
    }
}

/// AppKit `CALayer`-backed host for `PCodeMorphSpinner`.
///
/// Driven by `PCodeSharedFrameClock` calling `setNeedsDisplay()` on the small 28×22 layer
/// so zero SwiftUI `TimelineView` ticks or root `NSHostingView.layout()` cycles occur.
final class PCodeMorphSpinnerNSView: NSView {
    private let spinnerLayer = PCodeMorphSpinnerLayer()
    private weak var monitor: PCodeWindowActivityMonitor?
    private var monitorToken: UUID?
    private var clockToken: UUID?

    private var windowState: PCodeWindowActivityState = .hidden
    private var environmentOnScreen = true

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        // Inherits `isFlipped = true` from the view's backing layer so `contentsAreFlipped()`
        // stays true and `PCodeMorphSpinnerLayer.draw(in:)` receives y-down coordinates.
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
        rawTarget: PCodeActivityState,
        attention: Bool,
        baseC1: PCodeGyroSpinner.RGB,
        baseC2: PCodeGyroSpinner.RGB,
        isLight: Bool,
        phaseStabilized: Bool,
        environmentOnScreen: Bool
    ) {
        let visualChanged =
            spinnerLayer.rawTarget != rawTarget
            || spinnerLayer.attention != attention
            || spinnerLayer.isLight != isLight
            || spinnerLayer.phaseStabilized != phaseStabilized
            || spinnerLayer.baseC1.r != baseC1.r
            || spinnerLayer.baseC1.g != baseC1.g
            || spinnerLayer.baseC1.b != baseC1.b
            || spinnerLayer.baseC2.r != baseC2.r
            || spinnerLayer.baseC2.g != baseC2.g
            || spinnerLayer.baseC2.b != baseC2.b

        spinnerLayer.rawTarget = rawTarget
        spinnerLayer.attention = attention
        spinnerLayer.baseC1 = baseC1
        spinnerLayer.baseC2 = baseC2
        spinnerLayer.isLight = isLight
        spinnerLayer.phaseStabilized = phaseStabilized

        self.environmentOnScreen = environmentOnScreen
        syncClock()

        if visualChanged || !spinnerLayer.hasDrawnOnce {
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
        let scale = PCodeDisplayScale.of(self)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        spinnerLayer.contentsScale = scale
        CATransaction.commit()
    }

    private func effectiveTier() -> PCodeWindowActivityState {
        guard environmentOnScreen else { return .hidden }
        return windowState
    }

    private func syncClock() {
        let tier = effectiveTier()
        spinnerLayer.isPaused = (tier == .hidden)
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

/// CoreGraphics `CALayer` drawing the 10-particle 3D morphing activity indicator.
final class PCodeMorphSpinnerLayer: CALayer {
    private static let white = PCodeGyroSpinner.RGB(r: 1, g: 1, b: 1)
    private static let particleCount = 10
    private static let perspectiveK = 0.16

    // Octahedron edges indexing into the 6 vertex particles (indices 2...7):
    // 2 = top pole, 3 = bottom pole, 4..7 = equatorial square.
    private static let octaEdges: [(Int, Int)] = [
        (2, 4), (2, 5), (2, 6), (2, 7),
        (3, 4), (3, 5), (3, 6), (3, 7),
        (4, 5), (5, 6), (6, 7), (7, 4),
    ]

    private struct Particle3D {
        var x: Double = 0
        var y: Double = 0
        var z: Double = 0
        var radius: Double = 0
        var alpha: Double = 0
        var colorMix: Double = 0.5
        var glow: Double = 0
        var specular: Double = 0
    }

    private enum DrawItem {
        case segment(ax: Double, ay: Double, bx: Double, by: Double, width: Double, color: CGColor)
        case disc(
            x: Double,
            y: Double,
            radius: Double,
            rgb: PCodeGyroSpinner.RGB,
            alpha: Double,
            specular: Double,
            glow: Double
        )
    }

    var rawTarget: PCodeActivityState = .thinking
    var attention: Bool = false
    var baseC1 = PCodeGyroSpinner.RGB(r: 0.35, g: 0.65, b: 0.95)
    var baseC2 = PCodeGyroSpinner.RGB(r: 0.65, g: 0.45, b: 0.95)
    var isLight: Bool = false
    var phaseStabilized: Bool = false
    var isPaused: Bool = false
    var renderTimestamp: CFTimeInterval = CFAbsoluteTimeGetCurrent()
    private(set) var hasDrawnOnce: Bool = false

    private var engine = PCodeActivityMorphEngine()

    override func draw(in ctx: CGContext) {
        let size = bounds.size
        guard size.width > 0.5, size.height > 0.5 else { return }
        hasDrawnOnce = true

        let now = renderTimestamp
        let t = now

        engine.step(
            rawTarget: rawTarget,
            attention: attention,
            at: now,
            paused: isPaused,
            dwellSeconds: phaseStabilized ? 0 : PCodeActivityMorphEngine.dwellSeconds
        )

        let (attnC1, attnC2) = PCodeActivityState.attentionColors(isLight: isLight)
        let wWait = engine.weight(for: .waiting)
        let wThink = engine.weight(for: .thinking)
        let wExec = engine.weight(for: .executing)
        let wResp = engine.weight(for: .responding)
        let wAttn = engine.attentionWeight
        let energy = engine.morphEnergy

        let c1 = baseC1.mixed(with: attnC1, t: wAttn)
        let c2 = baseC2.mixed(with: attnC2, t: wAttn)

        let scale = Double(size.height) * 0.5
        let cx = Double(size.width) * 0.5
        let cy = Double(size.height) * 0.5

        func project(_ x: Double, _ y: Double, _ z: Double) -> (sx: Double, sy: Double, p: Double) {
            let p = 1.0 / (1.0 - max(-1.2, min(1.2, z)) * Self.perspectiveK)
            return (cx + x * scale * p, cy + y * scale * p, p)
        }

        let waitP = wWait > 0.001 ? Self.waitingParticles(t: t, attention: wAttn) : nil
        let thinkP = wThink > 0.001 ? Self.thinkingParticles(t: t) : nil
        let execP = wExec > 0.001 ? Self.executingParticles(t: t) : nil
        let respP = wResp > 0.001 ? Self.respondingParticles(t: t) : nil

        let swirlAngle = energy * 0.58
        let cosS = cos(swirlAngle)
        let sinS = sin(swirlAngle)

        var blended = Array(repeating: Particle3D(), count: Self.particleCount)
        for i in 0..<Self.particleCount {
            var p = Particle3D()
            if let arr = waitP { Self.accumulate(&p, arr[i], weight: wWait) }
            if let arr = thinkP { Self.accumulate(&p, arr[i], weight: wThink) }
            if let arr = execP { Self.accumulate(&p, arr[i], weight: wExec) }
            if let arr = respP { Self.accumulate(&p, arr[i], weight: wResp) }

            if swirlAngle > 0.001 {
                let rx = p.x * cosS - p.y * sinS
                let ry = p.x * sinS + p.y * cosS
                p.x = rx
                p.y = ry
            }
            blended[i] = p
        }

        var items: [(z: Double, item: DrawItem)] = []
        items.reserveCapacity(96)

        // 1. Waiting: delicate tilted orbital halo track.
        if wWait > 0.015 {
            let slow = (t.truncatingRemainder(dividingBy: 4.6) / 4.6) * (2.0 * .pi)
            let breath = 0.5 + 0.5 * sin((t.truncatingRemainder(dividingBy: 2.8) / 2.8) * (2.0 * .pi))
            let r = (0.56 + 0.05 * breath) * (0.78 + 0.22 * wWait)
            let tiltX = 0.78
            let roll = 0.26 * sin(slow)
            let steps = 32
            let trackCol = c1.mixed(with: c2, t: 0.5)
            var prev = Self.orbitPoint(theta: 0, radius: r, yaw: slow, tiltX: tiltX, roll: roll)
            for step in 1...steps {
                let theta = (Double(step) / Double(steps)) * (2.0 * .pi)
                let next = Self.orbitPoint(theta: theta, radius: r, yaw: slow, tiltX: tiltX, roll: roll)
                let zm = 0.5 * (prev.z + next.z)
                let depth = 0.5 + 0.5 * max(-1.0, min(1.0, zm))
                let aProj = project(prev.x, prev.y, prev.z)
                let bProj = project(next.x, next.y, next.z)
                let width = (0.026 + 0.018 * depth) * scale * 0.5 * (aProj.p + bProj.p)
                let alpha = (0.08 + 0.16 * depth) * wWait
                items.append((
                    zm - 0.02,
                    .segment(
                        ax: aProj.sx, ay: aProj.sy,
                        bx: bProj.sx, by: bProj.sy,
                        width: width,
                        color: trackCol.cachedCGColor(opacity: alpha)
                    )
                ))
                prev = next
            }
        }

        // 2. Thinking: dual counter-precessing 3D gyroscope rings (blooming open with wThink).
        if wThink > 0.015 {
            let ang = (t.truncatingRemainder(dividingBy: 2.8) / 2.8) * (2.0 * .pi)
            let ringRadius = 0.78 * (0.70 + 0.30 * wThink)
            let steps = 32
            let rings: [(PCodeGyroSpinner.RGB, Double, Double, Double)] = [
                (c1, ang, 0.92, 0.38),
                (c2, -ang + 0.8, 1.02, -0.58),
            ]
            for (col, yaw, tiltX, roll) in rings {
                var prev = Self.orbitPoint(theta: 0, radius: ringRadius, yaw: yaw, tiltX: tiltX, roll: roll)
                for step in 1...steps {
                    let theta = (Double(step) / Double(steps)) * (2.0 * .pi)
                    let next = Self.orbitPoint(theta: theta, radius: ringRadius, yaw: yaw, tiltX: tiltX, roll: roll)
                    let zm = 0.5 * (prev.z + next.z)
                    let depth = 0.5 + 0.5 * max(-1.0, min(1.0, zm))
                    let aProj = project(prev.x, prev.y, prev.z)
                    let bProj = project(next.x, next.y, next.z)
                    let width = (0.048 + 0.052 * depth) * scale * 0.5 * (aProj.p + bProj.p)
                    let alpha = (0.22 + 0.76 * pow(depth, 1.25)) * wThink
                    items.append((
                        zm,
                        .segment(
                            ax: aProj.sx, ay: aProj.sy,
                            bx: bProj.sx, by: bProj.sy,
                            width: width,
                            color: col.cachedCGColor(opacity: alpha)
                        )
                    ))
                    prev = next
                }
            }
        }

        // 3. Executing: 12 crisp 3D octahedron edges connecting the ACTUAL morphed vertex beads (2...7).
        if wExec > 0.015 {
            for (u, v) in Self.octaEdges {
                let pu = blended[u]
                let pv = blended[v]
                let zm = 0.5 * (pu.z + pv.z)
                let depth = 0.5 + 0.5 * max(-1.0, min(1.0, zm))
                let aProj = project(pu.x, pu.y, pu.z)
                let bProj = project(pv.x, pv.y, pv.z)
                let mixT: Double
                if u == 2 || v == 2 {
                    mixT = 0.15
                } else if u == 3 || v == 3 {
                    mixT = 0.85
                } else {
                    mixT = 0.5 * (pu.colorMix + pv.colorMix)
                }
                let edgeCol = c1.mixed(with: c2, t: mixT)
                    .lit(0.18 * depth, isLight: isLight)
                let width = (0.042 + 0.044 * depth) * scale * 0.5 * (aProj.p + bProj.p)
                let alpha = (0.24 + 0.74 * depth) * wExec
                items.append((
                    zm - 0.01,
                    .segment(
                        ax: aProj.sx, ay: aProj.sy,
                        bx: bProj.sx, by: bProj.sy,
                        width: width,
                        color: edgeCol.cachedCGColor(opacity: alpha)
                    )
                ))
            }
        }

        // 4. Responding: delicate DNA base-pair rungs connecting each morphed pair (2k, 2k+1).
        if wResp > 0.015 {
            let rungBase = c1.mixed(with: c2, t: 0.5)
            for k in 0..<5 {
                let pa = blended[k * 2]
                let pb = blended[k * 2 + 1]
                let zm = 0.5 * (pa.z + pb.z)
                let depth = 0.5 + 0.5 * max(-1.0, min(1.0, zm))
                let aProj = project(pa.x, pa.y, pa.z)
                let bProj = project(pb.x, pb.y, pb.z)
                let width = (0.032 + 0.018 * depth) * scale
                let alpha = (0.14 + 0.16 * depth) * wResp
                items.append((
                    zm - 0.02,
                    .segment(
                        ax: aProj.sx, ay: aProj.sy,
                        bx: bProj.sx, by: bProj.sy,
                        width: width,
                        color: rungBase.cachedCGColor(opacity: alpha)
                    )
                ))
            }
        }

        // 5. All 10 persistent glossy 3D beads.
        for p in blended {
            guard p.alpha > 0.008, p.radius > 0.005 else { continue }
            let proj = project(p.x, p.y, p.z)
            let depth = 0.5 + 0.5 * max(-1.0, min(1.0, p.z))
            let baseRGB = c1.mixed(with: c2, t: max(0.0, min(1.0, p.colorMix)))
            let litRGB = baseRGB.lit(0.24 * depth, isLight: isLight)
            items.append((
                p.z + 0.04,
                .disc(
                    x: proj.sx,
                    y: proj.sy,
                    radius: p.radius * scale * proj.p,
                    rgb: litRGB,
                    alpha: max(0.0, min(1.0, p.alpha)),
                    specular: p.specular,
                    glow: p.glow
                )
            ))
        }

        items.sort { $0.z < $1.z }

        ctx.setShouldAntialias(true)
        ctx.setAllowsAntialiasing(true)
        ctx.setLineCap(.round)

        for entry in items {
            switch entry.item {
            case let .segment(ax, ay, bx, by, width, color):
                ctx.setLineWidth(width)
                ctx.setStrokeColor(color)
                ctx.beginPath()
                ctx.move(to: CGPoint(x: ax, y: ay))
                ctx.addLine(to: CGPoint(x: bx, y: by))
                ctx.strokePath()

            case let .disc(x, y, radius, rgb, alpha, specular, glow):
                if glow > 0 {
                    let glowR = radius * (isLight ? 1.45 : 1.75)
                    let center = CGPoint(x: x, y: y)
                    if let grad = rgb.cachedFadeGradient(opacity: alpha * glow) {
                        ctx.drawRadialGradient(
                            grad,
                            startCenter: center,
                            startRadius: radius * 0.35,
                            endCenter: center,
                            endRadius: glowR,
                            options: []
                        )
                    }
                }

                let rect = CGRect(
                    x: x - radius,
                    y: y - radius,
                    width: radius * 2,
                    height: radius * 2
                )
                ctx.setFillColor(rgb.cachedCGColor(opacity: alpha))
                ctx.fillEllipse(in: rect)

                if specular > 0 && !isLight {
                    let specR = radius * 0.42
                    let sx = x - radius * 0.28
                    let sy = y - radius * 0.28
                    let specRect = CGRect(
                        x: sx - specR,
                        y: sy - specR,
                        width: specR * 2,
                        height: specR * 2
                    )
                    ctx.setFillColor(Self.white.cachedCGColor(opacity: alpha * specular))
                    ctx.fillEllipse(in: specRect)
                }
            }
        }
    }

    // MARK: - 3D Formations

    private static func accumulate(_ dst: inout Particle3D, _ src: Particle3D, weight w: Double) {
        dst.x += src.x * w
        dst.y += src.y * w
        dst.z += src.z * w
        dst.radius += src.radius * w
        dst.alpha += src.alpha * w
        dst.colorMix += src.colorMix * w
        dst.glow += src.glow * w
        dst.specular += src.specular * w
    }

    private static func orbitPoint(
        theta: Double,
        radius: Double,
        yaw: Double,
        tiltX: Double,
        roll: Double
    ) -> (x: Double, y: Double, z: Double) {
        let x0 = radius * cos(theta)
        let y0 = radius * sin(theta)
        let y1 = y0 * cos(tiltX)
        let z1 = y0 * sin(tiltX)
        let x2 = x0 * cos(yaw) + z1 * sin(yaw)
        let z2 = -x0 * sin(yaw) + z1 * cos(yaw)
        let x3 = x2 * cos(roll) - y1 * sin(roll)
        let y3 = x2 * sin(roll) + y1 * cos(roll)
        return (x3, y3, z2 / max(radius, 1e-6))
    }

    /// Calm breathing orbital constellation (10 particles: 2 concentric core + 8 orbital pearls).
    private static func waitingParticles(t: Double, attention: Double) -> [Particle3D] {
        let slow = (t.truncatingRemainder(dividingBy: 4.6) / 4.6) * (2.0 * .pi)
        // Keep a fixed 2.8s breath period shared with the orbital halo track so
        // attention transitions never divide epoch time by a shifting period or
        // drift the pearls off the track.
        let breath = 0.5 + 0.5 * sin((t.truncatingRemainder(dividingBy: 2.8) / 2.8) * (2.0 * .pi))
        let r = 0.56 + 0.05 * breath
        let tiltX = 0.78
        let roll = 0.26 * sin(slow)

        var out: [Particle3D] = []
        out.reserveCapacity(particleCount)

        // Concentric breathing pearlescent nucleus (0 = soft outer orb, 1 = luminous inner heart).
        out.append(Particle3D(
            x: 0,
            y: 0,
            z: 0,
            radius: 0.165 + (0.042 + 0.03 * attention) * breath,
            alpha: 0.80 + 0.14 * breath,
            colorMix: 0.35,
            glow: 0.36 + 0.12 * attention,
            specular: 0.44
        ))
        out.append(Particle3D(
            x: 0,
            y: 0,
            z: 0.04,
            radius: 0.095 + (0.028 + 0.02 * attention) * breath,
            alpha: 0.72 + 0.22 * breath,
            colorMix: 0.65,
            glow: 0.22,
            specular: 0.52
        ))

        // 8 serene pearls drifting around the tilted orbital halo (2...9).
        for k in 0..<8 {
            let theta = slow + (Double(k) / 8.0) * (2.0 * .pi)
            let pt = orbitPoint(theta: theta, radius: r, yaw: slow, tiltX: tiltX, roll: roll)
            let depth = 0.5 + 0.5 * max(-1.0, min(1.0, pt.z))
            out.append(Particle3D(
                x: pt.x,
                y: pt.y,
                z: pt.z,
                radius: 0.064 + 0.044 * depth,
                alpha: 0.26 + 0.68 * depth,
                colorMix: (k % 2 == 0) ? 0.0 : 1.0,
                glow: 0.20 * depth,
                specular: 0.38 * depth
            ))
        }
        return out
    }

    /// Full-height 3D gyroscope: pulsing core (0, 1) + two hero orbiting beads (2, 3)
    /// with 3 tapering comet-wake satellites trailing each hero along its ring (4...9).
    private static func thinkingParticles(t: Double) -> [Particle3D] {
        let ang = (t.truncatingRemainder(dividingBy: 2.8) / 2.8) * (2.0 * .pi)
        let pulse = 0.5 + 0.5 * sin(ang * 2.0)
        let r = 0.78

        var out = Array(repeating: Particle3D(), count: particleCount)

        // Concentric pulsing luminous core (0 = outer sphere, 1 = inner highlight heart).
        out[0] = Particle3D(
            x: 0,
            y: 0,
            z: 0,
            radius: 0.175 + 0.042 * pulse,
            alpha: 0.88,
            colorMix: 0.5,
            glow: 0.36,
            specular: 0.46
        )
        out[1] = Particle3D(
            x: 0,
            y: 0,
            z: 0.04,
            radius: 0.105 + 0.028 * pulse,
            alpha: 0.74,
            colorMix: 0.35,
            glow: 0.22,
            specular: 0.54
        )

        let trailSteps = [0.0, 0.34, 0.66, 0.96]
        let trailRadii = [1.0, 0.64, 0.44, 0.30]
        let trailAlphas = [1.0, 0.74, 0.48, 0.28]

        // Even slots 2, 4, 6, 8 ride Ring A (primary); odd slots 3, 5, 7, 9 ride Ring B (secondary).
        for k in 0..<4 {
            let thetaA = ang * 2.0 - trailSteps[k]
            let ptA = orbitPoint(theta: thetaA, radius: r, yaw: ang, tiltX: 0.92, roll: 0.38)
            let dA = 0.5 + 0.5 * max(-1.0, min(1.0, ptA.z))
            out[2 + k * 2] = Particle3D(
                x: ptA.x,
                y: ptA.y,
                z: ptA.z,
                radius: (0.102 + 0.064 * dA) * trailRadii[k],
                alpha: (0.40 + 0.60 * dA) * trailAlphas[k],
                colorMix: 0.0,
                glow: (k == 0 ? 0.30 : 0.16) * dA,
                specular: k == 0 ? 0.46 : 0.26
            )

            let thetaB = -ang * 2.0 + 1.5 + trailSteps[k]
            let ptB = orbitPoint(theta: thetaB, radius: r, yaw: -ang + 0.8, tiltX: 1.02, roll: -0.58)
            let dB = 0.5 + 0.5 * max(-1.0, min(1.0, ptB.z))
            out[3 + k * 2] = Particle3D(
                x: ptB.x,
                y: ptB.y,
                z: ptB.z,
                radius: (0.102 + 0.064 * dB) * trailRadii[k],
                alpha: (0.40 + 0.60 * dB) * trailAlphas[k],
                colorMix: 1.0,
                glow: (k == 0 ? 0.30 : 0.16) * dB,
                specular: k == 0 ? 0.46 : 0.26
            )
        }
        return out
    }

    /// Tumbling 3D wireframe octahedron: 6 crisp vertex nodes (2...7) plus a
    /// counter-spinning 4-bead energy core tucked inside (0, 1, 8, 9).
    private static func executingParticles(t: Double) -> [Particle3D] {
        let ay = (t.truncatingRemainder(dividingBy: 2.5) / 2.5) * (2.0 * .pi)
        let ax = 0.56 + 0.26 * sin(ay)
        let cy = cos(ay), sy = sin(ay)
        let cx = cos(ax), sx = sin(ax)

        func rotateOcta(_ vx: Double, _ vy: Double, _ vz: Double) -> (x: Double, y: Double, z: Double) {
            let x1 = vx * cy + vz * sy
            let z1 = -vx * sy + vz * cy
            let y2 = vy * cx - z1 * sx
            let z2 = vy * sx + z1 * cx
            return (x1, y2, z2)
        }

        var out = Array(repeating: Particle3D(), count: particleCount)

        // 6 octahedron vertices -> particles 2...7.
        let rawVerts: [(Double, Double, Double, Double)] = [
            (0.0, -0.84, 0.0, 0.0),   // 2: top pole (c1)
            (0.0, 0.84, 0.0, 1.0),    // 3: bottom pole (c2)
            (0.74, 0.0, 0.0, 0.0),    // 4: equator
            (0.0, 0.0, 0.74, 1.0),    // 5: equator
            (-0.74, 0.0, 0.0, 0.0),   // 6: equator
            (0.0, 0.0, -0.74, 1.0),   // 7: equator
        ]
        for (idx, v) in rawVerts.enumerated() {
            let pt = rotateOcta(v.0, v.1, v.2)
            let zn = max(-1.0, min(1.0, pt.z / 0.84))
            let depth = 0.5 + 0.5 * zn
            out[2 + idx] = Particle3D(
                x: pt.x,
                y: pt.y,
                z: zn,
                radius: 0.072 + 0.056 * depth,
                alpha: 0.38 + 0.62 * depth,
                colorMix: v.3,
                glow: 0.22 * depth,
                specular: 0.48 * depth
            )
        }

        // Tight counter-spinning luminous heart inside the crystal -> particles 0, 1, 8, 9.
        // Use an integer harmonic of `ay` so the 2.5s period wraps seamlessly.
        let innerIndices = [0, 1, 8, 9]
        let innerYaw = -ay * 2.0
        for (k, slot) in innerIndices.enumerated() {
            let theta = innerYaw + (Double(k) / 4.0) * (2.0 * .pi)
            let pt = orbitPoint(theta: theta, radius: 0.12, yaw: -ay, tiltX: 0.85, roll: 0.52)
            let depth = 0.5 + 0.5 * max(-1.0, min(1.0, pt.z))
            out[slot] = Particle3D(
                x: pt.x,
                y: pt.y,
                z: pt.z * 0.30,
                radius: 0.052 + 0.026 * depth,
                alpha: 0.58 + 0.36 * depth,
                colorMix: (k % 2 == 0) ? 0.25 : 0.75,
                glow: 0.26,
                specular: 0.44
            )
        }
        return out
    }

    /// Flowing 3D DNA double helix (5 pairs across the full 28pt width).
    private static func respondingParticles(t: Double) -> [Particle3D] {
        let phase = (t.truncatingRemainder(dividingBy: 2.2) / 2.2) * (2.0 * .pi)
        let nPairs = 5
        let spanX = 0.76
        let ampY = 0.52
        let phaseStep = 0.78

        var out: [Particle3D] = []
        out.reserveCapacity(particleCount)

        for k in 0..<nPairs {
            let frac = Double(k) / Double(nPairs - 1)
            let x = -spanX + 2.0 * spanX * frac
            let phi = phase - Double(k) * phaseStep
            let ya = sin(phi) * ampY
            let za = cos(phi)

            for (yOff, z, mix) in [(ya, za, 0.0), (-ya, -za, 1.0)] {
                let depth = 0.5 + 0.5 * z
                out.append(Particle3D(
                    x: x,
                    y: yOff,
                    z: z,
                    radius: 0.112 + 0.102 * depth,
                    alpha: 0.26 + 0.74 * pow(depth, 1.15),
                    colorMix: mix,
                    glow: 0.28 * depth,
                    specular: 0.46 * pow(depth, 1.35)
                ))
            }
        }
        return out
    }
}
