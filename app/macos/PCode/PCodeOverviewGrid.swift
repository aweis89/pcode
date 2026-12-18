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

    final class RouterView: NSView {
        private var monitor: Any?
        private var decided = false
        private weak var target: NSScrollView?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                self?.route(event) == true ? nil : event
            }
        }

        /// The grid's scroll view when it has rows out of view and `point` (in window
        /// coordinates) is over one of its cards rather than something drawn above it.
        func gridScrollView(at point: NSPoint) -> NSScrollView? {
            guard let outer = enclosingScrollView, let document = outer.documentView,
                  document.frame.height > outer.contentView.bounds.height + 1,
                  let hit = window?.contentView?.superview?.hitTest(point) ?? window?.contentView?.hitTest(point),
                  hit !== outer, hit.isDescendant(of: outer) else { return nil }
            return outer
        }

        private func route(_ event: NSEvent) -> Bool {
            guard event.window === window else { return false }
            // Decide once per gesture and keep it through momentum, as the transcript does.
            if event.phase == .began || event.phase == .mayBegin
                || (event.phase == [] && event.momentumPhase == []) {
                decided = false
                target = nil
            }
            let (dx, dy) = (abs(event.scrollingDeltaX), abs(event.scrollingDeltaY))
            if !decided, max(dx, dy) > 0.01 {
                decided = true
                // Sideways stays with the card: wide code and tables scroll there.
                target = dy >= dx ? gridScrollView(at: event.locationInWindow) : nil
            }
            guard let target else { return false }
            target.scrollWheel(with: event)
            return true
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
