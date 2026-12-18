import AppKit
import QuartzCore
import SwiftUI

// MARK: - Window Activity State & SwiftUI Environment

/// Visibility and foreground activity tier for a Pcode window.
///
/// Animations and periodic clocks use this to stay crisp while the user is actively
/// looking at a window, step down gently when a window sits visible in the background
/// (e.g. behind another app or on a second display), and stop completely once hidden,
/// miniaturized, or fully occluded.
enum PCodeWindowActivityState: Equatable, Sendable {
    /// Visible on screen while Pcode is active and this window is key or main.
    case active
    /// Visible on screen, but Pcode is inactive or another window is key/main.
    case inactiveVisible
    /// Occluded, miniaturized, off-screen, or app hidden.
    case hidden

    var isVisible: Bool { self != .hidden }

    static func resolve(
        isVisible: Bool,
        isMiniaturized: Bool,
        isAppHidden: Bool,
        isAppActive: Bool,
        isKeyWindow: Bool,
        isMainWindow: Bool
    ) -> PCodeWindowActivityState {
        guard isVisible, !isMiniaturized, !isAppHidden else { return .hidden }
        if isAppActive && (isKeyWindow || isMainWindow) {
            return .active
        }
        return .inactiveVisible
    }

    /// Resolves the live activity state for an AppKit window.
    @MainActor
    static func current(for window: NSWindow?) -> PCodeWindowActivityState {
        guard let window else { return .hidden }
        let appHidden = NSApp?.isHidden ?? false
        let appActive = NSApp?.isActive ?? true
        return resolve(
            isVisible: window.occlusionState.contains(.visible),
            isMiniaturized: window.isMiniaturized,
            isAppHidden: appHidden,
            isAppActive: appActive,
            isKeyWindow: window.isKeyWindow,
            isMainWindow: window.isMainWindow
        )
    }
}

/// Whether the workspace window (or enclosing container, e.g. collapsible sidebar) is on screen.
private struct PCodeWindowOnScreenKey: EnvironmentKey {
    static let defaultValue = true
}

/// The enclosing window's activity tier for views that throttle when inactive or hidden.
private struct PCodeWindowActivityStateKey: EnvironmentKey {
    static let defaultValue: PCodeWindowActivityState = .active
}

extension EnvironmentValues {
    var pcodeWindowOnScreen: Bool {
        get { self[PCodeWindowOnScreenKey.self] }
        set { self[PCodeWindowOnScreenKey.self] = newValue }
    }

    var pcodeWindowActivityState: PCodeWindowActivityState {
        get { self[PCodeWindowActivityStateKey.self] }
        set { self[PCodeWindowActivityStateKey.self] = newValue }
    }
}

/// The window's on-screen and activity state, kept apart from `PCodeWorkspace` so a change
/// redraws only what reads `pcodeWindowOnScreen` or `pcodeWindowActivityState`.
final class PCodeWindowVisibility: ObservableObject {
    @Published var onScreen = true
    @Published var activityState: PCodeWindowActivityState = .active

    func update(activityState newState: PCodeWindowActivityState) {
        if activityState != newState {
            activityState = newState
        }
        let nextVisible = newState.isVisible
        if onScreen != nextVisible {
            onScreen = nextVisible
        }
    }
}

/// Hands `PCodeWindowVisibility` down as `pcodeWindowOnScreen` and `pcodeWindowActivityState`.
struct PCodeWindowVisibilityReader<Content: View>: View {
    @ObservedObject var visibility: PCodeWindowVisibility
    let content: Content

    var body: some View {
        content
            .environment(\.pcodeWindowOnScreen, visibility.onScreen)
            .environment(\.pcodeWindowActivityState, visibility.activityState)
    }
}

// MARK: - Per-Window Shared Activity Monitor

/// One shared notification observer per `NSWindow`, fanning out `.active` / `.inactiveVisible` /
/// `.hidden` transitions to every AppKit spinner, pulse, and clock mounted inside that window.
@MainActor
final class PCodeWindowActivityMonitor {
    private static let table = NSMapTable<NSWindow, PCodeWindowActivityMonitor>.weakToStrongObjects()

    private struct Entry {
        let id: UUID
        weak var owner: AnyObject?
        let handler: (PCodeWindowActivityState) -> Void
    }

    private weak var window: NSWindow?
    private var tokens: [NSObjectProtocol] = []
    private var entries: [Entry] = []
    private var stateOverride: PCodeWindowActivityState?

    private(set) var state: PCodeWindowActivityState

    static func forWindow(_ window: NSWindow) -> PCodeWindowActivityMonitor {
        if let existing = table.object(forKey: window) {
            existing.refresh()
            return existing
        }
        let monitor = PCodeWindowActivityMonitor(window: window)
        table.setObject(monitor, forKey: window)
        return monitor
    }

    private init(window: NSWindow) {
        self.window = window
        self.state = PCodeWindowActivityState.current(for: window)
        let nc = NotificationCenter.default

        let windowNames: [Notification.Name] = [
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
            NSWindow.didBecomeMainNotification,
            NSWindow.didResignMainNotification,
        ]
        for name in windowNames {
            tokens.append(nc.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refresh()
                }
            })
        }

        let appNames: [Notification.Name] = [
            NSApplication.didBecomeActiveNotification,
            NSApplication.didResignActiveNotification,
            NSApplication.didHideNotification,
            NSApplication.didUnhideNotification,
        ]
        for name in appNames {
            tokens.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refresh()
                }
            })
        }
    }

    deinit {
        let nc = NotificationCenter.default
        for token in tokens {
            nc.removeObserver(token)
        }
    }

    @discardableResult
    func addObserver(
        owner: AnyObject,
        handler: @escaping (PCodeWindowActivityState) -> Void
    ) -> UUID {
        pruneDeadObservers()
        refresh()
        let id = UUID()
        entries.append(Entry(id: id, owner: owner, handler: handler))
        handler(state)
        return id
    }

    func removeObserver(_ id: UUID) {
        entries.removeAll { $0.id == id || $0.owner == nil }
    }

    func refresh() {
        let next = stateOverride ?? PCodeWindowActivityState.current(for: window)
        guard next != state else { return }
        state = next
        notifyAll()
    }

    /// Deterministic override for unit tests that run without a live window server.
    func setStateForTesting(_ override: PCodeWindowActivityState?) {
        stateOverride = override
        let next = override ?? PCodeWindowActivityState.current(for: window)
        guard next != state else { return }
        state = next
        notifyAll()
    }

    private func pruneDeadObservers() {
        entries.removeAll { $0.owner == nil }
    }

    private func notifyAll() {
        pruneDeadObservers()
        let current = state
        let snapshot = entries
        for entry in snapshot where entry.owner != nil {
            entry.handler(current)
        }
    }
}

