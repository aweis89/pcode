import AppKit
import SwiftUI

/// Pull the collapsed sub-agent bar open by scrolling down past the composer.
///
/// A trackpad gesture that starts over the composer (with its editor already at its end),
/// over the collapsed bar, or over a transcript already at its bottom grows the tray live
/// as the fingers travel, with resistance. Letting go past `openFraction` of the way (or
/// flinging) docks it; otherwise it springs back. Momentum never starts a pull, so a fling
/// that coasts into the bottom while reading leaves the drawer alone. Legacy mouse wheels
/// (no phases) are ignored.
struct PCodeAgentOverviewPull: Equatable {
    /// Where the gesture began, decided by the router on `.began`.
    enum Region: Equatable { case outside, bar, composer, transcriptAtBottom }

    enum Mode: Equatable {
        case idle
        /// The gesture began somewhere a pull can't start; let it all through.
        case ignoring
        /// Holding the opening events until the first movement shows the direction.
        case armed
        case pulling
        /// Released; swallow the rest of this gesture's momentum.
        case settling
    }

    enum Action: Equatable {
        case pass
        case hold
        /// Not a pull after all: replay what was held, then let this event through.
        case flushAndPass
        /// Show this much of the tray above the bar.
        case track(CGFloat)
        case open
        case close
        case swallow
    }

    static let openFraction: CGFloat = 0.35
    /// Points per second toward open that docks it however short the pull.
    static let flingVelocity: CGFloat = 700
    /// A fling needs at least this much travel, so a flick that barely moves doesn't open.
    static let flingMinimumPull: CGFloat = 12
    /// Velocity older than this at release counts as a pause, not a fling.
    static let velocityWindow: TimeInterval = 0.08

    private(set) var mode: Mode = .idle
    /// Raw finger travel toward open; `reveal` turns it into height with resistance.
    private(set) var pull: CGFloat = 0
    private var velocity: CGFloat = 0
    private var lastTime: TimeInterval?

    /// Rubber band: follows the fingers at first, then resists, never passing `distance`.
    static func reveal(pull: CGFloat, distance: CGFloat) -> CGFloat {
        guard distance > 0, pull > 0 else { return 0 }
        return distance * (1 - exp(-pull / distance))
    }

    mutating func reset() {
        mode = .idle
        pull = 0
        velocity = 0
        lastTime = nil
    }

    /// The drawer stopped being pullable mid-gesture; let the rest of it through.
    /// A release that docks the drawer disables it next update; keep swallowing that
    /// gesture's momentum so it doesn't scroll the freshly docked grid.
    mutating func abandon() {
        guard mode != .settling else { return }
        let wasActive = mode == .armed || mode == .pulling
        reset()
        if wasActive { mode = .ignoring }
    }

    /// `dy` is `scrollingDeltaY`: negative scrolls toward the document's end.
    /// `region` is only read on `.began`.
    mutating func step(
        phase: NSEvent.Phase,
        momentumPhase: NSEvent.Phase,
        dx: CGFloat,
        dy: CGFloat,
        time: TimeInterval,
        region: Region,
        enabled: Bool,
        distance: CGFloat
    ) -> Action {
        if phase.isEmpty && momentumPhase.isEmpty {
            if mode == .settling || mode == .ignoring { reset() }
            return .pass
        }

        if !momentumPhase.isEmpty {
            let ends = momentumPhase == .ended || momentumPhase == .cancelled
            guard mode == .settling else {
                if ends && mode == .ignoring { reset() }
                return .pass
            }
            if ends { reset() }
            return .swallow
        }

        switch phase {
        case .began:
            reset()
            guard enabled, distance > 0, region != .outside else {
                mode = .ignoring
                return .pass
            }
            mode = .armed
            return advanceArmed(dx: dx, dy: dy, time: time, distance: distance)

        case .changed:
            switch mode {
            case .armed:
                return advanceArmed(dx: dx, dy: dy, time: time, distance: distance)
            case .pulling:
                pull = max(0, pull - dy)
                track(dy: dy, time: time)
                return .track(Self.reveal(pull: pull, distance: distance))
            case .settling:
                return .swallow
            case .idle, .ignoring:
                return .pass
            }

        case .ended, .cancelled:
            switch mode {
            case .armed:
                reset()
                return .flushAndPass
            case .pulling:
                let opens = phase == .ended && shouldOpen(time: time, distance: distance)
                reset()
                if phase == .ended { mode = .settling }
                return opens ? .open : .close
            case .settling:
                return .swallow
            case .idle, .ignoring:
                reset()
                return .pass
            }

        default:
            // `.mayBegin` (fingers down, perhaps stopping an earlier momentum) or `.stationary`.
            if phase == .mayBegin { reset() }
            // Don't drop the held `.began` before the direction is known.
            return mode == .armed ? .hold : .pass
        }
    }

