import AppKit
import QuartzCore
import SwiftUI

/// Unified motion tokens, transitions, and CoreAnimation helpers for Pcode.app.
///
/// Design goals:
/// - **Snappy, zero-jank springs** for spatial/structural movement (panels, drawers, popovers,
///   disclosures, peek expansion) so motion launches immediately and settles cleanly.
/// - **Crisp ease-out curves** for optical/color/opacity micro-interactions and dismissals.
/// - **Asymmetric enter vs. exit** on overlays, popovers, toasts, and peek cards: lively on
///   arrival, noticeably faster and quieter on fade-away so dismissing UI never lags behind you.
/// - **Reduce Motion everywhere:** every SwiftUI factory and AppKit helper respects the user's
///   Reduce Motion preference automatically.
/// - **SwiftUI + CoreAnimation parity:** AppKit transcript layers and SwiftUI chrome share the
///   same durations and ease-out-cubic curve.
enum Motion {
    // MARK: - Global Tempo

    /// Multiplier applied to every duration in `Motion` (`1.0` = shipping tempo).
    static var speedScale: Double = 1.0

    @inline(__always)
    static func scaled(_ duration: TimeInterval) -> TimeInterval {
        max(0, duration * speedScale)
    }

    // MARK: - Core Durations

    /// Hover tints, focus rings, badge/chip states, and subtle layer color changes.
    static let microDuration: TimeInterval = 0.12
    /// Expanding/collapsing rows, sections, trees, and composer height changes.
    static let disclosureDuration: TimeInterval = 0.18
    /// Programmatic scroll-to reveals across inspector lists, source viewer, and diffs.
    static let scrollDuration: TimeInterval = 0.20
    /// The whole sidebar and the session card beside it, sliding a sidebar's width.
    static let sidebarDuration: TimeInterval = 0.28
    /// Structural slide panels: sidebar search width, inspector, `/btw` drawer, file column.
    static let panelDuration: TimeInterval = 0.18
    /// Modal overlays (Directory Picker, Quick Add, Quick Open, Conductor, terminal/picker popups).
    static let overlayEnterDuration: TimeInterval = 0.17
    static let overlayExitDuration: TimeInterval = 0.10
    /// Anchored popovers and completion menus.
    static let popoverEnterDuration: TimeInterval = 0.16
    static let popoverExitDuration: TimeInterval = 0.09
    static let popoverResizeDuration: TimeInterval = 0.15
    static let selectionGlideDuration: TimeInterval = 0.14
    /// Floating status toasts and pending prompt pills.
    static let toastEnterDuration: TimeInterval = 0.18
    static let toastExitDuration: TimeInterval = 0.11
    static let promptQueueDuration: TimeInterval = 0.24
    /// A sent prompt rising into the transcript. It is readable well before it stops moving.
    static let promptArrivalDuration: CFTimeInterval = 0.28
    static let promptArrivalFadeDuration: CFTimeInterval = 0.10
    static let promptArrivalRise: CGFloat = 14
    static let promptArrivalScale: CGFloat = 0.97
    /// The most a tall prompt grows, in points of its height.
    static let promptArrivalMaxGrowth: CGFloat = 6
    /// Hover/pinned Peek card enter, normal fade-away, and expansion into active scrollback.
    static let peekEnterDuration: TimeInterval = 0.16
    static let peekExitDuration: TimeInterval = 0.10
    static let peekExpandDuration: TimeInterval = 0.16
    /// Sidebar status-group reorder base spring.
    static let listReorderDuration: TimeInterval = 0.17
    /// A sidebar row dropping out of Unread toward Read, and the pulse of Read's count.
    /// The drop is less than the gap between two rows' text, and the rows below wait for it to fade.
    static let readMoveDuration: TimeInterval = 0.16
    static let readMoveDrop: CGFloat = 12
    static let readMoveGapDelay: TimeInterval = 0.09
    /// The same row dropping in below folded Read, once the row it replaces is gone.
    static let readArrivalDuration: TimeInterval = 0.22
    static let countPulseDuration: TimeInterval = 0.40
    /// The title bar's file and attachment totals: lift and glow as one goes up, hold, let go.
    static let outputGlowInDuration: TimeInterval = 0.24
    static let outputGlowHold: TimeInterval = 0.32
    static let outputGlowOutDuration: TimeInterval = 0.44
    static let outputCountDuration: TimeInterval = 0.22
    /// Transcript tool-group fold/collapse and chevron rotation.
    static let foldDuration: CFTimeInterval = 0.20
    static let chevronDuration: CFTimeInterval = 0.18
    /// What is below a prompt being edited tucking into its chip, and spilling back out.
    static let editFoldDuration: CFTimeInterval = 0.52
    /// A finished call tucking into its heading by itself: the row fades first, and the rows below
    /// close the gap once it is all but gone, so text never slides through text.
    static let liveFoldDuration: CFTimeInterval = 0.30
    static let liveFoldFadeDuration: CFTimeInterval = 0.10
    /// A one-line row coming in: it rises a little as it fades in, readable before it stops.
    static let rowArrivalDuration: CFTimeInterval = 0.24
    static let rowArrivalFadeDuration: CFTimeInterval = 0.16
    static let rowArrivalRise: CGFloat = 6
    /// Text changing in place in a row that stays, such as a sub-agent's line.
    static let settleDuration: CFTimeInterval = 0.15
    /// A call going from its running look to its settled one, and what it found wiping in after
    /// its name meanwhile.
    static let callSettleDuration: CFTimeInterval = 0.24
    static let resultWipeDuration: CFTimeInterval = 0.32
    static let resultWipeEdge: CGFloat = 48
    /// Words at the end of a line going before others take their place.
    static let wordsLeaveDuration: CFTimeInterval = 0.10
    /// Ambient breathing pulse for running/active indicators.
    static let pulseDuration: TimeInterval = 0.90