// MARK: - Shared Reduce Motion Monitor

/// Single shared observer for macOS's Reduce Motion accessibility setting.
@MainActor
final class PCodeReduceMotionMonitor {
    static let shared = PCodeReduceMotionMonitor()

    private struct Entry {
        let id: UUID
        weak var owner: AnyObject?
        let handler: (Bool) -> Void
    }

    private var token: NSObjectProtocol?
    private var entries: [Entry] = []
    private(set) var reduceMotion: Bool

    private init() {
        self.reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        self.token = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refresh()
            }
        }
    }

    deinit {
        if let token {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
    }

    @discardableResult
    func addObserver(owner: AnyObject, handler: @escaping (Bool) -> Void) -> UUID {
        entries.removeAll { $0.owner == nil }
        refresh()
        let id = UUID()
        entries.append(Entry(id: id, owner: owner, handler: handler))
        handler(reduceMotion)
        return id
    }

    func removeObserver(_ id: UUID) {
        entries.removeAll { $0.id == id || $0.owner == nil }
    }

    func refresh() {
        let next = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard next != reduceMotion else { return }
        reduceMotion = next
        entries.removeAll { $0.owner == nil }
        let snapshot = entries
        for entry in snapshot where entry.owner != nil {
            entry.handler(next)
        }
    }
}

// MARK: - Window-Aware Repeating Core Animation Controller

/// Manages a repeating `CAAnimation` on a `CALayer`: caps its ProMotion frame rate,
/// steps down or pauses when the window is inactive, and removes it completely when
/// the window is hidden/occluded or Reduce Motion is enabled.
@MainActor
final class PCodeRepeatingAnimationController {
    private enum AppliedTier: Equatable {
        case stopped
        case active
        case inactive
    }

    private weak var layer: CALayer?
    private let key: String
    private let activeFrameRate: CAFrameRateRange
    private let inactiveFrameRate: CAFrameRateRange?
    private let respectsReduceMotion: Bool
    private let makeAnimation: (CAFrameRateRange) -> CAAnimation
    private let onRunningChange: ((Bool) -> Void)?

    private weak var monitor: PCodeWindowActivityMonitor?
    private var monitorToken: UUID?
    private var reduceMotionToken: UUID?

    private var windowState: PCodeWindowActivityState = .hidden
    private var reduceMotion: Bool = false
    private var isRequested: Bool = false
    private var environmentVisible: Bool = true
    private var appliedTier: AppliedTier = .stopped

    var isAnimating: Bool { appliedTier != .stopped }

    init(
        layer: CALayer,
        key: String,
        activeFrameRate: CAFrameRateRange,
        inactiveFrameRate: CAFrameRateRange? = nil,
        respectsReduceMotion: Bool = true,
        makeAnimation: @escaping (CAFrameRateRange) -> CAAnimation,
        onRunningChange: ((Bool) -> Void)? = nil
    ) {
        self.layer = layer
        self.key = key
        self.activeFrameRate = activeFrameRate
        self.inactiveFrameRate = inactiveFrameRate
        self.respectsReduceMotion = respectsReduceMotion
        self.makeAnimation = makeAnimation
        self.onRunningChange = onRunningChange
        if respectsReduceMotion {
            self.reduceMotion = PCodeReduceMotionMonitor.shared.reduceMotion
            self.reduceMotionToken = PCodeReduceMotionMonitor.shared.addObserver(owner: self) { [weak self] reduced in
                self?.reduceMotion = reduced
                self?.sync()
            }
        }
    }

    deinit {
        // Tokens use weak owner references so deallocation self-prunes cleanly.
    }

    func attach(to window: NSWindow?) {
        if let monitor, let token = monitorToken {
            monitor.removeObserver(token)
        }
        monitor = nil
        monitorToken = nil

        guard let window else {
            windowState = .hidden
            sync()
            return
        }
        let nextMonitor = PCodeWindowActivityMonitor.forWindow(window)
        monitor = nextMonitor
        monitorToken = nextMonitor.addObserver(owner: self) { [weak self] state in
            self?.windowState = state
            self?.sync()
        }
    }

    func setRequested(_ requested: Bool) {
        guard isRequested != requested else {
            sync()
            return
        }
        isRequested = requested
        sync()
    }

    func setEnvironmentVisible(_ visible: Bool) {
        guard environmentVisible != visible else { return }
        environmentVisible = visible
        sync()
    }

    /// Reinstalls the animation if currently running (e.g. after layer bounds changed).
    func restartIfRunning() {
        guard appliedTier != .stopped else { return }
        appliedTier = .stopped
        sync()
    }

    func detach() {
        if let monitor, let token = monitorToken {
            monitor.removeObserver(token)
        }
        monitor = nil
        monitorToken = nil
        if let token = reduceMotionToken {
            PCodeReduceMotionMonitor.shared.removeObserver(token)
            reduceMotionToken = nil
        }
        isRequested = false
        windowState = .hidden
        sync()
    }

    private func targetTier() -> AppliedTier {
        guard isRequested, environmentVisible else { return .stopped }
        if respectsReduceMotion && reduceMotion { return .stopped }
        switch windowState {
        case .active:
            return .active
        case .inactiveVisible:
            return inactiveFrameRate != nil ? .inactive : .stopped
        case .hidden:
            return .stopped
        }
    }

    private func sync() {
        guard let layer else {
            appliedTier = .stopped
            return
        }
        let target = targetTier()
        // Re-apply if Core Animation stripped the animation (e.g. window re-attachment).
        if target == appliedTier {
            if target != .stopped && layer.animation(forKey: key) == nil {
                apply(tier: target, on: layer)
            }
            return
        }
        let wasRunning = appliedTier != .stopped
        apply(tier: target, on: layer)
        let isNowRunning = appliedTier != .stopped
        if wasRunning != isNowRunning {
            onRunningChange?(isNowRunning)
        }
    }

