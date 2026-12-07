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
enum PCodeMotion {
    // MARK: - Global Tempo

    /// Multiplier applied to every duration in `PCodeMotion` (`1.0` = shipping tempo).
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
    /// Structural slide panels: sidebar toggle/search width, inspector, `/btw` drawer, file column.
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
    /// Hover/pinned Peek card enter, normal fade-away, and expansion into active scrollback.
    static let peekEnterDuration: TimeInterval = 0.16
    static let peekExitDuration: TimeInterval = 0.10
    static let peekExpandDuration: TimeInterval = 0.16
    /// Startup boot cover fade in/out.
    static let startupFadeInDuration: TimeInterval = 0.16
    static let startupFadeOutDuration: TimeInterval = 0.20
    /// Sidebar status-group reorder base spring.
    static let listReorderDuration: TimeInterval = 0.17
    /// Transcript tool-group fold/collapse and chevron rotation.
    static let foldDuration: CFTimeInterval = 0.20
    static let chevronDuration: CFTimeInterval = 0.18
    /// A tool row trading its running look (spinner, accent) for its settled one, in place.
    static let settleDuration: CFTimeInterval = 0.15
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

    /// Fade a row from what it shows now to what it is about to be configured as. Call before
    /// changing the row; compositor-only, so layout and height are untouched.
    static func crossfadeSettle(_ view: NSView) {
        guard view.window != nil, !appKitReduceMotion, let layer = view.layer else { return }
        let fade = CATransition()
        fade.type = .fade
        fade.duration = scaled(settleDuration)
        fade.timingFunction = easeOut
        layer.add(fade, forKey: "pcode.row.settle")
    }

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

    /// Structural panels and drawers (sidebar, inspector, `/btw` drawer, file list column).
    static func panel(reduceMotion: Bool = false) -> Animation? {
        reduceMotion ? nil : easeOutCubicSwiftUI(duration: panelDuration)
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

    /// Hover/pinned Peek card appearing beside the sidebar and fading away on normal dismiss.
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

    /// Ambient breathing pulse (paused completely under Reduce Motion).
    static func pulse(reduceMotion: Bool = false) -> Animation? {
        reduceMotion ? nil : .easeInOut(duration: scaled(pulseDuration)).repeatForever(autoreverses: true)
    }

    // MARK: - Reusable SwiftUI Transitions

    /// Centered/top modal card pop-in and fade-away (Directory Picker, Quick Add, Quick Open, Popup).
    static func modalTransition(reduceMotion: Bool) -> PCodeModalCardTransition {
        PCodeModalCardTransition(reduceMotion: reduceMotion)
    }

    /// Anchored popover pop-in and fade-away (Completion, Usage Card, File List Dropdown).
    static func popoverTransition(
        anchor: UnitPoint,
        upward: Bool = false,
        reduceMotion: Bool
    ) -> PCodeAnchoredPopoverTransition {
        PCodeAnchoredPopoverTransition(anchor: anchor, upward: upward, reduceMotion: reduceMotion)
    }

    /// Floating toast rise-in and quiet fade-away.
    static func toastTransition(reduceMotion: Bool) -> PCodeToastTransition {
        PCodeToastTransition(reduceMotion: reduceMotion)
    }

    /// Peek card slide-in from the sidebar edge and quiet tuck-back fade-away on dismiss.
    static func peekTransition(reduceMotion: Bool) -> PCodePeekCardTransition {
        PCodePeekCardTransition(reduceMotion: reduceMotion)
    }
}

// MARK: - Transition Implementations

/// Modal card entrance/exit: subtle upward settle + scale + opacity (pure fade under Reduce Motion).
struct PCodeModalCardTransition: Transition {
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
struct PCodeAnchoredPopoverTransition: Transition {
    let anchor: UnitPoint
    let upward: Bool
    let reduceMotion: Bool

    func body(content: Content, phase: TransitionPhase) -> some View {
        let hidden = !phase.isIdentity
        let yOffset: CGFloat = reduceMotion ? 0 : (hidden ? (upward ? 5 : -5) : 0)
        let scale: CGFloat = reduceMotion ? 1 : (hidden ? 0.96 : 1)
        content
            .opacity(hidden ? 0 : 1)
            .scaleEffect(scale, anchor: anchor)
            .offset(y: yOffset)
    }
}

/// Floating toast transition: gentle rise from below with subtle scale on enter, quiet fade-away.
struct PCodeToastTransition: Transition {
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

/// Floating Peek card transition beside the sidebar.
///
/// - Entering: glides out from the sidebar edge (`-14pt -> 0`) with a subtle leading-anchored scale.
/// - Normal dismiss: tucks softly back toward the sidebar (`-8pt`) and fades away.
struct PCodePeekCardTransition: Transition {
    let reduceMotion: Bool