    // MARK: - CoreAnimation Curves & Helpers

    /// Ease-out cubic (0.22, 1, 0.36, 1): immediate launch with smooth deceleration.
    static var easeOutCubic: CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
    }

    /// SwiftUI counterpart to `easeOutCubic`: immediate launch, finite settle, zero spring tail.
    static func easeOutCubicSwiftUI(duration: TimeInterval) -> Animation {
        .timingCurve(0.22, 1.0, 0.36, 1.0, duration: scaled(duration))
    }

    /// Sets off gently, so the eye catches what leaves, and settles softly.
    static var editFoldTiming: CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: 0.42, 0, 0.12, 1)
    }

    static var easeOut: CAMediaTimingFunction {
        CAMediaTimingFunction(name: .easeOut)
    }

    static var easeInOut: CAMediaTimingFunction {
        CAMediaTimingFunction(name: .easeInEaseOut)
    }

    static var appKitReduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// Runs a `CATransaction` that animates only when `animated` is true and Reduce Motion is off.
    static func runLayerTransaction(
        animated: Bool,
        duration: CFTimeInterval = microDuration,
        timing: CAMediaTimingFunction = easeOut,
        _ body: () -> Void
    ) {
        CATransaction.begin()
        if animated && !appKitReduceMotion {
            CATransaction.setAnimationDuration(scaled(duration))
            CATransaction.setAnimationTimingFunction(timing)
        } else {
            CATransaction.setDisableActions(true)
        }
        body()
        CATransaction.commit()
    }

    /// How rows, their guides and the heading over them move together when rows go.
    struct Glide {
        let duration: CFTimeInterval
        let timing: CAMediaTimingFunction
        /// How long the rows that go take to fade.
        let fadeDuration: CFTimeInterval

        /// The reader opened or closed something: it answers at once.
        static var fold: Glide {
            Glide(duration: scaled(foldDuration), timing: easeOutCubic, fadeDuration: scaled(foldDuration) * 0.85)
        }

        /// What is below a prompt being edited, going into its chip or coming back out.
        static var editFold: Glide {
            Glide(duration: scaled(editFoldDuration), timing: editFoldTiming, fadeDuration: scaled(editFoldDuration))
        }

        /// A finished call folding by itself. The slow start leaves its row time to fade.
        static var liveFold: Glide {
            Glide(
                duration: scaled(liveFoldDuration), timing: CAMediaTimingFunction(controlPoints: 0.5, 0, 0.15, 1),
                fadeDuration: scaled(liveFoldFadeDuration))
        }
    }

    /// Fade a view from what it shows now to what it is about to be configured as. Call before
    /// changing it; compositor-only, so layout and height are untouched.
    static func crossfadeSettle(_ view: NSView, duration: CFTimeInterval = settleDuration) {
        guard view.window != nil, !appKitReduceMotion, let layer = view.layer else { return }
        let fade = CATransition()
        fade.type = .fade
        fade.duration = scaled(duration)
        fade.timingFunction = easeOut
        layer.add(fade, forKey: kCATransition)
    }

    /// Core Animation files every transition under this key, whatever key it was added with.
    static func cancelCrossfade(_ view: NSView) { view.layer?.removeAnimation(forKey: kCATransition) }

    // MARK: - SwiftUI Semantic Animations

    /// Hover, focus ring, toggle, badge, and tint changes.
    static func micro(reduceMotion: Bool = false) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: scaled(microDuration))
    }

    /// Expand/collapse rows, notes, tree nodes, and composer height changes.
    static func disclosure(reduceMotion: Bool = false) -> Animation? {
        reduceMotion ? nil : .snappy(duration: scaled(disclosureDuration), extraBounce: 0)
    }

    /// Programmatic `ScrollViewProxy.scrollTo` reveals.
    static func scroll(reduceMotion: Bool = false) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: scaled(scrollDuration))
    }

    /// Structural panels and drawers (sidebar search, inspector, `/btw` drawer, file list column).
    static func panel(reduceMotion: Bool = false) -> Animation? {
        reduceMotion ? nil : easeOutCubicSwiftUI(duration: panelDuration)
    }

    /// The auto-hiding sidebar. It travels further than any panel, so `panel`'s launch would
    /// cover a third of the way in the first frame. A bounceless spring starts gently, and
    /// turns around without a jolt when the pointer leaves or comes back mid-slide.
    static func sidebar(reduceMotion: Bool = false) -> Animation? {
        reduceMotion ? nil : .smooth(duration: scaled(sidebarDuration))
    }

    /// A total in the title bar lighting up as it rises, and going quiet again.
    static func outputGlow(isLit: Bool, reduceMotion: Bool = false) -> Animation {
        guard isLit else { return .smooth(duration: scaled(outputGlowOutDuration)) }
        return reduceMotion
            ? .linear(duration: scaled(microDuration))
            : .spring(duration: scaled(outputGlowInDuration), bounce: 0.35)
    }

    /// The same total's digits rolling, and its pill making room for them.
    static func outputCount(reduceMotion: Bool = false) -> Animation? {
        reduceMotion ? nil : .smooth(duration: scaled(outputCountDuration))
    }

    /// Modal overlays and centered cards (crisp launch, fast fade-away, zero bounce).
    static func overlay(isOpen: Bool, reduceMotion: Bool = false) -> Animation {
        if reduceMotion {
            return .easeOut(duration: scaled(isOpen ? 0.12 : 0.08))
        }
        return isOpen
            ? easeOutCubicSwiftUI(duration: overlayEnterDuration)
            : .easeOut(duration: scaled(overlayExitDuration))
    }

    /// Anchored popovers and menus (crisp launch, fast fade-away).
    static func popover(isOpen: Bool, reduceMotion: Bool = false) -> Animation {
        if reduceMotion {
            return .easeOut(duration: scaled(isOpen ? 0.12 : 0.08))
        }
        return isOpen
            ? easeOutCubicSwiftUI(duration: popoverEnterDuration)
            : .easeOut(duration: scaled(popoverExitDuration))
    }

    /// Smooth frame/position adjustment while a popover stays open (e.g. filtering completion rows).
    static func popoverResize(reduceMotion: Bool = false) -> Animation? {
        reduceMotion ? nil : easeOutCubicSwiftUI(duration: popoverResizeDuration)
    }

    /// Selection highlight gliding between rows in a menu or segmented picker.
    static func selectionGlide(reduceMotion: Bool = false) -> Animation? {
        reduceMotion ? nil : easeOutCubicSwiftUI(duration: selectionGlideDuration)
    }

    /// Floating toasts and transient notices (crisp lift in, fast calm fade-away).
    static func toast(isVisible: Bool, reduceMotion: Bool = false) -> Animation {
        if reduceMotion {
            return .easeOut(duration: scaled(isVisible ? 0.12 : 0.09))
        }
        return isVisible
            ? .snappy(duration: scaled(toastEnterDuration), extraBounce: 0.04)
            : .easeOut(duration: scaled(toastExitDuration))
    }

    /// Pending/queued prompt pills rising above the composer.
    static func promptQueue(reduceMotion: Bool = false) -> Animation? {
        reduceMotion ? nil : .snappy(duration: scaled(promptQueueDuration), extraBounce: 0.04)
    }

    /// Hover/pinned Peek card appearing over the detail area and fading away on normal dismiss.
    static func peek(isOpen: Bool, reduceMotion: Bool = false) -> Animation {
        if reduceMotion {
            return .easeOut(duration: scaled(isOpen ? 0.10 : 0.08))
        }
        return isOpen
            ? easeOutCubicSwiftUI(duration: peekEnterDuration)
            : .easeOut(duration: scaled(peekExitDuration))
    }

    /// Peek card expanding seamlessly into the full-bleed active scrollback pane.
    static func peekExpand(reduceMotion: Bool = false) -> Animation {
        reduceMotion
            ? .easeOut(duration: scaled(0.10))
            : easeOutCubicSwiftUI(duration: peekExpandDuration)
    }

    /// Sidebar status-group reordering base spring.
    static func listReorder(reduceMotion: Bool = false) -> Animation? {
        reduceMotion ? nil : .snappy(duration: scaled(listReorderDuration), extraBounce: 0)
    }

    // MARK: - Reusable SwiftUI Transitions

    /// Centered/top modal card pop-in and fade-away (Directory Picker, Quick Add, Quick Open, Popup).
    static func modalTransition(reduceMotion: Bool) -> ModalCardTransition {
        ModalCardTransition(reduceMotion: reduceMotion)
    }

    /// Anchored popover pop-in and fade-away (Completion, Usage Card, File List Dropdown).
    static func popoverTransition(
        anchor: UnitPoint,
        upward: Bool = false,
        reduceMotion: Bool
    ) -> AnchoredPopoverTransition {
        AnchoredPopoverTransition(anchor: anchor, upward: upward, reduceMotion: reduceMotion)
    }

    /// Floating toast rise-in and quiet fade-away.
    static func toastTransition(reduceMotion: Bool) -> ToastTransition {
        ToastTransition(reduceMotion: reduceMotion)
    }

    /// Peek card fade with a subtle scale, or a slide out of the sidebar for the drawer,
    /// unless Reduce Motion is on.
    static func peekTransition(fromSidebar: Bool, reduceMotion: Bool) -> PeekCardTransition {
        PeekCardTransition(fromSidebar: fromSidebar, reduceMotion: reduceMotion)
    }
}

