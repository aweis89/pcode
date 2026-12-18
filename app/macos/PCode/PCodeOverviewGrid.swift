import AppKit
import SwiftUI

/// Card natural height tagged with whether the card was folded when measured, so a fold/unfold
/// transition never applies a 32pt folded height to a newly opened card (or vice versa).
struct PCodeOverviewCardMeasurement: Equatable {
    let height: CGFloat
    let folded: Bool
    static let empty = Self(height: 0, folded: false)
}

/// Cards report the height their content needs (without clipping) so the grid and docked
/// tray can shrink to fit rather than stretching short cards into a tall blank box.
struct PCodeOverviewCardHeightKey: PreferenceKey {
    static let defaultValue: PCodeOverviewCardMeasurement = .empty
    static func reduce(value: inout PCodeOverviewCardMeasurement, nextValue: () -> PCodeOverviewCardMeasurement) {
        let next = nextValue()
        if next.height > value.height { value = next }
    }
}

/// Cards own their scroll views. The overview scrolls only when another row won't fit,
/// and then it takes the wheel from the cards: see `PCodeOverviewScrollRouter`.
/// Keep the same subviews when zooming, so a live transcript never has to replay on focus.
struct PCodeOverviewGrid<Item: Identifiable, Card: View>: View {
    let items: [Item]
    let focusedID: Item.ID?
    /// Folded cards (e.g. finished workers while others still run) group into compact rows
    /// below the open cards so they never leave a tall blank column beside a live card.
    var foldedIDs: Set<Item.ID> = []
    /// Maximum viewport height the tray allows before rows share room or scroll. Passing
    /// the ceiling (rather than the live fitted viewport) prevents a layout shrink loop.
    var heightLimit: CGFloat? = nil
    var onFittedHeight: ((CGFloat) -> Void)? = nil
    @ViewBuilder let card: (Item) -> Card
    @State private var position = ScrollPosition()
    @State private var measuredHeights: [Item.ID: PCodeOverviewCardMeasurement] = [:]

    var body: some View {
        GeometryReader { geometry in
            let focus = items.firstIndex { $0.id == focusedID }
            let layout = makeLayout(viewport: geometry.size, focus: focus)
            ScrollView(.vertical) {
                layout {
                    ForEach(items) { item in
                        let visible = focus == nil || item.id == focusedID
                        let isFolded = foldedIDs.contains(item.id)
                        card(item)
                            .onPreferenceChange(PCodeOverviewCardHeightKey.self) { measurement in
                                guard measurement.height > 0, measurement.folded == isFolded else { return }
                                let previous = measuredHeights[item.id]
                                if previous?.folded != measurement.folded
                                    || abs((previous?.height ?? 0) - measurement.height) > 0.5
                                {
                                    measuredHeights[item.id] = measurement
                                }
                            }
                            .opacity(visible ? 1 : 0)
                            .allowsHitTesting(visible)
                            .disabled(!visible)
                            .accessibilityHidden(!visible)
                    }
                }
                .background(PCodeOverviewScrollRouter())
            }
            .scrollPosition($position)
            .onChange(of: items.map(\.id)) { _, ids in
                let keep = Set(ids)
                if measuredHeights.keys.contains(where: { !keep.contains($0) }) {
                    measuredHeights = measuredHeights.filter { keep.contains($0.key) }
                }
            }
            .onChange(of: foldedIDs) { previous, current in
                for id in previous.symmetricDifference(current) {
                    measuredHeights.removeValue(forKey: id)
                }
            }
            .onChange(of: layout.fittedHeight, initial: true) { _, fitted in
                onFittedHeight?(fitted)
            }
            .onChange(of: focusedID) { previous, newID in
                // During zoom-out the native card still has its focused frame. Target
                // its destination row, not the old view's position at the top.
                guard newID == nil, let index = items.firstIndex(where: { $0.id == previous }) else { return }
                position.scrollTo(y: layout.frame(at: index).minY)
            }
        }
    }