    func body(content: Content, phase: TransitionPhase) -> some View {
        let hidden = !phase.isIdentity
        let xOffset: CGFloat
        let scale: CGFloat
        if reduceMotion || !hidden {
            xOffset = 0
            scale = 1
        } else {
            switch phase {
            case .willAppear:
                xOffset = -14
                scale = 0.975
            case .didDisappear:
                xOffset = -8
                scale = 0.985
            case .identity:
                xOffset = 0
                scale = 1
            }
        }
        return content
            .opacity(hidden ? 0 : 1)
            .scaleEffect(scale, anchor: .leading)
            .offset(x: xOffset)
    }
}

// MARK: - Peek -> Active Scrollback Morph

/// Animatable rounded rectangle that expands from a floating Peek card's bounds to full-bleed.
struct PCodePeekRevealClipShape: Shape {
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
/// Runs the entire reveal (`CAShapeLayer` outer scrim morph + `CALayer` card border expansion)
/// directly on the WindowServer GPU render server from frame 0, so heavy main-thread work
/// (mounting the pane, reflowing transcript rows, waking the host) never drops frames or stalls
/// the animation.
struct PCodePeekRevealOverlay: NSViewRepresentable {
    let token: UUID
    let detailWidth: CGFloat
    let wasTerminalPane: Bool
    let borderColor: NSColor
    let surfaceBackground: NSColor
    let showsOuterVeil: Bool
    let startCornerRadius: CGFloat
    let reduceMotion: Bool
    let onComplete: () -> Void

    /// Computes the floating Peek card's starting insets inside the main pane (`containerWidth`),
    /// given the full `detailWidth` where `PCodePeekOverlay` laid out the card. Any portion of
    /// the card that extended past `containerWidth` is clamped so the reveal stays strictly inside
    /// the main pane and never sweeps over the inspector/activity panel.
    static func startInsets(
        containerWidth: CGFloat,
        detailWidth: CGFloat,
        wasTerminalPane: Bool
    ) -> EdgeInsets {
        if wasTerminalPane {
            return EdgeInsets(top: 1, leading: 1, bottom: 1, trailing: 1)
        }
        let mainWidth = max(0, containerWidth)
        let effectiveDetailWidth = detailWidth > 1 ? detailWidth : mainWidth
        let cardWidth = min(PCodePeekOverlay.cardMaxWidth, max(0, effectiveDetailWidth - 24))
        let leading = min(8, mainWidth)
        let trailing = max(0, mainWidth - leading - cardWidth)
        let vertical = PCodePeekOverlay.cardVerticalInset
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

    func makeNSView(context: Context) -> PCodePeekRevealHostView {
        let view = PCodePeekRevealHostView()
        view.configure(with: self)
        return view
    }

    func updateNSView(_ nsView: PCodePeekRevealHostView, context: Context) {
        nsView.configure(with: self)
    }

    static func dismantleNSView(_ nsView: PCodePeekRevealHostView, coordinator: ()) {
        nsView.cancelPending()
    }
}

/// Flipped, click-through `NSView` driving the GPU `CAAnimation` for `PCodePeekRevealOverlay`.
final class PCodePeekRevealHostView: NSView {
    private struct Config {
        let token: UUID
        let detailWidth: CGFloat
        let wasTerminalPane: Bool
        let borderColor: NSColor
        let surfaceBackground: NSColor
        let showsOuterVeil: Bool
        let startCornerRadius: CGFloat
        let reduceMotion: Bool
        let onComplete: () -> Void
    }

    private let veilLayer = CAShapeLayer()
    private let frameLayer = CALayer()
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

        frameLayer.borderWidth = 1
        frameLayer.cornerCurve = .continuous
        frameLayer.backgroundColor = nil
        frameLayer.opacity = 0
        frameLayer.isHidden = true

        reduceMotionLayer.opacity = 0
        reduceMotionLayer.isHidden = true

        layer?.addSublayer(veilLayer)
        layer?.addSublayer(frameLayer)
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