// MARK: - Transition Implementations

/// Modal card entrance/exit: subtle upward settle + scale + opacity (pure fade under Reduce Motion).
struct ModalCardTransition: Transition {
    let reduceMotion: Bool

    func body(content: Content, phase: TransitionPhase) -> some View {
        let hidden = !phase.isIdentity
        let scale: CGFloat
        let yOffset: CGFloat
        if reduceMotion || !hidden {
            scale = 1
            yOffset = 0
        } else {
            switch phase {
            case .willAppear:
                scale = 0.96
                yOffset = 8
            case .didDisappear:
                scale = 0.975
                yOffset = 4
            case .identity:
                scale = 1
                yOffset = 0
            }
        }
        return content
            .opacity(hidden ? 0 : 1)
            .scaleEffect(scale, anchor: .center)
            .offset(y: yOffset)
    }
}

/// Anchored popover pop-in/out transition for completion menus, usage cards, and dropdowns.
struct AnchoredPopoverTransition: Transition {
    let anchor: UnitPoint
    let upward: Bool
    let reduceMotion: Bool

    func body(content: Content, phase: TransitionPhase) -> some View {
        let hidden = Motion.popoverHiddenState(upward: upward, reduceMotion: reduceMotion)
        let isHidden = !phase.isIdentity
        content
            .opacity(isHidden ? hidden.opacity : 1)
            .scaleEffect(isHidden ? hidden.scale : 1, anchor: anchor)
            .offset(y: isHidden ? hidden.yOffset : 0)
    }
}