    private func apply(tier: AppliedTier, on layer: CALayer) {
        appliedTier = tier
        switch tier {
        case .stopped:
            layer.removeAnimation(forKey: key)
        case .active:
            layer.removeAnimation(forKey: key)
            let anim = makeAnimation(activeFrameRate)
            anim.preferredFrameRateRange = activeFrameRate
            layer.add(anim, forKey: key)
        case .inactive:
            layer.removeAnimation(forKey: key)
            guard let range = inactiveFrameRate else {
                appliedTier = .stopped
                return
            }
            let anim = makeAnimation(range)
            anim.preferredFrameRateRange = range
            layer.add(anim, forKey: key)
        }
    }
}

// MARK: - Shared Adaptive Clocks (Zero SwiftUI TimelineView)

/// Shared adaptive frame timer for procedural `CALayer` spinners (`PCodeMorphSpinner`,
/// `PCodeGyroSpinner`, `PCodeCanvasMorphSpinner`).
///
/// Runs at 30fps while any subscriber is `.active`, drops to 8fps when only `.inactiveVisible`
/// subscribers exist, and invalidates completely when zero visible subscribers remain.
@MainActor
final class PCodeSharedFrameClock {
    static let shared = PCodeSharedFrameClock()

    static let activeInterval: TimeInterval = 1.0 / 30.0
    static let inactiveInterval: TimeInterval = 1.0 / 8.0
    /// When running at 30fps, inactive subscribers tick once every 4 ticks (~7.5fps).
    static let inactiveStride: UInt64 = 4

    enum Mode: Equatable {
        case stopped
        case active30Hz
        case inactive8Hz
    }

    private struct Subscriber {
        let id: UUID
        weak var owner: AnyObject?
        var tier: PCodeWindowActivityState
        let tick: (CFTimeInterval) -> Void
    }

    private var subscribers: [Subscriber] = []
    private var timer: Timer?
    private var tickCount: UInt64 = 0
    private(set) var mode: Mode = .stopped

    var subscriberCount: Int {
        subscribers.filter { $0.owner != nil }.count
    }

    @discardableResult
    func subscribe(
        owner: AnyObject,
        tier: PCodeWindowActivityState,
        tick: @escaping (CFTimeInterval) -> Void
    ) -> UUID {
        pruneDead()
        let id = UUID()
        subscribers.append(Subscriber(id: id, owner: owner, tier: tier, tick: tick))
        reconcileTimer()
        return id
    }

    func updateTier(_ tier: PCodeWindowActivityState, for id: UUID) {
        pruneDead()
        guard let idx = subscribers.firstIndex(where: { $0.id == id }) else { return }
        if subscribers[idx].tier != tier {
            subscribers[idx].tier = tier
            reconcileTimer()
        }
    }

    func unsubscribe(_ id: UUID) {
        subscribers.removeAll { $0.id == id || $0.owner == nil }
        reconcileTimer()
    }

    private func pruneDead() {
        subscribers.removeAll { $0.owner == nil }
    }

    private func desiredMode() -> Mode {
        var hasInactive = false
        for sub in subscribers where sub.owner != nil {
            switch sub.tier {
            case .active:
                return .active30Hz
            case .inactiveVisible:
                hasInactive = true
            case .hidden:
                continue
            }
        }
        return hasInactive ? .inactive8Hz : .stopped
    }

    private func reconcileTimer() {
        let next = desiredMode()
        guard next != mode else { return }
        timer?.invalidate()
        timer = nil
        mode = next
        tickCount = 0

        let interval: TimeInterval
        let tolerance: TimeInterval
        switch next {
        case .stopped:
            return
        case .active30Hz:
            interval = Self.activeInterval
            tolerance = 0.004
        case .inactive8Hz:
            interval = Self.inactiveInterval
            tolerance = 0.025
        }

        let created = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.fire()
            }
        }
        created.tolerance = tolerance
        RunLoop.main.add(created, forMode: .common)
        timer = created
    }

    private func fire() {
        pruneDead()
        reconcileTimer()
        guard mode != .stopped else { return }
        tickCount &+= 1
        let now = CFAbsoluteTimeGetCurrent()
        let tickInactive = (mode == .inactive8Hz) || (tickCount % Self.inactiveStride == 0)
        let snapshot = subscribers
        for sub in snapshot where sub.owner != nil {
            switch sub.tier {
            case .active:
                sub.tick(now)
            case .inactiveVisible:
                if tickInactive {
                    sub.tick(now)
                }
            case .hidden:
                continue
            }
        }
    }
}

/// Shared 1Hz timer driving all visible AppKit elapsed-duration labels with zero SwiftUI ticks.
@MainActor
final class PCodeSharedSecondClock {
    static let shared = PCodeSharedSecondClock()

    private struct Subscriber {
        let id: UUID
        weak var owner: AnyObject?
        var active: Bool
        let tick: (Date) -> Void
    }

    private var subscribers: [Subscriber] = []
    private var timer: Timer?

    var isRunning: Bool { timer != nil }

    @discardableResult
    func subscribe(owner: AnyObject, active: Bool, tick: @escaping (Date) -> Void) -> UUID {
        pruneDead()
        let id = UUID()
        subscribers.append(Subscriber(id: id, owner: owner, active: active, tick: tick))
        reconcileTimer()
        return id
    }

    func setActive(_ active: Bool, for id: UUID) {
        pruneDead()
        guard let idx = subscribers.firstIndex(where: { $0.id == id }) else { return }
        if subscribers[idx].active != active {
            subscribers[idx].active = active
            reconcileTimer()
        }
    }

    func unsubscribe(_ id: UUID) {
        subscribers.removeAll { $0.id == id || $0.owner == nil }
        reconcileTimer()
    }

    private func pruneDead() {
        subscribers.removeAll { $0.owner == nil }
    }

