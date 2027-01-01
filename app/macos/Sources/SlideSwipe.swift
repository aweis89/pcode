import AppKit

/// One two-finger gesture over a slide view: sideways it steps to another slide, and anything
/// else belongs to what is under it. Decided once per gesture, from plain values.
struct SlideSwipe {
    enum Action: Equatable {
        /// Not ours: the event goes where it was going.
        case pass
        /// Keep the event until the direction is known.
        case hold
        /// It wasn't sideways: let go of what was held, this event last.
        case release
        /// The slide moved this far from its place.
        case drag(CGFloat)
        /// The fingers lifted: go this many slides on, or settle back on 0.
        case finish(Int)
        /// Ours, with nothing to do.
        case swallow
    }

    /// Past this the next slide comes when the fingers lift.
    static let distanceToStep: CGFloat = 60
    /// A flick steps sooner: this far, if its last move was this big and just now.
    static let flickDistance: CGFloat = 20
    static let flickDelta: CGFloat = 10
    static let flickPause: TimeInterval = 0.08

    private enum Mode { case idle, holding, sliding, settled }
    private var mode = Mode.idle
    private var axis = SidebarSwipe()
    private var lastDelta: CGFloat = 0
    private var lastMoveAt: TimeInterval = 0

    /// `canStep` is asked only as a gesture begins.
    mutating func step(
        phase: NSEvent.Phase, momentum: NSEvent.Phase, dx: CGFloat, dy: CGFloat, at time: TimeInterval,
        canStep: () -> Bool
    ) -> Action {
        // The glide after a swipe would scroll the slide it stepped to.
        guard momentum.isEmpty else { return mode == .settled ? .swallow : .pass }
        // A mouse wheel's notches have no beginning or end.
        guard !phase.isEmpty else { return .pass }
        if phase == .mayBegin || (phase == .began && mode != .holding) {
            // The last gesture's end was lost: its slide is still out of place.
            let wasSliding = mode == .sliding
            axis = SidebarSwipe()
            lastDelta = 0
            mode = canStep() ? .holding : .idle
            if wasSliding {
                mode = .idle
                return .finish(0)
            }
        }
        switch mode {
        case .idle, .settled:
            return .pass
        case .holding:
            axis.move(x: dx, y: dy)
            if axis.horizontal == true {
                mode = .sliding
                return slide(phase: phase, dx: dx, at: time)
            }
            guard axis.horizontal == false || phase == .ended || phase == .cancelled else { return .hold }
            mode = .idle
            return .release
        case .sliding:
            axis.move(x: dx, y: dy)
            return slide(phase: phase, dx: dx, at: time)
        }
    }

    private mutating func slide(phase: NSEvent.Phase, dx: CGFloat, at time: TimeInterval) -> Action {
        if dx != 0 {
            lastDelta = dx
            lastMoveAt = time
        }
        switch phase {
        case .cancelled:
            mode = .settled
            return .finish(0)
        case .ended:
            mode = .settled
            return .finish(Self.slides(
                distance: axis.distance, lastDelta: time - lastMoveAt <= Self.flickPause ? lastDelta : 0))
        default:
            return .drag(axis.distance)
        }
    }

    /// Fingers going left bring the next slide, as they bring what is right of a page.
    static func slides(distance: CGFloat, lastDelta: CGFloat) -> Int {
        let direction = distance < 0 ? 1 : -1
        if abs(lastDelta) >= flickDelta {
            // Flicked back the way it came, it stays.
            guard (lastDelta < 0) == (distance < 0) else { return 0 }
            return abs(distance) >= flickDistance ? direction : 0
        }
        return abs(distance) >= distanceToStep ? direction : 0
    }
}

/// Gives a slide view its two-finger swipes, ahead of the scroll views inside it: those take the
/// whole gesture as soon as they see it begin.
@MainActor
final class SlideSwiper {
    private weak var view: NSView?
    private let canStep: (NSEvent) -> Bool
    private let onDrag: (CGFloat) -> Void
    private let onFinish: (Int) -> Void
    private var swipe = SlideSwipe()
    private var held: [NSEvent] = []
    private var isReplaying = false
    nonisolated(unsafe) private var monitor: Any?

    init(
        view: NSView, canStep: @escaping (NSEvent) -> Bool,
        onDrag: @escaping (CGFloat) -> Void, onFinish: @escaping (Int) -> Void
    ) {
        self.view = view
        self.canStep = canStep
        self.onDrag = onDrag
        self.onFinish = onFinish
    }

    deinit { monitor.map(NSEvent.removeMonitor) }

    /// Called as the view comes into a window or leaves it.
    func windowChanged() {
        monitor.map(NSEvent.removeMonitor)
        monitor = nil
        held = []
        swipe = SlideSwipe()
        guard view?.window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            MainActor.assumeIsolated { self?.takes(event) == true } ? nil : event
        }
    }

    /// Whether the event is the swipe's, so nothing else should have it. Not private so tests can
    /// send one.
    func takes(_ event: NSEvent) -> Bool {
        guard !isReplaying, let view, let window = view.window, event.window === window else { return false }
        let action = swipe.step(
            phase: event.phase, momentum: event.momentumPhase,
            dx: event.scrollingDeltaX, dy: event.scrollingDeltaY, at: event.timestamp,
            canStep: { event.hasPreciseScrollingDeltas && canStep(event) })
        switch action {
        case .pass:
            // What is held stays so: this can be a wheel's, or the glide of the gesture before.
            return false
        case .hold:
            if event.phase == .mayBegin { held = [] }
            held.append(event)
            return true
        case .release:
            let events = held + [event]
            held = []
            isReplaying = true
            defer { isReplaying = false }
            for event in events { window.sendEvent(event) }
            return true
        case .drag(let distance):
            held = []
            onDrag(distance)
            return true
        case .finish(let slides):
            held = []
            onFinish(slides)
            return true
        case .swallow:
            return true
        }
    }
}

/// How a slide comes to its place. Only its layer moves: its frame is already there.
@MainActor
enum SlideMotion {
    static let duration: TimeInterval = 0.22
    /// How far to the side a stepped-to slide starts.
    static let entrance: CGFloat = 90

    static func settle(_ view: NSView, from dx: CGFloat, fades: Bool = false) {
        guard view.window != nil, !Motion.appKitReduceMotion, let layer = view.layer else { return }
        let move = CABasicAnimation(keyPath: "transform.translation.x")
        move.fromValue = dx
        move.toValue = 0
        var animations: [CAAnimation] = [move]
        if fades {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            animations.append(fade)
        }
        let group = CAAnimationGroup()
        group.animations = animations
        group.duration = Motion.scaled(duration)
        group.timingFunction = Motion.easeOutCubic
        layer.add(group, forKey: "slide")
    }
}
