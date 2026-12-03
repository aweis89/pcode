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
    /// Structural slide panels: sidebar toggle/search width, `/btw` drawer, file column.
    static let panelDuration: TimeInterval = 0.22
    /// Modal overlays (Directory Picker, Quick Add, Quick Open, terminal/picker popups).
    static let overlayEnterDuration: TimeInterval = 0.20
    static let overlayExitDuration: TimeInterval = 0.12
    /// Anchored popovers and completion menus.
    static let popoverEnterDuration: TimeInterval = 0.22
    static let popoverExitDuration: TimeInterval = 0.11
    static let popoverResizeDuration: TimeInterval = 0.18
    static let selectionGlideDuration: TimeInterval = 0.16
    /// Floating status toasts and pending prompt pills.
    static let toastEnterDuration: TimeInterval = 0.22
    static let toastExitDuration: TimeInterval = 0.13
    static let promptQueueDuration: TimeInterval = 0.28
    /// Hover/pinned Peek card enter, normal fade-away, and expansion into active scrollback.
    static let peekEnterDuration: TimeInterval = 0.22
    static let peekExitDuration: TimeInterval = 0.13
    static let peekExpandDuration: TimeInterval = 0.22
    /// Startup boot cover fade in/out.
    static let startupFadeInDuration: TimeInterval = 0.16
    static let startupFadeOutDuration: TimeInterval = 0.20
    /// Sidebar status-group reorder base spring.
    static let listReorderDuration: TimeInterval = 0.17
    /// Transcript tool-group fold/collapse and chevron rotation.
    static let foldDuration: CFTimeInterval = 0.20
    static let chevronDuration: CFTimeInterval = 0.18
    /// Ambient breathing pulse for running/active indicators.
    static let pulseDuration: TimeInterval = 0.90

    // MARK: - CoreAnimation Curves & Helpers

    /// Ease-out cubic (0.22, 1, 0.36, 1): immediate launch with smooth deceleration.
    static var easeOutCubic: CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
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

    /// Structural panels and drawers (sidebar, `/btw` drawer, file list column).
    static func panel(reduceMotion: Bool = false) -> Animation? {
        reduceMotion ? nil : .snappy(duration: scaled(panelDuration), extraBounce: 0)
    }

    /// Modal overlays and centered cards (livelier pop-in, crisp fast fade-away).
    static func overlay(isOpen: Bool, reduceMotion: Bool = false) -> Animation {
        if reduceMotion {
            return .easeOut(duration: scaled(isOpen ? 0.12 : 0.08))
        }
        return isOpen
            ? .snappy(duration: scaled(overlayEnterDuration), extraBounce: 0.04)
            : .easeOut(duration: scaled(overlayExitDuration))
    }

    /// Anchored popovers and menus (springy open, crisp fast fade-away).
    static func popover(isOpen: Bool, reduceMotion: Bool = false) -> Animation {
        if reduceMotion {
            return .easeOut(duration: scaled(isOpen ? 0.12 : 0.08))
        }
        return isOpen
            ? .spring(duration: scaled(popoverEnterDuration), bounce: 0.14)
            : .easeOut(duration: scaled(popoverExitDuration))
    }

    /// Smooth frame/position adjustment while a popover stays open (e.g. filtering completion rows).
    static func popoverResize(reduceMotion: Bool = false) -> Animation? {
        reduceMotion ? nil : .snappy(duration: scaled(popoverResizeDuration), extraBounce: 0.04)
    }

    /// Selection highlight gliding between rows in a menu or segmented picker.
    static func selectionGlide(reduceMotion: Bool = false) -> Animation? {
        reduceMotion ? nil : .snappy(duration: scaled(selectionGlideDuration), extraBounce: 0)
    }

    /// Floating toasts and transient notices (springy lift in, fast calm fade-away).
    static func toast(isVisible: Bool, reduceMotion: Bool = false) -> Animation {
        if reduceMotion {
            return .easeOut(duration: scaled(isVisible ? 0.12 : 0.09))
        }
        return isVisible
            ? .spring(duration: scaled(toastEnterDuration), bounce: 0.14)
            : .easeOut(duration: scaled(toastExitDuration))
    }

    /// Pending/queued prompt pills rising above the composer.
    static func promptQueue(reduceMotion: Bool = false) -> Animation? {
        reduceMotion ? nil : .spring(duration: scaled(promptQueueDuration), bounce: 0.12)
    }

    /// Hover/pinned Peek card appearing beside the sidebar and fading away on normal dismiss.
    static func peek(isOpen: Bool, reduceMotion: Bool = false) -> Animation {
        if reduceMotion {
            return .easeOut(duration: scaled(isOpen ? 0.12 : 0.09))
        }
        return isOpen
            ? .snappy(duration: scaled(peekEnterDuration), extraBounce: 0.03)
            : .easeOut(duration: scaled(peekExitDuration))
    }

    /// Peek card expanding seamlessly into the full-bleed active scrollback pane.
    static func peekExpand(reduceMotion: Bool = false) -> Animation {
        reduceMotion
            ? .easeOut(duration: scaled(0.14))
            : .snappy(duration: scaled(peekExpandDuration), extraBounce: 0)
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
        let yOffset: CGFloat = reduceMotion ? 0 : (hidden ? (upward ? 6 : -6) : 0)
        let scale: CGFloat = reduceMotion ? 1 : (hidden ? 0.94 : 1)
        let blur: CGFloat = reduceMotion ? 0 : (hidden ? 1.5 : 0)
        content
            .opacity(hidden ? 0 : 1)
            .scaleEffect(scale, anchor: anchor)
            .offset(y: yOffset)
            .blur(radius: blur)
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

/// Inverse even-odd mask matching the area *outside* the expanding Peek card bounds.
private struct PCodePeekRevealOuterVeilShape: Shape {
    var progress: CGFloat
    let startInsets: EdgeInsets
    let startCornerRadius: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.addRect(rect)
        path.addPath(
            PCodePeekRevealClipShape(
                progress: progress,
                startInsets: startInsets,
                startCornerRadius: startCornerRadius
            ).path(in: rect)
        )
        return path
    }
}