    private func reconcileTimer() {
        let needsTimer = subscribers.contains { $0.owner != nil && $0.active }
        if needsTimer && timer == nil {
            let created = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.fire()
                }
            }
            created.tolerance = 0.15
            RunLoop.main.add(created, forMode: .common)
            timer = created
        } else if !needsTimer && timer != nil {
            timer?.invalidate()
            timer = nil
        }
    }

    private func fire() {
        pruneDead()
        reconcileTimer()
        guard timer != nil else { return }
        let now = Date()
        let snapshot = subscribers
        for sub in snapshot where sub.owner != nil && sub.active {
            sub.tick(now)
        }
    }
}

// MARK: - Cached Tapered Arc CGImage Renderer

/// Pre-renders a smoothly tapered arc once into a `CGImage` so spinning sidebar dots and
/// minimal arc spinners rotate a plain bitmap `CALayer` without conic-gradient shaders
/// or per-frame offscreen layer masks in WindowServer.
@MainActor
enum PCodeTaperedArcImageCache {
    struct RGBA: Hashable {
        let r: UInt8
        let g: UInt8
        let b: UInt8
        let a: UInt8

        init(_ color: NSColor) {
            let srgb = color.usingColorSpace(.sRGB) ?? color
            self.r = UInt8(max(0, min(255, Int((srgb.redComponent * 255).rounded()))))
            self.g = UInt8(max(0, min(255, Int((srgb.greenComponent * 255).rounded()))))
            self.b = UInt8(max(0, min(255, Int((srgb.blueComponent * 255).rounded()))))
            self.a = UInt8(max(0, min(255, Int((srgb.alphaComponent * 255).rounded()))))
        }

        init(r: Double, g: Double, b: Double, a: Double) {
            self.r = UInt8(max(0, min(255, Int((r * 255).rounded()))))
            self.g = UInt8(max(0, min(255, Int((g * 255).rounded()))))
            self.b = UInt8(max(0, min(255, Int((b * 255).rounded()))))
            self.a = UInt8(max(0, min(255, Int((a * 255).rounded()))))
        }

        var rf: CGFloat { CGFloat(r) / 255.0 }
        var gf: CGFloat { CGFloat(g) / 255.0 }
        var bf: CGFloat { CGFloat(b) / 255.0 }
        var af: CGFloat { CGFloat(a) / 255.0 }
    }

    struct Key: Hashable {
        let sideTenths: Int
        let scaleTenths: Int
        let insetTenths: Int
        let lineWidthTenths: Int
        let startMilli: Int
        let endMilli: Int
        let startColor: RGBA
        let midColor: RGBA
        let endColor: RGBA
    }

    private static var cache: [Key: CGImage] = [:]
    private static let maxEntries = 48

    static func image(
        side: CGFloat,
        scale: CGFloat,
        inset: CGFloat = 0,
        lineWidth: CGFloat,
        startFrac: CGFloat,
        endFrac: CGFloat,
        startColor: RGBA,
        midColor: RGBA,
        endColor: RGBA
    ) -> CGImage? {
        guard side > 1, scale > 0, endFrac > startFrac else { return nil }
        let key = Key(
            sideTenths: Int((side * 10).rounded()),
            scaleTenths: Int((scale * 10).rounded()),
            insetTenths: Int((inset * 10).rounded()),
            lineWidthTenths: Int((lineWidth * 10).rounded()),
            startMilli: Int((startFrac * 1000).rounded()),
            endMilli: Int((endFrac * 1000).rounded()),
            startColor: startColor,
            midColor: midColor,
            endColor: endColor
        )
        if let hit = cache[key] {
            return hit
        }
        guard let rendered = render(
            side: side,
            scale: scale,
            inset: inset,
            lineWidth: lineWidth,
            startFrac: startFrac,
            endFrac: endFrac,
            startColor: startColor,
            midColor: midColor,
            endColor: endColor
        ) else { return nil }

        if cache.count >= maxEntries {
            cache.removeAll(keepingCapacity: true)
        }
        cache[key] = rendered
        return rendered
    }

    static func clearForTesting() {
        cache.removeAll()
    }

    static var countForTesting: Int { cache.count }

    private static func render(
        side: CGFloat,
        scale: CGFloat,
        inset: CGFloat,
        lineWidth: CGFloat,
        startFrac: CGFloat,
        endFrac: CGFloat,
        startColor: RGBA,
        midColor: RGBA,
        endColor: RGBA
    ) -> CGImage? {
        let pixelSide = max(2, Int(ceil(side * scale)))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: pixelSide,
                  height: pixelSide,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return nil }

        // Flip to top-down coordinates so angle 0..2π sweeps clockwise from 3 o'clock.
        ctx.translateBy(x: 0, y: CGFloat(pixelSide))
        ctx.scaleBy(x: scale, y: -scale)
        ctx.setShouldAntialias(true)
        ctx.setAllowsAntialiasing(true)

        let center = CGPoint(x: side * 0.5, y: side * 0.5)
        let radius = max(0.5, side * 0.5 - inset - lineWidth * 0.5)
        let startAngle = startFrac * 2 * .pi
        let endAngle = endFrac * 2 * .pi
        let span = endAngle - startAngle
        let steps = 56

        ctx.setLineWidth(lineWidth)
        ctx.setLineCap(.butt)

        func interpolate(_ t: CGFloat) -> CGColor {
            let clamped = max(0, min(1, t))
            let c0: RGBA
            let c1: RGBA
            let local: CGFloat
            if clamped <= 0.5 {
                c0 = startColor
                c1 = midColor
                local = clamped * 2
            } else {
                c0 = midColor
                c1 = endColor
                local = (clamped - 0.5) * 2
            }
            let r = c0.rf + (c1.rf - c0.rf) * local
            let g = c0.gf + (c1.gf - c0.gf) * local
            let b = c0.bf + (c1.bf - c0.bf) * local
            let a = c0.af + (c1.af - c0.af) * local
            return CGColor(colorSpace: colorSpace, components: [r, g, b, a]) ?? CGColor(gray: 0, alpha: 0)
        }

        let overlap = (span / CGFloat(steps)) * 0.18
        for i in 0..<steps {
            let f0 = CGFloat(i) / CGFloat(steps)
            let f1 = CGFloat(i + 1) / CGFloat(steps)
            let a0 = startAngle + f0 * span
            let a1 = min(endAngle, startAngle + f1 * span + (i + 1 < steps ? overlap : 0))
            let midT = (f0 + f1) * 0.5
            ctx.setStrokeColor(interpolate(midT))
            ctx.beginPath()
            ctx.addArc(center: center, radius: radius, startAngle: a0, endAngle: a1, clockwise: false)
            ctx.strokePath()
        }