extension Motion {
    /// How an anchored popover looks before it enters and after it leaves: faded,
    /// a touch smaller, and nudged toward its anchor (`upward`: it sits above it).
    /// Shared by the in-pane transition and the floating card panel.
    static func popoverHiddenState(upward: Bool, reduceMotion: Bool)
        -> (opacity: Double, scale: CGFloat, yOffset: CGFloat)
    {
        reduceMotion ? (0, 1, 0) : (0, 0.96, upward ? 5 : -5)
    }
}

/// Floating toast transition: gentle rise from below with subtle scale on enter, quiet fade-away.
struct ToastTransition: Transition {
    let reduceMotion: Bool

    func body(content: Content, phase: TransitionPhase) -> some View {
        let hidden = !phase.isIdentity
        let yOffset: CGFloat
        let scale: CGFloat
        if reduceMotion || !hidden {
            yOffset = 0
            scale = 1
        } else {
            switch phase {
            case .willAppear:
                yOffset = 8
                scale = 0.95
            case .didDisappear:
                yOffset = 4
                scale = 0.98
            case .identity:
                yOffset = 0
                scale = 1
            }
        }
        return content
            .opacity(hidden ? 0 : 1)
            .scaleEffect(scale, anchor: .bottom)
            .offset(y: yOffset)
    }
}

