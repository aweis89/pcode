import SwiftUI

/// Cards own their scroll views. The overview scrolls only when another row won't fit.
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

struct PCodeOverviewLayout: Layout {
    static let gap: CGFloat = 10
    let viewport: CGSize
    let columns: Int
    let rows: Int
    let cardSize: CGSize
    let focus: Int?

    init(viewport: CGSize, count: Int, focus: Int? = nil) {
        self.viewport = viewport
        self.focus = focus
        let gap = Self.gap
        let capacity = Int((viewport.width + gap) / (296 + gap))
        columns = max(1, min(count, capacity))
        rows = max(1, (count + columns - 1) / columns)
        let fittingRows = min(rows, max(1, Int((viewport.height + gap) / (224 + gap))))
        // Leave a hint of the next row below the fold, but not at the expense of readable text.
        let spare = max(0, viewport.height - CGFloat(fittingRows) * (224 + gap) + gap)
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
        let origin = CGPoint(
            x: CGFloat(index % columns) * (cardSize.width + Self.gap),
            y: CGFloat(index / columns) * (cardSize.height + Self.gap))
        return CGRect(origin: origin, size: cardSize)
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