        // Crisp round cap at the leading head (tail fades smoothly to 0 so it needs no cap).
        let headX = center.x + radius * cos(endAngle)
        let headY = center.y + radius * sin(endAngle)
        let capR = lineWidth * 0.5
        ctx.setFillColor(interpolate(1.0))
        ctx.fillEllipse(in: CGRect(x: headX - capR, y: headY - capR, width: capR * 2, height: capR * 2))

        return ctx.makeImage()
    }
}

// MARK: - Pure Core Animation Shimmer Label

/// AppKit-backed single-line label with a GPU-composited `CAGradientLayer` shimmer.
/// Runs with zero SwiftUI `TimelineView` ticks, caps ProMotion at 24fps while active,
/// and settles to a steady tint when the window is inactive or hidden.
struct PCodeShimmerTextRepresentable: NSViewRepresentable {
    let text: String
    let fontSize: CGFloat
    let fontWeight: NSFont.Weight
    let baseColor: NSColor
    let highlightColor: NSColor
    let steadyColor: NSColor
    let isLight: Bool
    let shimmerEnabled: Bool
    let environmentOnScreen: Bool

    func makeNSView(context: Context) -> PCodeShimmerLabelNSView {
        let view = PCodeShimmerLabelNSView()
        view.update(
            text: text,
            fontSize: fontSize,
            fontWeight: fontWeight,
            baseColor: baseColor,
            highlightColor: highlightColor,
            steadyColor: steadyColor,
            isLight: isLight,
            shimmerEnabled: shimmerEnabled,
            environmentOnScreen: environmentOnScreen
        )
        return view
    }

    func updateNSView(_ nsView: PCodeShimmerLabelNSView, context: Context) {
        nsView.update(
            text: text,
            fontSize: fontSize,
            fontWeight: fontWeight,
            baseColor: baseColor,
            highlightColor: highlightColor,
            steadyColor: steadyColor,
            isLight: isLight,
            shimmerEnabled: shimmerEnabled,
            environmentOnScreen: environmentOnScreen
        )
    }

    static func dismantleNSView(_ nsView: PCodeShimmerLabelNSView, coordinator: ()) {
        nsView.teardown()
    }
}

final class PCodeShimmerLabelNSView: NSView {
    private static let period: CFTimeInterval = 2.1
    private static let sweepKey = "pcode.shimmer.sweep"

    private let containerLayer = CALayer()
    private let gradientLayer = CAGradientLayer()
    private let textMaskLayer = CALayer()
    private var animationController: PCodeRepeatingAnimationController?

    private var currentText = ""
    private var currentFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)
    private var baseColor: NSColor = .labelColor
    private var highlightColor: NSColor = .white
    private var steadyColor: NSColor = .labelColor
    private var isLight = false
    private var measuredSize: CGSize = .zero
    private var lastRenderedBounds: CGSize = .zero
    private var lastRenderedScale: CGFloat = 0
    private var lastRenderedText: String = ""
    private var lastAnimationWidth: CGFloat = 0

    override var isFlipped: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override var intrinsicContentSize: NSSize {
        measuredSize
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .vertical)

        containerLayer.masksToBounds = true
        gradientLayer.startPoint = CGPoint(x: 0, y: 0.5)
        gradientLayer.endPoint = CGPoint(x: 1, y: 0.5)
        gradientLayer.locations = [0.42, 0.50, 0.58]
        containerLayer.addSublayer(gradientLayer)
        containerLayer.mask = textMaskLayer
        layer?.addSublayer(containerLayer)

        animationController = PCodeRepeatingAnimationController(
            layer: gradientLayer,
            key: Self.sweepKey,
            activeFrameRate: CAFrameRateRange(minimum: 15, maximum: 24, preferred: 24),
            inactiveFrameRate: nil,
            respectsReduceMotion: true,
            makeAnimation: { [weak self] _ in
                let width = max(1, self?.bounds.width ?? 1)
                self?.lastAnimationWidth = width
                let anim = CABasicAnimation(keyPath: "position.x")
                anim.fromValue = -0.35 * width
                anim.toValue = 1.35 * width
                anim.duration = Self.period
                anim.repeatCount = .infinity
                anim.isRemovedOnCompletion = false
                anim.beginTime = 0
                anim.timeOffset = CACurrentMediaTime().truncatingRemainder(dividingBy: Self.period)
                return anim
            },
            onRunningChange: { [weak self] _ in
                self?.applyGradientColors()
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
        text: String,
        fontSize: CGFloat,
        fontWeight: NSFont.Weight,
        baseColor: NSColor,
        highlightColor: NSColor,
        steadyColor: NSColor,
        isLight: Bool,
        shimmerEnabled: Bool,
        environmentOnScreen: Bool
    ) {
        let nextFont = NSFont.systemFont(ofSize: fontSize, weight: fontWeight)
        let textOrFontChanged = text != currentText || nextFont != currentFont
        self.currentText = text
        self.currentFont = nextFont
        self.baseColor = baseColor
        self.highlightColor = highlightColor
        self.steadyColor = steadyColor
        self.isLight = isLight
        self.appearance = NSAppearance(named: isLight ? .aqua : .darkAqua)

        if textOrFontChanged {
            let attrs: [NSAttributedString.Key: Any] = [.font: nextFont]
            let raw = (text as NSString).size(withAttributes: attrs)
            let nextSize = CGSize(width: ceil(raw.width), height: ceil(raw.height))
            if nextSize != measuredSize {
                measuredSize = nextSize
                invalidateIntrinsicContentSize()
            }
            rebuildTextMaskIfNeeded(force: true)
        }

        animationController?.setEnvironmentVisible(environmentOnScreen)
        animationController?.setRequested(shimmerEnabled)
        applyGradientColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        animationController?.attach(to: window)
        rebuildTextMaskIfNeeded(force: false)
        applyGradientColors()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        rebuildTextMaskIfNeeded(force: false)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        containerLayer.frame = bounds
        textMaskLayer.frame = bounds
        gradientLayer.bounds = CGRect(x: 0, y: 0, width: max(1, bounds.width * 3), height: max(1, bounds.height))
        gradientLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()

        rebuildTextMaskIfNeeded(force: false)
        if bounds.width > 0.5 && abs(bounds.width - lastAnimationWidth) > 0.5 {
            animationController?.restartIfRunning()
        }
    }

    private func applyGradientColors() {
        let appearance = NSAppearance(named: isLight ? .aqua : .darkAqua) ?? effectiveAppearance
        var baseCG = baseColor.cgColor
        var hiCG = highlightColor.cgColor
        var steadyCG = steadyColor.cgColor
        appearance.performAsCurrentDrawingAppearance {
            baseCG = baseColor.cgColor
            hiCG = highlightColor.cgColor
            steadyCG = steadyColor.cgColor
        }
        let running = animationController?.isAnimating ?? false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if running {
            gradientLayer.colors = [baseCG, hiCG, baseCG]
        } else {
            gradientLayer.colors = [steadyCG, steadyCG, steadyCG]
            gradientLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        }
        CATransaction.commit()
    }

    private func rebuildTextMaskIfNeeded(force: Bool) {
        let size = bounds.size
        guard size.width > 0.5, size.height > 0.5 else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        if !force,
           abs(size.width - lastRenderedBounds.width) < 0.5,
           abs(size.height - lastRenderedBounds.height) < 0.5,
           abs(scale - lastRenderedScale) < 0.01,
           currentText == lastRenderedText {
            return
        }
        lastRenderedBounds = size
        lastRenderedScale = scale
        lastRenderedText = currentText

        let pixelW = max(1, Int(ceil(size.width * scale)))
        let pixelH = max(1, Int(ceil(size.height * scale)))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: pixelW,
                  height: pixelH,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return }

        ctx.scaleBy(x: scale, y: scale)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: currentFont,
            .foregroundColor: NSColor.white,
            .paragraphStyle: paragraph,
        ]
        let nsStr = currentText as NSString
        let textHeight = ceil(nsStr.size(withAttributes: [.font: currentFont]).height)
        let y = floor((size.height - textHeight) * 0.5)
        let drawRect = CGRect(x: 0, y: y, width: size.width, height: textHeight)

        let graphics = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        nsStr.draw(with: drawRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs)
        NSGraphicsContext.restoreGraphicsState()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        containerLayer.contentsScale = scale
        gradientLayer.contentsScale = scale
        textMaskLayer.contentsScale = scale
        textMaskLayer.contents = ctx.makeImage()
        CATransaction.commit()
    }
}