/// The floating card fades and scales in place so it doesn't drift sideways; the drawer
/// slides out from under the sidebar, which draws above it.
struct PeekCardTransition: Transition {
    static let drawerSlide: CGFloat = 72

    let fromSidebar: Bool
    let reduceMotion: Bool

    func body(content: Content, phase: TransitionPhase) -> some View {
        let hidden = !phase.isIdentity
        return content
            .opacity(hidden ? 0 : 1)
            .scaleEffect(hidden && !reduceMotion && !fromSidebar ? 0.985 : 1)
            .offset(x: hidden && !reduceMotion && fromSidebar ? -Self.drawerSlide : 0)
    }
}

// MARK: - Peek -> Active Scrollback Morph

/// Animatable rounded rectangle that expands from a floating Peek card's bounds to full-bleed.
struct PeekRevealClipShape: Shape {
    var progress: CGFloat
    let startInsets: EdgeInsets
    let startCornerRadius: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let t = max(0, min(1, progress))
        let inv = 1 - t
        let leading = startInsets.leading * inv
        let trailing = startInsets.trailing * inv
        let top = startInsets.top * inv
        let bottom = startInsets.bottom * inv
        let width = max(0, rect.width - leading - trailing)
        let height = max(0, rect.height - top - bottom)
        let insetRect = CGRect(
            x: rect.minX + leading,
            y: rect.minY + top,
            width: width,
            height: height
        )
        let radius = max(0, startCornerRadius * inv)
        return RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: insetRect)
    }
}

/// Transient, hit-test-free Core Animation overlay rendered *only* inside the main session pane
/// during a Peek -> Active Scrollback handoff (never over the right-hand inspector/activity panel).
///
/// Runs the entire reveal (`CAShapeLayer` outer scrim morph opening from the card's rect)
/// directly on the WindowServer GPU render server from frame 0, so heavy main-thread work
/// (mounting the pane, reflowing transcript rows, waking the host) never drops frames or stalls
/// the animation.
struct PeekRevealOverlay: NSViewRepresentable {
    let token: UUID
    let detailWidth: CGFloat
    var drawerWidth: CGFloat? = nil
    let surfaceBackground: NSColor
    let startCornerRadius: CGFloat
    let reduceMotion: Bool
    let onComplete: () -> Void