    private mutating func advanceArmed(dx: CGFloat, dy: CGFloat, time: TimeInterval, distance: CGFloat) -> Action {
        if dy < -0.01, abs(dy) >= abs(dx) {
            mode = .pulling
            pull = -dy
            lastTime = time
            return .track(Self.reveal(pull: pull, distance: distance))
        }
        if abs(dy) > 0.01 || abs(dx) > 0.01 {
            mode = .ignoring
            return .flushAndPass
        }
        return .hold
    }

    private mutating func track(dy: CGFloat, time: TimeInterval) {
        guard abs(dy) > 0.01 else { return }
        if let lastTime {
            let dt = max(1.0 / 240, time - lastTime)
            let instant = -dy / CGFloat(dt)
            velocity = velocity == 0 ? instant : 0.6 * instant + 0.4 * velocity
        }
        lastTime = time
    }

    private func shouldOpen(time: TimeInterval, distance: CGFloat) -> Bool {
        let recent = lastTime.map { time - $0 <= Self.velocityWindow } ?? false
        let speed = recent ? velocity : 0
        if speed <= -Self.flingVelocity { return false }
        if speed >= Self.flingVelocity && pull >= Self.flingMinimumPull { return true }
        return Self.reveal(pull: pull, distance: distance) >= Self.openFraction * distance
    }
}

/// Watches this pane's scroll events for `PCodeAgentOverviewPull`. Mounted behind the
/// overview split, so its bounds are the conversation plus the tray.
struct PCodeAgentOverviewPullRouter: NSViewRepresentable {
    let enabled: Bool
    /// Bar-to-docked travel.
    let distance: CGFloat
    let onTrack: (CGFloat) -> Void
    let onRelease: (_ open: Bool) -> Void

    func makeNSView(context: Context) -> RouterView { RouterView() }

    func updateNSView(_ view: RouterView, context: Context) {
        view.distance = distance
        view.onTrack = onTrack
        view.onRelease = onRelease
        view.enabled = enabled
    }

    final class RouterView: NSView {
        nonisolated(unsafe) private var monitor: Any?
        private var pull = PCodeAgentOverviewPull()
        private var held: [NSEvent] = []
        private var isReplaying = false
        var distance: CGFloat = 0
        var onTrack: ((CGFloat) -> Void)?
        var onRelease: ((Bool) -> Void)?
        var enabled = false {
            didSet {
                guard !enabled, oldValue else { return }
                let wasPulling = pull.mode == .pulling
                if pull.mode == .armed { flush() }
                pull.abandon()
                // Called from `updateNSView`; don't publish state mid-update.
                if wasPulling, let onRelease { DispatchQueue.main.async { onRelease(false) } }
            }
        }

        deinit {
            if let monitor {
                if Thread.isMainThread {
                    NSEvent.removeMonitor(monitor)
                } else {
                    nonisolated(unsafe) let detached = monitor
                    DispatchQueue.main.async { NSEvent.removeMonitor(detached) }
                }
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            pull.reset()
            held.removeAll()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                self?.route(event) == true ? nil : event
            }
        }

