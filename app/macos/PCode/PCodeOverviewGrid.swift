import AppKit
import SwiftUI

/// Cards own their scroll views. The overview scrolls only when another row won't fit,
/// and then it takes the wheel from the cards: see `PCodeOverviewScrollRouter`.
/// Keep the same subviews when zooming, so a live transcript never has to replay on focus.
struct PCodeOverviewGrid<Item: Identifiable, Card: View>: View {
    let items: [Item]
    let focusedID: Item.ID?
    @ViewBuilder let card: (Item) -> Card
    @State private var position = ScrollPosition()

    var body: some View {
        GeometryReader { geometry in
            let focus = items.firstIndex { $0.id == focusedID }
            let layout = PCodeOverviewLayout(viewport: geometry.size, count: items.count, focus: focus)
            ScrollView(.vertical) {
                layout {
                    ForEach(items) { item in
                        let visible = focus == nil || item.id == focusedID
                        card(item)
                            .opacity(visible ? 1 : 0)
                            .allowsHitTesting(visible)
                            .disabled(!visible)
                            .accessibilityHidden(!visible)
                    }
                }
                .background(PCodeOverviewScrollRouter())
            }
            .scrollPosition($position)
            .onChange(of: focusedID) { previous, newID in
                // During zoom-out the native card still has its focused frame. Target
                // its destination row, not the old view's position at the top.
                guard newID == nil, let index = items.firstIndex(where: { $0.id == previous }) else { return }
                position.scrollTo(y: layout.frame(at: index).minY)
            }
        }
    }
}

/// With rows out of view, every card under the pointer has a scroller of its own, so no
/// gesture would reach the grid. Vertical scrolling then moves the grid; the reader zooms
/// a card (the grid then fits) to scroll inside it.
struct PCodeOverviewScrollRouter: NSViewRepresentable {
    func makeNSView(context: Context) -> RouterView { RouterView() }
    func updateNSView(_ view: RouterView, context: Context) {}

    /// Pure gesture state machine: holds undecided `.mayBegin`/`.began` events over an
    /// overflowing grid so neither the card nor the grid receives a split gesture.
    struct State: Equatable {
        enum Mode: Equatable {
            case idle
            case holding
            case grid(awaitingMomentum: Bool)
            case card(awaitingMomentum: Bool)
        }

        enum Action: Equatable {
            case pass
            case hold
            case flushToCardAndPass
            case flushToGridAndRoute
            case routeToGrid
            case swallow
        }

        private(set) var mode: Mode = .idle
        private var accumulatedX: CGFloat = 0
        private var accumulatedY: CGFloat = 0

        mutating func reset() {
            mode = .idle
            accumulatedX = 0
            accumulatedY = 0
        }

        mutating func step(
            phase: NSEvent.Phase,
            momentumPhase: NSEvent.Phase,
            dx: CGFloat,
            dy: CGFloat,
            overGrid: Bool,
            canScrollHorizontally: Bool
        ) -> Action {
            let adx = abs(dx)
            let ady = abs(dy)

            // Legacy mouse wheel (no trackpad phases): decide for this event alone.
            if phase.isEmpty && momentumPhase.isEmpty {
                reset()
                guard overGrid else { return .pass }
                return (adx > ady * 1.15 && adx > 0.01) ? .pass : .routeToGrid
            }

            // Trackpad momentum stays with whichever side owns the gesture, then resets.
            if !momentumPhase.isEmpty {
                let ends = momentumPhase == .ended || momentumPhase == .cancelled
                switch mode {
                case .grid:
                    if ends { reset() }
                    return .routeToGrid
                case .card:
                    if ends { reset() }
                    return .pass
                case .holding:
                    reset()
                    return .swallow
                case .idle:
                    return .pass
                }
            }

            if phase == .mayBegin {
                reset()
                guard overGrid else {
                    mode = .card(awaitingMomentum: false)
                    return .pass
                }
                mode = .holding
                return .hold
            }

            let startsFresh: Bool
            switch mode {
            case .idle, .grid(awaitingMomentum: true), .card(awaitingMomentum: true):
                startsFresh = true
            case .holding:
                startsFresh = false
            case .grid(awaitingMomentum: false), .card(awaitingMomentum: false):
                startsFresh = phase == .began
            }

            if startsFresh {
                reset()
                guard overGrid else {
                    if phase != .cancelled { mode = .card(awaitingMomentum: phase == .ended) }
                    return .pass
                }
                if phase == .cancelled || phase == .ended { return .pass }
                accumulatedX = adx
                accumulatedY = ady
                switch classify(canScrollHorizontally: canScrollHorizontally) {
                case .undecided:
                    mode = .holding
                    return .hold
                case .horizontal:
                    mode = .card(awaitingMomentum: false)
                    return .pass
                case .vertical:
                    mode = .grid(awaitingMomentum: false)
                    return .routeToGrid
                }
            }

            switch mode {
            case .holding:
                if phase == .cancelled || phase == .ended {
                    reset()
                    return .swallow
                }
                accumulatedX += adx
                accumulatedY += ady
                switch classify(canScrollHorizontally: canScrollHorizontally) {
                case .undecided:
                    return .hold
                case .horizontal:
                    mode = .card(awaitingMomentum: false)
                    return .flushToCardAndPass
                case .vertical:
                    mode = .grid(awaitingMomentum: false)
                    return .flushToGridAndRoute
                }

            case .grid:
                if phase == .cancelled {
                    reset()
                } else if phase == .ended {
                    mode = .grid(awaitingMomentum: true)
                }
                return .routeToGrid

            case .card:
                if phase == .cancelled {
                    reset()
                } else if phase == .ended {
                    mode = .card(awaitingMomentum: true)
                }
                return .pass

            case .idle:
                return .pass
            }
        }