    /// Computes the floating Peek card's starting insets inside the main pane (`containerWidth`),
    /// given the full `detailWidth` where `PeekOverlay` laid out the card. Any portion of
    /// the card that extended past `containerWidth` is clamped so the reveal stays strictly inside
    /// the main pane and never sweeps over the inspector/activity panel.
    static func startInsets(
        containerWidth: CGFloat,
        detailWidth: CGFloat,
        drawerWidth: CGFloat? = nil
    ) -> EdgeInsets {
        let mainWidth = max(0, containerWidth)
        if let drawerWidth {
            let inset = PeekPlacement.drawerInset
            return EdgeInsets(
                top: inset, leading: min(inset, mainWidth), bottom: inset,
                trailing: max(0, mainWidth - inset - drawerWidth))
        }
        let vertical = PeekOverlay.cardVerticalInset
        let effectiveDetailWidth = detailWidth > 1 ? detailWidth : mainWidth
        let gutter = max(PeekOverlay.cardSideInset, (effectiveDetailWidth - PeekOverlay.cardMaxWidth) / 2)
        let leading = min(gutter, mainWidth)
        let trailing = max(0, mainWidth - max(leading, effectiveDetailWidth - gutter))
        return EdgeInsets(top: vertical, leading: leading, bottom: vertical, trailing: trailing)
    }

    /// Even-odd `CGPath` covering `outer` minus a rounded `inner` cutout. Keeps the corner radius
    /// strictly positive (`>= 0.01`) so start and end paths share identical segment topology for
    /// smooth GPU `CAShapeLayer` path interpolation.
    static func evenOddPath(outer: CGRect, inner: CGRect, cornerRadius: CGFloat) -> CGPath {
        let path = CGMutablePath()
        path.addRect(outer)
        let width = max(1, inner.width)
        let height = max(1, inner.height)
        let safeInner = CGRect(x: inner.minX, y: inner.minY, width: width, height: height)
        let maxRadius = min(width, height) * 0.5
        let clampedRadius = min(max(0.01, cornerRadius), maxRadius)
        path.addPath(CGPath(
            roundedRect: safeInner,
            cornerWidth: clampedRadius,
            cornerHeight: clampedRadius,
            transform: nil
        ))
        return path
    }

    func makeNSView(context: Context) -> PeekRevealHostView {
        let view = PeekRevealHostView()
        view.configure(with: self)
        return view
    }

    func updateNSView(_ nsView: PeekRevealHostView, context: Context) {
        nsView.configure(with: self)
    }

    static func dismantleNSView(_ nsView: PeekRevealHostView, coordinator: ()) {
        nsView.cancelPending()
    }
}

/// Flipped, click-through `NSView` driving the GPU `CAAnimation` for `PeekRevealOverlay`.
final class PeekRevealHostView: NSView {
    private struct Config {
        let token: UUID
        let detailWidth: CGFloat
        let drawerWidth: CGFloat?
        let surfaceBackground: NSColor
        let startCornerRadius: CGFloat
        let reduceMotion: Bool
        let onComplete: () -> Void
    }

    private let veilLayer = CAShapeLayer()
    private let reduceMotionLayer = CALayer()

    private var pendingConfig: Config?
    private var startedToken: UUID?
    private var completedToken: UUID?
    private var fallbackWork: DispatchWorkItem?
    /// Unit tests instantiate this view without attaching it to an `NSWindow`.
    var allowsOffscreenAnimationForTesting = false

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true

        veilLayer.fillRule = .evenOdd
        veilLayer.opacity = 0
        veilLayer.isHidden = true

        reduceMotionLayer.opacity = 0
        reduceMotionLayer.isHidden = true