// MARK: - Pure Core Animation Pulse Indicators

/// Core Animation pulsing accent dot (`PCodeInspectorPulseDot` backing): zero SwiftUI
/// `.repeatForever` invalidations, 15fps cap when active, paused when inactive or hidden.
struct PCodePulseDotRepresentable: NSViewRepresentable {
    let pulsing: Bool
    let diameter: CGFloat
    let minOpacity: Float
    let duration: TimeInterval
    let environmentOnScreen: Bool

    func makeNSView(context: Context) -> PCodePulseDotNSView {
        let view = PCodePulseDotNSView(minOpacity: minOpacity, duration: duration)
        view.update(pulsing: pulsing, diameter: diameter, environmentOnScreen: environmentOnScreen)
        return view
    }

    func updateNSView(_ nsView: PCodePulseDotNSView, context: Context) {
        nsView.update(pulsing: pulsing, diameter: diameter, environmentOnScreen: environmentOnScreen)
    }

    static func dismantleNSView(_ nsView: PCodePulseDotNSView, coordinator: ()) {
        nsView.teardown()
    }
}

final class PCodePulseDotNSView: NSView {
    private static let pulseKey = "pcode.dot.pulse"
    private let dotLayer = CALayer()
    private var animationController: PCodeRepeatingAnimationController?
    private let minOpacity: Float
    private let duration: TimeInterval
    private var configuredDiameter: CGFloat = 0

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    init(minOpacity: Float = 0.35, duration: TimeInterval = 0.90) {
        self.minOpacity = minOpacity
        self.duration = duration
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(dotLayer)

        let minOp = minOpacity
        let dur = duration
        animationController = PCodeRepeatingAnimationController(
            layer: dotLayer,
            key: Self.pulseKey,
            activeFrameRate: CAFrameRateRange(minimum: 10, maximum: 20, preferred: 15),
            inactiveFrameRate: nil,
            respectsReduceMotion: true,
            makeAnimation: { _ in
                let anim = CABasicAnimation(keyPath: "opacity")
                anim.fromValue = Float(1.0)
                anim.toValue = minOp
                anim.duration = max(0.05, dur)
                anim.autoreverses = true
                anim.repeatCount = .infinity
                anim.isRemovedOnCompletion = false
                anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                return anim
            }
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        NotificationCenter.default.removeObserver(self)
        let controller = animationController
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                controller?.detach()
            }
        }
    }

    func teardown() {
        NotificationCenter.default.removeObserver(self)
        animationController?.detach()
    }

    func update(pulsing: Bool, diameter: CGFloat, environmentOnScreen: Bool) {
        configuredDiameter = diameter
        animationController?.setEnvironmentVisible(environmentOnScreen)
        animationController?.setRequested(pulsing)
        applyLayoutAndColor(diameter: diameter)
    }

    override func layout() {
        super.layout()
        let effective = configuredDiameter > 0 ? configuredDiameter : min(bounds.width, bounds.height)
        applyLayoutAndColor(diameter: effective)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColor()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(
            self, name: NSColor.systemColorsDidChangeNotification, object: nil)
        if window != nil {
            NotificationCenter.default.addObserver(
                self, selector: #selector(systemColorsChanged),
                name: NSColor.systemColorsDidChangeNotification, object: nil)
        }
        animationController?.attach(to: window)
        applyColor()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyBackingScale()
    }

    @objc private func systemColorsChanged() { applyColor() }

    private func applyBackingScale() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dotLayer.contentsScale = scale
        CATransaction.commit()
    }

    private func applyLayoutAndColor(diameter: CGFloat) {
        let d = diameter > 0 ? diameter : min(bounds.width, bounds.height)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dotLayer.bounds = CGRect(x: 0, y: 0, width: d, height: d)
        dotLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        dotLayer.cornerRadius = d * 0.5
        CATransaction.commit()
        applyBackingScale()
        applyColor()
    }

    private func applyColor() {
        var accent = NSColor.controlAccentColor.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            accent = NSColor.controlAccentColor.cgColor
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dotLayer.backgroundColor = accent
        CATransaction.commit()
    }
}