    func configure(with overlay: PCodePeekRevealOverlay) {
        let config = Config(
            token: overlay.token,
            detailWidth: overlay.detailWidth,
            wasTerminalPane: overlay.wasTerminalPane,
            borderColor: overlay.borderColor,
            surfaceBackground: overlay.surfaceBackground,
            showsOuterVeil: overlay.showsOuterVeil,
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
            frameLayer.removeAllAnimations()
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
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        layer?.contentsScale = scale
        veilLayer.contentsScale = scale
        frameLayer.contentsScale = scale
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
        frameLayer.removeAllAnimations()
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
        let duration = PCodeMotion.scaled(config.reduceMotion ? 0.10 : PCodeMotion.peekExpandDuration)
        guard duration > 0.001 else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            veilLayer.removeAllAnimations()
            frameLayer.removeAllAnimations()
            reduceMotionLayer.removeAllAnimations()
            veilLayer.isHidden = true
            frameLayer.isHidden = true
            reduceMotionLayer.isHidden = true
            CATransaction.commit()
            DispatchQueue.main.async { [weak self] in
                self?.complete(token: token, callback: onComplete)
            }
            return
        }

        var borderCGColor = config.borderColor.cgColor
        var surfaceCGColor = config.surfaceBackground.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            borderCGColor = config.borderColor.cgColor
            surfaceCGColor = config.surfaceBackground.cgColor
        }
        let scrimCGColor = NSColor.black.withAlphaComponent(0.28).cgColor

        let insets = PCodePeekRevealOverlay.startInsets(
            containerWidth: bounds.width,
            detailWidth: config.detailWidth,
            wasTerminalPane: config.wasTerminalPane
        )
        let startRect = CGRect(
            x: insets.leading,
            y: insets.top,
            width: max(1, bounds.width - insets.leading - insets.trailing),
            height: max(1, bounds.height - insets.top - insets.bottom)
        )
        let endBounds = CGRect(origin: .zero, size: bounds.size)
        let endCenter = CGPoint(x: bounds.midX, y: bounds.midY)
        let startBounds = CGRect(origin: .zero, size: startRect.size)
        let startCenter = CGPoint(x: startRect.midX, y: startRect.midY)

        let timing = PCodeMotion.easeOutCubic
        let fadeTiming = PCodeMotion.easeOut
        let fadeDuration = duration * 0.85

        // Prepare end-state model values with actions disabled so completion never snaps back.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        veilLayer.removeAllAnimations()
        frameLayer.removeAllAnimations()
        reduceMotionLayer.removeAllAnimations()

        if config.reduceMotion {
            veilLayer.isHidden = true
            frameLayer.isHidden = true
            reduceMotionLayer.isHidden = false
            reduceMotionLayer.frame = bounds
            reduceMotionLayer.backgroundColor = surfaceCGColor
            reduceMotionLayer.opacity = 0
        } else {
            reduceMotionLayer.isHidden = true

            if config.showsOuterVeil {
                veilLayer.isHidden = false
                veilLayer.frame = bounds
                veilLayer.fillColor = scrimCGColor
                veilLayer.path = PCodePeekRevealOverlay.evenOddPath(
                    outer: bounds,
                    inner: bounds,
                    cornerRadius: 0.01
                )
                veilLayer.opacity = 0
            } else {
                veilLayer.isHidden = true
            }

            frameLayer.isHidden = false
            frameLayer.borderColor = borderCGColor
            frameLayer.bounds = endBounds
            frameLayer.position = endCenter
            frameLayer.cornerRadius = 0
            frameLayer.opacity = 0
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
            if config.showsOuterVeil {
                let startPath = PCodePeekRevealOverlay.evenOddPath(
                    outer: bounds,
                    inner: startRect,
                    cornerRadius: config.startCornerRadius
                )
                let endPath = PCodePeekRevealOverlay.evenOddPath(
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

            let boundsAnim = CABasicAnimation(keyPath: "bounds")
            boundsAnim.fromValue = NSValue(rect: startBounds)
            boundsAnim.toValue = NSValue(rect: endBounds)
            boundsAnim.duration = duration
            boundsAnim.timingFunction = timing
            frameLayer.add(boundsAnim, forKey: "peekFrameBounds")

            let positionAnim = CABasicAnimation(keyPath: "position")
            positionAnim.fromValue = NSValue(point: startCenter)
            positionAnim.toValue = NSValue(point: endCenter)
            positionAnim.duration = duration
            positionAnim.timingFunction = timing
            frameLayer.add(positionAnim, forKey: "peekFramePosition")

            let radiusAnim = CABasicAnimation(keyPath: "cornerRadius")
            radiusAnim.fromValue = config.startCornerRadius
            radiusAnim.toValue = CGFloat(0)
            radiusAnim.duration = duration
            radiusAnim.timingFunction = timing
            frameLayer.add(radiusAnim, forKey: "peekFrameRadius")

            let frameFade = CABasicAnimation(keyPath: "opacity")
            frameFade.fromValue = Float(1)
            frameFade.toValue = Float(0)
            frameFade.duration = fadeDuration
            frameFade.timingFunction = fadeTiming
            frameLayer.add(frameFade, forKey: "peekFrameFade")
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