        layer?.addSublayer(veilLayer)
        layer?.addSublayer(reduceMotionLayer)
        updateBackingScale()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        cancelPending()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(with overlay: PeekRevealOverlay) {
        let config = Config(
            token: overlay.token,
            detailWidth: overlay.detailWidth,
            drawerWidth: overlay.drawerWidth,
            surfaceBackground: overlay.surfaceBackground,
            startCornerRadius: overlay.startCornerRadius,
            reduceMotion: overlay.reduceMotion,
            onComplete: overlay.onComplete
        )
        let isNewToken = pendingConfig?.token != config.token
        pendingConfig = config
        if isNewToken && startedToken != config.token {
            // Stop any prior token's animations before starting or waiting for the new token.
            fallbackWork?.cancel()
            fallbackWork = nil
            startedToken = nil
            veilLayer.removeAllAnimations()
            reduceMotionLayer.removeAllAnimations()
            needsLayout = true
            startIfReady()
            scheduleFallbackIfNotStarted(for: config)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            updateBackingScale()
            startIfReady()
        } else {
            cancelPending()
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateBackingScale()
    }

    private func updateBackingScale() {
        let scale = DisplayScale.of(self)
        layer?.contentsScale = scale
        veilLayer.contentsScale = scale
        reduceMotionLayer.contentsScale = scale
    }

    override func layout() {
        super.layout()
        guard bounds.width > 1, bounds.height > 1 else { return }
        if pendingConfig?.token != startedToken {
            startIfReady()
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            veilLayer.frame = bounds
            reduceMotionLayer.frame = bounds
            CATransaction.commit()
        }
    }

    func cancelPending() {
        fallbackWork?.cancel()
        fallbackWork = nil
        if let active = startedToken ?? pendingConfig?.token {
            completedToken = active
        }
        veilLayer.removeAllAnimations()
        reduceMotionLayer.removeAllAnimations()
    }

    private func scheduleFallbackIfNotStarted(for config: Config) {
        let token = config.token
        let onComplete = config.onComplete
        guard startedToken != token else { return }
        fallbackWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.complete(token: token, callback: onComplete)
        }
        fallbackWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    private func startIfReady() {
        guard let config = pendingConfig,
              startedToken != config.token,
              window != nil || allowsOffscreenAnimationForTesting,
              bounds.width > 1,
              bounds.height > 1
        else { return }

        startedToken = config.token
        fallbackWork?.cancel()
        fallbackWork = nil
        updateBackingScale()

        let token = config.token
        let onComplete = config.onComplete
        let duration = Motion.scaled(config.reduceMotion ? 0.10 : Motion.peekExpandDuration)
        guard duration > 0.001 else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            veilLayer.removeAllAnimations()
            reduceMotionLayer.removeAllAnimations()
            veilLayer.isHidden = true
            reduceMotionLayer.isHidden = true
            CATransaction.commit()
            DispatchQueue.main.async { [weak self] in
                self?.complete(token: token, callback: onComplete)
            }
            return
        }

        var surfaceCGColor = config.surfaceBackground.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            surfaceCGColor = config.surfaceBackground.cgColor
        }
        let scrimCGColor = NSColor.black.withAlphaComponent(0.28).cgColor

        let insets = PeekRevealOverlay.startInsets(
            containerWidth: bounds.width,
            detailWidth: config.detailWidth,
            drawerWidth: config.drawerWidth
        )
        let startRect = CGRect(
            x: insets.leading,
            y: insets.top,
            width: max(1, bounds.width - insets.leading - insets.trailing),
            height: max(1, bounds.height - insets.top - insets.bottom)
        )

        let timing = Motion.easeOutCubic
        let fadeTiming = Motion.easeOut
        let fadeDuration = duration * 0.85

        // Prepare end-state model values with actions disabled so completion never snaps back.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        veilLayer.removeAllAnimations()
        reduceMotionLayer.removeAllAnimations()

        if config.reduceMotion {
            veilLayer.isHidden = true
            reduceMotionLayer.isHidden = false
            reduceMotionLayer.frame = bounds
            reduceMotionLayer.backgroundColor = surfaceCGColor
            reduceMotionLayer.opacity = 0
        } else {
            reduceMotionLayer.isHidden = true

            veilLayer.isHidden = false
            veilLayer.frame = bounds
            veilLayer.fillColor = scrimCGColor
            veilLayer.path = PeekRevealOverlay.evenOddPath(
                outer: bounds,
                inner: bounds,
                cornerRadius: 0.01
            )
            veilLayer.opacity = 0
        }
        CATransaction.commit()