/// Core Animation pulsing SF Symbol (used for the Steering pending-prompt arrow):
/// zero SwiftUI `.repeatForever` invalidations, 15fps cap when active, paused when inactive/hidden.
struct PCodePulsingSymbolRepresentable: NSViewRepresentable {
    let symbolName: String
    let pointSize: CGFloat
    let weight: NSFont.Weight
    let tintColor: NSColor
    let minOpacity: Float
    let duration: TimeInterval
    let environmentOnScreen: Bool

    func makeNSView(context: Context) -> PCodePulsingSymbolNSView {
        let view = PCodePulsingSymbolNSView(minOpacity: minOpacity, duration: duration)
        view.update(
            symbolName: symbolName,
            pointSize: pointSize,
            weight: weight,
            tintColor: tintColor,
            environmentOnScreen: environmentOnScreen
        )
        return view
    }

    func updateNSView(_ nsView: PCodePulsingSymbolNSView, context: Context) {
        nsView.update(
            symbolName: symbolName,
            pointSize: pointSize,
            weight: weight,
            tintColor: tintColor,
            environmentOnScreen: environmentOnScreen
        )
    }

    static func dismantleNSView(_ nsView: PCodePulsingSymbolNSView, coordinator: ()) {
        nsView.teardown()
    }
}

final class PCodePulsingSymbolNSView: NSView {
    private static let pulseKey = "pcode.symbol.pulse"
    private let imageView = NSImageView()
    private var animationController: PCodeRepeatingAnimationController?
    private var symbolName = ""
    private var pointSize: CGFloat = 9.5
    private var weight: NSFont.Weight = .semibold
    private var tintColor: NSColor = .controlAccentColor
    private var cachedSize: NSSize = NSSize(width: 11, height: 11)

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var intrinsicContentSize: NSSize { cachedSize }

    init(minOpacity: Float = 0.45, duration: TimeInterval = 0.90) {
        super.init(frame: .zero)
        wantsLayer = true
        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)

        imageView.wantsLayer = true
        imageView.imageScaling = .scaleNone
        addSubview(imageView)

        if let targetLayer = imageView.layer {
            animationController = PCodeRepeatingAnimationController(
                layer: targetLayer,
                key: Self.pulseKey,
                activeFrameRate: CAFrameRateRange(minimum: 10, maximum: 20, preferred: 15),
                inactiveFrameRate: nil,
                respectsReduceMotion: true,
                makeAnimation: { _ in
                    let anim = CABasicAnimation(keyPath: "opacity")
                    anim.fromValue = Float(1.0)
                    anim.toValue = minOpacity
                    anim.duration = max(0.05, duration)
                    anim.autoreverses = true
                    anim.repeatCount = .infinity
                    anim.isRemovedOnCompletion = false
                    anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    return anim
                }
            )
        }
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
        symbolName: String,
        pointSize: CGFloat,
        weight: NSFont.Weight,
        tintColor: NSColor,
        environmentOnScreen: Bool
    ) {
        let symbolChanged = symbolName != self.symbolName || pointSize != self.pointSize || weight != self.weight
        self.symbolName = symbolName
        self.pointSize = pointSize
        self.weight = weight
        self.tintColor = tintColor
        imageView.contentTintColor = tintColor

        if symbolChanged || imageView.image == nil {
            let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
            let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
            img?.isTemplate = true
            imageView.image = img
            let size = img?.size ?? NSSize(width: pointSize + 2, height: pointSize + 2)
            let next = NSSize(width: ceil(size.width), height: ceil(size.height))
            if next != cachedSize {
                cachedSize = next
                invalidateIntrinsicContentSize()
            }
        }
        animationController?.setEnvironmentVisible(environmentOnScreen)
        animationController?.setRequested(true)
    }

    override func layout() {
        super.layout()
        imageView.frame = bounds
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        animationController?.attach(to: window)
    }
}

// MARK: - AppKit Shared-Clock Elapsed Label

/// Styling returned for a single elapsed duration sample.
/// Pass `alpha` separately when using dynamic catalog colors (`NSColor.secondaryLabelColor`)
/// so alpha is applied under the view's drawing appearance rather than eagerly in Light Mode.
struct PCodeElapsedLabelStyle {
    let text: String
    let fontSize: CGFloat
    let weight: NSFont.Weight
    let color: NSColor
    var alpha: CGFloat = 1.0
}

/// AppKit-drawn 1Hz elapsed duration label driven by `PCodeSharedSecondClock`.
///
/// Avoids SwiftUI `TimelineView` completely and only invalidates intrinsic layout size
/// when the rendered width actually changes (e.g. `9s -> 10s` or `59s -> 1m 0s`).
struct PCodeAppKitElapsedLabel: NSViewRepresentable {
    let startedAt: Date
    var minWidth: CGFloat = 0
    var alignment: NSTextAlignment = .left
    var isLightOverride: Bool? = nil
    let styleProvider: (TimeInterval) -> PCodeElapsedLabelStyle?

    @Environment(\.pcodeWindowOnScreen) private var onScreen

    func makeNSView(context: Context) -> PCodeElapsedLabelNSView {
        let view = PCodeElapsedLabelNSView()
        view.update(
            startedAt: startedAt,
            minWidth: minWidth,
            alignment: alignment,
            isLightOverride: isLightOverride,
            environmentOnScreen: onScreen,
            styleProvider: styleProvider
        )
        return view
    }

    func updateNSView(_ nsView: PCodeElapsedLabelNSView, context: Context) {
        nsView.update(
            startedAt: startedAt,
            minWidth: minWidth,
            alignment: alignment,
            isLightOverride: isLightOverride,
            environmentOnScreen: onScreen,
            styleProvider: styleProvider
        )
    }