        private enum Axis { case undecided, horizontal, vertical }

        private func classify(canScrollHorizontally: Bool) -> Axis {
            if canScrollHorizontally {
                if accumulatedX > accumulatedY * 1.15 && accumulatedX > 0.1 { return .horizontal }
            } else if accumulatedX > accumulatedY * 1.5 && accumulatedX > 0.5 {
                return .horizontal
            }
            if accumulatedY > 0.1 { return .vertical }
            return .undecided
        }
    }

    final class RouterView: NSView {
        nonisolated(unsafe) private var monitor: Any?
        private var state = State()
        private var pending: [NSEvent] = []
        private weak var pendingTarget: NSScrollView?
        private var pendingCanScrollHorizontally = false
        private weak var activeTarget: NSScrollView?
        private var isReplaying = false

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
            clearGesture()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                self?.route(event) == true ? nil : event
            }
        }

        private func clearGesture() {
            state.reset()
            pending.removeAll()
            pendingTarget = nil
            pendingCanScrollHorizontally = false
            activeTarget = nil
        }

        /// The grid's scroll view when it has rows out of view and `point` (in window
        /// coordinates) is over one of its cards rather than something drawn above it.
        func gridScrollView(at point: NSPoint) -> NSScrollView? {
            gridHit(at: point)?.scrollView
        }

        func gridHit(at point: NSPoint) -> (scrollView: NSScrollView, canScrollHorizontally: Bool)? {
            guard let outer = enclosingScrollView, let document = outer.documentView,
                  document.frame.height > outer.contentView.bounds.height + 1,
                  let hit = window?.contentView?.superview?.hitTest(point) ?? window?.contentView?.hitTest(point),
                  hit !== outer, hit.isDescendant(of: outer) else { return nil }
            var view: NSView? = hit
            var horizontal = false
            while let current = view, current !== outer {
                if let scroll = current as? NSScrollView, let doc = scroll.documentView,
                   doc.frame.width > scroll.contentView.bounds.width + 1 {
                    horizontal = true
                    break
                }
                view = current.superview
            }
            return (outer, horizontal)
        }

        private func route(_ event: NSEvent) -> Bool {
            guard !isReplaying, event.window === window else { return false }
            let wasHolding = state.mode == .holding
            let isLegacy = event.phase.isEmpty && event.momentumPhase.isEmpty
            let needsHit: Bool
            if isLegacy || event.phase == .mayBegin || (event.phase == .began && !wasHolding) {
                needsHit = true
            } else {
                switch state.mode {
                case .idle, .grid(awaitingMomentum: true), .card(awaitingMomentum: true):
                    needsHit = event.momentumPhase.isEmpty
                case .holding, .grid(awaitingMomentum: false), .card(awaitingMomentum: false):
                    needsHit = false
                }
            }

            let hit = needsHit ? gridHit(at: event.locationInWindow) : nil
            let useHeld = wasHolding && !needsHit
            let overGrid = useHeld ? (pendingTarget != nil) : (hit != nil)
            let canScrollHorizontally = useHeld ? pendingCanScrollHorizontally : (hit?.canScrollHorizontally ?? false)

            let action = state.step(
                phase: event.phase,
                momentumPhase: event.momentumPhase,
                dx: event.scrollingDeltaX,
                dy: event.scrollingDeltaY,
                overGrid: overGrid,
                canScrollHorizontally: canScrollHorizontally)

            switch action {
            case .hold:
                if !wasHolding || event.phase == .mayBegin {
                    pending.removeAll()
                    pendingTarget = hit?.scrollView
                    pendingCanScrollHorizontally = hit?.canScrollHorizontally ?? false
                    activeTarget = nil
                }
                if pending.count < 16 { pending.append(event) }
                return true

            case .flushToGridAndRoute:
                let replay = pending
                let target = pendingTarget ?? hit?.scrollView
                pending.removeAll()
                pendingTarget = nil
                pendingCanScrollHorizontally = false
                guard let target else {
                    clearGesture()
                    return false
                }
                activeTarget = state.mode == .idle ? nil : target
                for held in replay { target.scrollWheel(with: held) }
                target.scrollWheel(with: event)
                return true

            case .routeToGrid:
                pending.removeAll()
                pendingTarget = nil
                pendingCanScrollHorizontally = false
                let target = needsHit ? hit?.scrollView : (activeTarget ?? hit?.scrollView)
                guard let target else {
                    clearGesture()
                    return false
                }
                activeTarget = state.mode == .idle ? nil : target
                target.scrollWheel(with: event)
                return true

            case .flushToCardAndPass:
                let replay = pending
                pending.removeAll()
                pendingTarget = nil
                pendingCanScrollHorizontally = false
                activeTarget = nil
                isReplaying = true
                defer { isReplaying = false }
                for held in replay { window?.sendEvent(held) }
                return false

            case .pass:
                pending.removeAll()
                pendingTarget = nil
                pendingCanScrollHorizontally = false
                if state.mode == .idle || needsHit { activeTarget = nil }
                return false

            case .swallow:
                clearGesture()
                return true
            }
        }
    }
}

