import AppKit
import SwiftUI

/// Cards own their scroll views. The overview scrolls only when another row won't fit,
/// and then it takes the wheel from the cards: see `PCodeOverviewScrollRouter`.
/// Keep the same subviews when zooming, so a live transcript never has to replay on focus.
struct PCodeOverviewGrid<Item: Identifiable, Card: View>: View {
    let items: [Item]
    let focusedID: Item.ID?
    /// Folded cards (finished workers) group into compact rows below the open cards.
    var foldedIDs: Set<Item.ID> = []
    @ViewBuilder let card: (Item) -> Card
    @State private var position = ScrollPosition()

    var body: some View {
        GeometryReader { geometry in
            let focus = items.firstIndex { $0.id == focusedID }
            let layout = PCodeOverviewLayout(
                viewport: geometry.size, folded: items.map { foldedIDs.contains($0.id) }, focus: focus)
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

/// Tiles the open cards evenly over the viewport: 1 card takes the whole height, 2 sit side
/// by side, 3 span 3 columns on wide panes (or 2+1 when narrower), 4 form a balanced 2×2, and
/// a short last row shares the full width. Sizes depend only on the viewport and the team, so
/// neighbours line up and streaming output never resizes a card. Folded finished cards pack
/// into compact rows below, on the same left and right edges.
struct PCodeOverviewLayout: Layout {
    static let gap: CGFloat = 10
    static let minimumCardWidth: CGFloat = 280
    // Keep previews readable on large displays. Explicit focus still fills the viewport.
    static let maximumCardWidth: CGFloat = 760
    static let minimumFoldedWidth: CGFloat = 260
    static let maxColumns = 3
    /// Floor for an open row; past this the grid scrolls.
    static let minimumRowHeight: CGFloat = 140
    /// A folded card is just its header bar.
    static let foldedHeight: CGFloat = 32
    let viewport: CGSize
    let count: Int
    let columns: Int
    let rows: Int
    let focus: Int?
    private let frames: [CGRect]
    private let rowsHeight: CGFloat

    /// How many cards at least `minimum` wide fit side by side in `width`.
    private static func capacity(width: CGFloat, minimum: CGFloat) -> Int {
        min(maxColumns, max(1, Int((width + gap) / (minimum + gap))))
    }

    /// Adaptive column count for `count` open cards in `width`.
    static func columnCount(for count: Int, width: CGFloat) -> Int {
        guard count > 1 else { return 1 }
        let capacity = capacity(width: width, minimum: minimumCardWidth)
        if count == 4 && capacity >= 2 { return 2 }
        return min(count, capacity)
    }

    /// The width shared by every row: the viewport, unless `columns` cards would get too wide.
    private static func blockWidth(in width: CGFloat, columns: Int) -> CGFloat {
        min(max(0, width), CGFloat(columns) * (maximumCardWidth + gap) - gap)
    }

    init(viewport: CGSize, folded: [Bool], focus: Int? = nil) {
        self.viewport = viewport
        self.count = folded.count
        self.focus = focus
        let open = folded.indices.filter { !folded[$0] }
        let closed = folded.indices.filter { folded[$0] }
        let openColumns = Self.columnCount(for: open.count, width: viewport.width)
        // Folded cards alone set the block's width; under open cards they fit inside theirs.
        let available = open.isEmpty ? viewport.width : Self.blockWidth(in: viewport.width, columns: openColumns)
        let foldedColumns = max(1, min(
            closed.count, Self.capacity(width: available, minimum: Self.minimumFoldedWidth)))
        self.columns = open.isEmpty ? foldedColumns : openColumns

        let openRows = Self.chunks(open, by: openColumns)
        let foldedRows = Self.chunks(closed, by: foldedColumns)
        self.rows = max(1, openRows.count + foldedRows.count)

        let foldedSpace = CGFloat(foldedRows.count) * (Self.foldedHeight + Self.gap)
        let share = (viewport.height - foldedSpace + Self.gap) / CGFloat(max(1, openRows.count)) - Self.gap
        let openHeight = max(Self.minimumRowHeight, share)

        let block = Self.blockWidth(in: viewport.width, columns: columns)
        let left = (viewport.width - block) / 2
        var rects = Array(repeating: CGRect.zero, count: folded.count)
        var y: CGFloat = 0
        for (row, height) in openRows.map({ ($0, openHeight) }) + foldedRows.map({ ($0, Self.foldedHeight) }) {
            let width = max(0, (block + Self.gap) / CGFloat(row.count) - Self.gap)
            for (column, item) in row.enumerated() {
                rects[item] = CGRect(
                    x: left + CGFloat(column) * (width + Self.gap), y: y, width: width, height: height)
            }
            y += height + Self.gap
        }
        self.frames = rects
        self.rowsHeight = max(0, y - Self.gap)
    }

    private static func chunks(_ items: [Int], by size: Int) -> [[Int]] {
        stride(from: 0, to: items.count, by: size).map {
            Array(items[$0..<min(items.count, $0 + size)])
        }
    }

    var contentSize: CGSize {
        if focus != nil { return viewport }
        return CGSize(width: viewport.width, height: rowsHeight)
    }

    func frame(at index: Int) -> CGRect {
        if index == focus { return CGRect(origin: .zero, size: viewport) }
        guard index >= 0, index < frames.count else { return .zero }
        return frames[index]
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        contentSize
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (index, view) in subviews.enumerated() where index < count {
            let rect = frame(at: index).offsetBy(dx: bounds.minX, dy: bounds.minY)
            view.place(at: rect.origin, anchor: .topLeading, proposal: ProposedViewSize(rect.size))
        }
    }
}