        // Install GPU-composited Core Animations with exact completion handoff.
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            self?.complete(token: token, callback: onComplete)
        }

        if config.reduceMotion {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = Float(0.18)
            fade.toValue = Float(0)
            fade.duration = duration
            fade.timingFunction = fadeTiming
            reduceMotionLayer.add(fade, forKey: "peekReduceFade")
        } else {
            let startPath = PeekRevealOverlay.evenOddPath(
                outer: bounds,
                inner: startRect,
                cornerRadius: config.startCornerRadius
            )
            let endPath = PeekRevealOverlay.evenOddPath(
                outer: bounds,
                inner: bounds,
                cornerRadius: 0.01
            )
            let pathAnim = CABasicAnimation(keyPath: "path")
            pathAnim.fromValue = startPath
            pathAnim.toValue = endPath
            pathAnim.duration = duration
            pathAnim.timingFunction = timing
            veilLayer.add(pathAnim, forKey: "peekVeilPath")

            let veilFade = CABasicAnimation(keyPath: "opacity")
            veilFade.fromValue = Float(1)
            veilFade.toValue = Float(0)
            veilFade.duration = fadeDuration
            veilFade.timingFunction = fadeTiming
            veilLayer.add(veilFade, forKey: "peekVeilFade")
        }
        CATransaction.commit()

        // Safety net in case the layer is detached before Core Animation runs its completion block.
        let safety = DispatchWorkItem { [weak self] in
            self?.complete(token: token, callback: onComplete)
        }
        fallbackWork = safety
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.12, execute: safety)
    }

    private func complete(token: UUID, callback: () -> Void) {
        guard completedToken != token, pendingConfig?.token == token else { return }
        completedToken = token
        fallbackWork?.cancel()
        fallbackWork = nil
        callback()
    }
}

extension NSView {
    /// Uncover this view's text from `start` to its end with a soft edge, for a line that just
    /// got longer. Nil shows it all at once.
    func setWipeIn(from start: CGFloat?, after delay: CFTimeInterval = 0) {
        guard let layer, let start, window != nil, !Motion.appKitReduceMotion, bounds.width > 1 else {
            self.layer?.mask = nil
            return
        }
        // The edge runs off the end, so there is room for it past the text.
        let width = bounds.width + Motion.resultWipeEdge
        let mask = CAGradientLayer()
        mask.colors = [CGColor(gray: 1, alpha: 1), CGColor(gray: 1, alpha: 0)]
        mask.startPoint = CGPoint(x: 0, y: 0.5)
        mask.endPoint = CGPoint(x: 1, y: 0.5)
        // Taller than the line, for what a glyph draws outside its box.
        mask.frame = CGRect(x: 0, y: -bounds.height, width: width, height: bounds.height * 3)
        mask.locations = [1, 1]
        let wipe = CABasicAnimation(keyPath: "locations")
        wipe.fromValue = [start / width, (start + 1) / width]
        wipe.toValue = [bounds.width / width, 1]
        wipe.duration = Motion.scaled(Motion.resultWipeDuration)
        wipe.timingFunction = Motion.easeOut
        if delay > 0 {
            wipe.beginTime = CACurrentMediaTime() + Motion.scaled(delay)
            wipe.fillMode = .backwards
        }
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak layer] in
            if layer?.mask === mask { layer?.mask = nil }
        }
        layer.mask = mask
        mask.add(wipe, forKey: "pcode.row.wipe")
        CATransaction.commit()
    }
}

extension CALayer {
    /// Fade in part of a row that stays: a clock once there is time to show, a call's picture.
    func fadeInPart(after delay: CFTimeInterval = 0) {
        guard !Motion.appKitReduceMotion else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = Motion.scaled(Motion.callSettleDuration)
        fade.beginTime = convertTime(CACurrentMediaTime(), from: nil) + Motion.scaled(delay)
        fade.fillMode = .backwards
        fade.timingFunction = Motion.easeOut
        add(fade, forKey: "pcode.row.part")
    }
}