        private func flush() {
            let replay = held
            held.removeAll()
            isReplaying = true
            defer { isReplaying = false }
            for event in replay { window?.sendEvent(event) }
        }

        /// Returns true when the event was consumed.
        private func route(_ event: NSEvent) -> Bool {
            guard !isReplaying, event.window === window else { return false }
            // Only events in this pane start anything; the rest of a gesture we own follows it.
            let region: PCodeAgentOverviewPull.Region =
                event.phase == .began && enabled ? self.region(at: event.locationInWindow) : .outside
            let action = pull.step(
                phase: event.phase, momentumPhase: event.momentumPhase,
                dx: event.scrollingDeltaX, dy: event.scrollingDeltaY,
                time: event.timestamp, region: region, enabled: enabled, distance: distance)
            switch action {
            case .pass:
                held.removeAll()
                return false
            case .hold:
                if held.count < 16 { held.append(event) }
                return true
            case .flushAndPass:
                flush()
                return false
            case .track(let reveal):
                held.removeAll()
                onTrack?(reveal)
                return true
            case .open, .close:
                held.removeAll()
                onRelease?(action == .open)
                return true
            case .swallow:
                return true
            }
        }

        /// Where a gesture starting at `windowPoint` lands, for a collapsed tray.
        func region(at windowPoint: NSPoint) -> PCodeAgentOverviewPull.Region {
            let local = convert(windowPoint, from: nil)
            guard bounds.contains(local), let window else { return .outside }
            let bar = PCodeAgentOverviewSize.bar
            if isFlipped ? local.y >= bounds.maxY - bar : local.y <= bounds.minY + bar { return .bar }
            let root = window.contentView?.superview ?? window.contentView
            guard let hit = root?.hitTest(root?.superview?.convert(windowPoint, from: nil) ?? windowPoint)
            else { return .outside }
            var view: NSView? = hit
            // A scroller with room left below owns the gesture, unless it sits inside the
            // transcript (a code block's horizontal scroller hands vertical scrolls up).
            var scrollerOwns = false
            while let current = view {
                if let transcript = current as? PCodeTranscriptScrollView {
                    return transcript.isScrolledToBottom ? .transcriptAtBottom : .outside
                }
                if let editor = current as? PCodeComposerEditorView {
                    return Self.isAtEnd(editor) ? .composer : .outside
                }
                if current is Ghostty.SurfaceView { return .outside }
                if let scroller = current as? NSScrollView, !Self.isAtEnd(scroller) { scrollerOwns = true }
                view = current.superview
            }
            if scrollerOwns { return .outside }
            // Composer chrome: below the conversation's transcript.
            guard let transcript = conversationTranscript(),
                  let transcriptWindow = transcript.superview?.convert(transcript.frame, to: nil)
            else { return .outside }
            return windowPoint.y < transcriptWindow.minY ? .composer : .outside
        }

        private static func isAtEnd(_ editor: NSScrollView) -> Bool {
            guard let document = editor.documentView else { return true }
            let visible = editor.documentVisibleRect
            return document.isFlipped
                ? visible.maxY >= document.bounds.maxY - 0.5
                : visible.minY <= document.bounds.minY + 0.5
        }

        /// The transcript above the composer in this pane. Prunes views outside this pane and
        /// never descends into scroll views, so it stays cheap on a full transcript.
        private func conversationTranscript() -> PCodeTranscriptScrollView? {
            guard let root = window?.contentView else { return nil }
            let area = convert(bounds, to: nil)
            func search(_ view: NSView) -> PCodeTranscriptScrollView? {
                for child in view.subviews where !child.isHidden {
                    let frame = view.convert(child.frame, to: nil)
                    guard frame.intersects(area) else { continue }
                    if let transcript = child as? PCodeTranscriptScrollView { return transcript }
                    if child is NSScrollView { continue }
                    if let found = search(child) { return found }
                }
                return nil
            }
            return search(root)
        }
    }
}