struct PCodeOverviewLayout: Layout {
    static let gap: CGFloat = 10
    /// Narrower or shorter than this and a card stops being readable, which matters more
    /// than seeing every worker at once: a laptop-width pane shows two across.
    static let minimumCard = CGSize(width: 520, height: 224)
    /// Rows get at least this much while the viewport has it, rather than squeezing in another.
    static let comfortableHeight: CGFloat = 280
    let viewport: CGSize
    let count: Int
    let columns: Int
    let rows: Int
    let cardSize: CGSize
    let focus: Int?

    init(viewport: CGSize, count: Int, focus: Int? = nil) {
        self.viewport = viewport
        self.count = count
        self.focus = focus
        let gap = Self.gap
        let capacity = Int((viewport.width + gap) / (Self.minimumCard.width + gap))
        columns = max(1, min(count, capacity))
        rows = max(1, (count + columns - 1) / columns)
        let floor = Self.minimumCard.height
        let fittingRows = min(rows, max(1, Int((viewport.height + gap) / (Self.comfortableHeight + gap))))
        // Leave a hint of the next row below the fold, but not at the expense of readable text.
        let readable = fittingRows > 1 ? Self.comfortableHeight : floor
        let spare = max(0, viewport.height - CGFloat(fittingRows) * (readable + gap) + gap)
        let hint = rows > fittingRows ? min(46, spare) : 0
        cardSize = CGSize(
            width: max(0, (viewport.width + gap) / CGFloat(columns) - gap),
            height: max(0, (viewport.height + gap - hint) / CGFloat(fittingRows) - gap))
    }

    var contentSize: CGSize {
        if focus != nil { return viewport }
        return CGSize(width: viewport.width, height: CGFloat(rows) * (cardSize.height + Self.gap) - Self.gap)
    }

    func frame(at index: Int) -> CGRect {
        if index == focus { return CGRect(origin: .zero, size: viewport) }
        // A short last row shares the full width instead of leaving a hole beside it.
        let row = index / columns
        let inRow = row == rows - 1 ? count - row * columns : columns
        let width = max(0, (viewport.width + Self.gap) / CGFloat(max(1, inRow)) - Self.gap)
        return CGRect(x: CGFloat(index % columns) * (width + Self.gap),
                      y: CGFloat(row) * (cardSize.height + Self.gap),
                      width: width, height: cardSize.height)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        contentSize
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (index, view) in subviews.enumerated() {
            let rect = frame(at: index).offsetBy(dx: bounds.minX, dy: bounds.minY)
            view.place(at: rect.origin, anchor: .topLeading, proposal: ProposedViewSize(rect.size))
        }
    }
}