    static func dismantleNSView(_ nsView: PCodeElapsedLabelNSView, coordinator: ()) {
        nsView.teardown()
    }
}

final class PCodeElapsedLabelNSView: NSView {
    private var startedAt: Date = Date()
    private var minWidth: CGFloat = 0
    private var alignment: NSTextAlignment = .left
    private var isLightOverride: Bool?
    private var environmentOnScreen: Bool = true
    private var styleProvider: ((TimeInterval) -> PCodeElapsedLabelStyle?)?

    private weak var monitor: PCodeWindowActivityMonitor?
    private var monitorToken: UUID?
    private var clockToken: UUID?
    private var windowVisible: Bool = false

    private var currentStyle: PCodeElapsedLabelStyle?
    private var cachedIntrinsicSize: NSSize = .zero

    override var isFlipped: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var intrinsicContentSize: NSSize { cachedIntrinsicSize }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .vertical)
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
                if let cToken { PCodeSharedSecondClock.shared.unsubscribe(cToken) }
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
            PCodeSharedSecondClock.shared.unsubscribe(token)
            clockToken = nil
        }
    }

    func update(
        startedAt: Date,
        minWidth: CGFloat,
        alignment: NSTextAlignment,
        isLightOverride: Bool?,
        environmentOnScreen: Bool,
        styleProvider: @escaping (TimeInterval) -> PCodeElapsedLabelStyle?
    ) {
        self.startedAt = startedAt
        self.minWidth = minWidth
        self.alignment = alignment
        self.isLightOverride = isLightOverride
        self.environmentOnScreen = environmentOnScreen
        self.styleProvider = styleProvider
        if let isLightOverride {
            self.appearance = NSAppearance(named: isLightOverride ? .aqua : .darkAqua)
        } else {
            self.appearance = nil
        }
        syncClockSubscription()
        refreshText(at: Date(), forceRedraw: true)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let monitor, let token = monitorToken {
            monitor.removeObserver(token)
        }
        monitor = nil
        monitorToken = nil

        if let window {
            let nextMonitor = PCodeWindowActivityMonitor.forWindow(window)
            monitor = nextMonitor
            monitorToken = nextMonitor.addObserver(owner: self) { [weak self] state in
                guard let self else { return }
                let wasVisible = self.windowVisible
                self.windowVisible = state.isVisible
                self.syncClockSubscription()
                // The clock was paused while hidden: catch up and repaint as soon as the
                // window shows again, before the next tick.
                if state.isVisible && !wasVisible {
                    self.refreshText(at: Date(), forceRedraw: true)
                }
            }
        } else {
            windowVisible = false
            syncClockSubscription()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    /// The clock pauses while the window reports itself occluded; becoming visible again
    /// refreshes it (see `viewDidMoveToWindow`). Any draw in between (a snapshot, a redraw
    /// the occlusion state lags behind) catches up here too, when the new text fits the
    /// current frame. A wider one waits a runloop turn: resizing from inside the draw
    /// pass would draw it clipped into the old frame.
    override func viewWillDraw() {
        super.viewWillDraw()
        let now = Date()
        if Self.sameSize(size(for: style(at: now)), cachedIntrinsicSize) {
            refreshText(at: now)
        } else {
            DispatchQueue.main.async { [weak self] in self?.refreshText(at: Date()) }
        }
    }

    var displayedText: String? { currentStyle?.text }

    private func syncClockSubscription() {
        let shouldTick = windowVisible && environmentOnScreen
        if let token = clockToken {
            PCodeSharedSecondClock.shared.setActive(shouldTick, for: token)
        } else if shouldTick {
            clockToken = PCodeSharedSecondClock.shared.subscribe(owner: self, active: true) { [weak self] now in
                self?.refreshText(at: now)
            }
        }
    }

    private func style(at now: Date) -> PCodeElapsedLabelStyle? {
        styleProvider?(max(0, now.timeIntervalSince(startedAt)))
    }

    private func size(for style: PCodeElapsedLabelStyle?) -> NSSize {
        guard let style, !style.text.isEmpty else { return NSSize(width: minWidth, height: 0) }
        let font = NSFont.monospacedDigitSystemFont(ofSize: style.fontSize, weight: style.weight)
        let measured = (style.text as NSString).size(withAttributes: [.font: font])
        return NSSize(width: max(minWidth, ceil(measured.width)), height: ceil(measured.height))
    }

    private static func sameSize(_ a: NSSize, _ b: NSSize) -> Bool {
        abs(a.width - b.width) <= 0.5 && abs(a.height - b.height) <= 0.5
    }

    func refreshText(at now: Date, forceRedraw: Bool = false) {
        let next = style(at: now)
        let prevText = currentStyle?.text
        let prevFont = currentStyle?.fontSize
        let prevWeight = currentStyle?.weight
        let prevColor = currentStyle?.color
        let prevAlpha = currentStyle?.alpha
        currentStyle = next

        let nextSize = size(for: next)
        if !Self.sameSize(nextSize, cachedIntrinsicSize) {
            cachedIntrinsicSize = nextSize
            invalidateIntrinsicContentSize()
        }

        if forceRedraw
            || next?.text != prevText
            || next?.fontSize != prevFont
            || next?.weight != prevWeight
            || next?.color != prevColor
            || next?.alpha != prevAlpha {
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let style = currentStyle, !style.text.isEmpty else { return }
        let font = NSFont.monospacedDigitSystemFont(ofSize: style.fontSize, weight: style.weight)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineBreakMode = .byClipping

        let appearance = isLightOverride.flatMap { NSAppearance(named: $0 ? .aqua : .darkAqua) } ?? effectiveAppearance
        appearance.performAsCurrentDrawingAppearance {
            let resolvedColor = style.alpha < 0.999
                ? style.color.withAlphaComponent(style.alpha)
                : style.color
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: resolvedColor,
                .paragraphStyle: paragraph,
            ]
            let measured = (style.text as NSString).size(withAttributes: [.font: font])
            let y = floor((bounds.height - ceil(measured.height)) * 0.5)
            let drawRect = CGRect(x: 0, y: y, width: bounds.width, height: ceil(measured.height))
            (style.text as NSString).draw(in: drawRect, withAttributes: attrs)
        }
    }
}