/// Transient, hit-test-free overlay rendered *only* inside the main session pane during a
/// Peek -> Active Scrollback handoff (never over the right-hand inspector/activity panel).
///
/// Expands the floating Peek card's rounded outline and dimmed outer backdrop smoothly to the
/// main pane's bounds without wrapping `PCodeSessionPaneView` or its AppKit/Metal subviews in
/// permanent `.clipShape`/`.shadow` layers.
struct PCodePeekRevealOverlay: View, Animatable {
    var progress: CGFloat
    let borderColor: Color
    let surfaceBackground: Color
    let showsOuterVeil: Bool
    let softInnerVeil: Bool
    let startInsets: EdgeInsets
    let startCornerRadius: CGFloat
    let reduceMotion: Bool

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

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
        return EdgeInsets(top: 14, leading: leading, bottom: 14, trailing: trailing)
    }

    var body: some View {
        let t = max(0, min(1, progress))
        let inv = 1 - t
        let fade = inv * inv
        let active = inv > 0.001

        ZStack {
            if active && reduceMotion {
                surfaceBackground
                    .opacity(0.22 * inv)
            } else if active {
                if showsOuterVeil {
                    PCodePeekRevealOuterVeilShape(
                        progress: t,
                        startInsets: startInsets,
                        startCornerRadius: startCornerRadius
                    )
                    .fill(Color.black.opacity(0.28 * fade), style: FillStyle(eoFill: true))
                }

                let frameShape = PCodePeekRevealClipShape(
                    progress: t,
                    startInsets: startInsets,
                    startCornerRadius: startCornerRadius
                )

                if softInnerVeil {
                    frameShape
                        .fill(surfaceBackground.opacity(0.14 * fade))
                }

                frameShape
                    .stroke(borderColor.opacity(fade), lineWidth: 1)
            }
        }
        .clipped()
        .allowsHitTesting(false)
    }
}