    private func makeLayout(viewport: CGSize, focus: Int?) -> PCodeOverviewLayout {
        let folded = items.map { foldedIDs.contains($0.id) }
        if measuredHeights.isEmpty && foldedIDs.isEmpty {
            return PCodeOverviewLayout(viewport: viewport, count: items.count, focus: focus)
        }
        let heights = items.map { item -> CGFloat in
            let isFolded = foldedIDs.contains(item.id)
            if let entry = measuredHeights[item.id], entry.folded == isFolded, entry.height > 0 {
                return entry.height
            }
            return isFolded ? PCodeOverviewLayout.foldedFloor : PCodeOverviewLayout.floor
        }
        return PCodeOverviewLayout(
            viewport: viewport,
            heights: heights,
            folded: folded,
            limit: heightLimit ?? viewport.height,
            focus: focus)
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

/// Adaptive grid that fits cards to their content and the available width instead of
/// leaving empty quarters: 1 card spans full width, 2 sit side by side, 3 span 3 columns
/// on wide panes (or 2+1 when narrower), 4 form a balanced 2×2, and a short last row
/// shares the full width. Folded finished cards pack into compact rows below open cards.
struct PCodeOverviewLayout: Layout {
    static let gap: CGFloat = 10
    static let minimumCardWidth: CGFloat = 280
    static let minimumFoldedWidth: CGFloat = 260
    static let maxColumns = 3
    /// Floor for a row forced to share space with other rows; past this the grid scrolls.
    static let minimumRowHeight: CGFloat = 140
    /// Placeholder height before a card measures itself, and the smallest docked tray body.
    static let floor: CGFloat = 88
    /// Placeholder height for a folded header bar before its geometry reports.
    static let foldedFloor: CGFloat = 32
    /// Smallest docked tray body (`PCodeAgentOverviewSize`) keeps at least one readable row.
    static let minimumHeight: CGFloat = minimumRowHeight
    let viewport: CGSize
    let count: Int
    let columns: Int
    let rows: Int
    let focus: Int?
    private let frames: [CGRect]
    private let rowsHeight: CGFloat

    /// Adaptive column count for `count` open cards in `width`.
    static func columnCount(for count: Int, width: CGFloat) -> Int {
        guard count > 1 else { return 1 }
        let capacity = min(maxColumns, max(1, Int((width + gap) / (minimumCardWidth + gap))))
        if count == 4 && capacity >= 2 { return 2 }
        return min(count, capacity)
    }

    /// Fallback layout when callers do not report per-card natural heights (e.g. raw transcript tests).
    init(viewport: CGSize, count: Int, focus: Int? = nil) {
        self.viewport = viewport
        self.count = count
        self.focus = focus
        let cols = Self.columnCount(for: count, width: viewport.width)
        self.columns = cols
        let rowCount = count == 0 ? 0 : (count + cols - 1) / cols
        self.rows = max(1, rowCount)
        guard count > 0 else {
            self.frames = []
            self.rowsHeight = 0
            return
        }
        let visibleRows = min(rowCount, 2)
        let rowHeight = max(
            Self.minimumRowHeight,
            (viewport.height + Self.gap) / CGFloat(max(1, visibleRows)) - Self.gap)
        var rects: [CGRect] = []
        rects.reserveCapacity(count)
        for index in 0..<count {
            let row = index / cols
            let inRow = row == rowCount - 1 ? count - row * cols : cols
            let width = max(0, (viewport.width + Self.gap) / CGFloat(max(1, inRow)) - Self.gap)
            rects.append(CGRect(
                x: CGFloat(index % cols) * (width + Self.gap),
                y: CGFloat(row) * (rowHeight + Self.gap),
                width: width,
                height: rowHeight))
        }
        self.frames = rects
        self.rowsHeight = CGFloat(rowCount) * (rowHeight + Self.gap) - Self.gap
    }

    /// Content-driven layout. Each card passes its natural height; rows shrink to fit when
    /// everything fits inside `limit`, or water-fill down to `minimumRowHeight` and scroll.
    init(viewport: CGSize, heights: [CGFloat], folded: [Bool] = [], limit: CGFloat? = nil, focus: Int? = nil) {
        self.viewport = viewport
        self.count = heights.count
        self.focus = focus
        guard !heights.isEmpty else {
            self.columns = 1
            self.rows = 1
            self.frames = []
            self.rowsHeight = 0
            return
        }
        let openIndices = heights.indices.filter { index in
            index >= folded.count || !folded[index]
        }
        let foldedIndices = heights.indices.filter { index in
            index < folded.count && folded[index]
        }
        let openCols = Self.columnCount(for: openIndices.count, width: viewport.width)
        let foldedCapacity = min(Self.maxColumns, max(1, Int((viewport.width + Self.gap) / (Self.minimumFoldedWidth + Self.gap))))
        let foldedCols = foldedIndices.isEmpty ? 1 : min(foldedIndices.count, foldedCapacity)
        self.columns = openIndices.isEmpty ? foldedCols : openCols

        var rowGroups: [[Int]] = []
        if !openIndices.isEmpty {
            for start in stride(from: 0, to: openIndices.count, by: openCols) {
                rowGroups.append(Array(openIndices[start..<min(openIndices.count, start + openCols)]))
            }
        }
        if !foldedIndices.isEmpty {
            for start in stride(from: 0, to: foldedIndices.count, by: foldedCols) {
                rowGroups.append(Array(foldedIndices[start..<min(foldedIndices.count, start + foldedCols)]))
            }
        }
        self.rows = max(1, rowGroups.count)

        let wanted = rowGroups.map { group in
            group.map { max(1, heights[$0]) }.max() ?? Self.floor
        }
        let effectiveLimit = max(0, limit ?? viewport.height)
        let allocated = Self.fit(wanted, into: effectiveLimit)

        var rects = Array(repeating: CGRect.zero, count: heights.count)
        var y: CGFloat = 0
        for (rowIndex, group) in rowGroups.enumerated() {
            let rowHeight = allocated[rowIndex]
            let inRow = max(1, group.count)
            let width = max(0, (viewport.width + Self.gap) / CGFloat(inRow) - Self.gap)
            for (col, itemIndex) in group.enumerated() {
                let cardHeight = min(max(1, heights[itemIndex]), rowHeight)
                rects[itemIndex] = CGRect(
                    x: CGFloat(col) * (width + Self.gap),
                    y: y,
                    width: width,
                    height: cardHeight)
            }
            y += rowHeight + Self.gap
        }
        self.frames = rects
        self.rowsHeight = max(0, y - Self.gap)
    }

    /// Share `limit` across rows: short rows keep what they want, tall rows split what is
    /// left evenly down to `minimumRowHeight` (or `limit`, if smaller), scrolling past that.
    static func fit(_ wanted: [CGFloat], into limit: CGFloat) -> [CGFloat] {
        guard !wanted.isEmpty else { return [] }
        let totalGap = gap * CGFloat(wanted.count - 1)
        var room = max(0, limit - totalGap)
        guard wanted.reduce(0, +) > room else { return wanted }
        var level = CGFloat.infinity
        for (index, height) in wanted.sorted().enumerated() {
            let share = room / CGFloat(wanted.count - index)
            if height > share {
                level = share
                break
            }
            room -= height
        }
        level = max(level, min(minimumRowHeight, limit))
        return wanted.map { min($0, level) }
    }

    /// Height the tray should make room for: every row, or full ceiling when zoomed.
    var fittedHeight: CGFloat { focus == nil ? rowsHeight : .infinity }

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
