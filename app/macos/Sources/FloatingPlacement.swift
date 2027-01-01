import SwiftUI

/// Where a popup goes beside the control it belongs to, in AppKit's y-up screen
/// coordinates: on its preferred side when there is room, else the other side,
/// and always inside `bounds`.
enum FloatingPlacement {
    enum Edge: Equatable {
        case above
        case below
        /// To the right with the tops level, as a submenu, or below when there is no room there.
        case trailing

        var opposite: Edge { self == .above ? .below : .above }
    }

    enum Alignment: Equatable {
        case leading
        case center
        case trailing
    }

    struct Result: Equatable {
        let frame: CGRect
        let edge: Edge
    }

    /// How a leading-aligned card wider than `width` takes the rest: to the left as far as
    /// `minX`, then to the right.
    struct LeftGrowth {
        let width: CGFloat
        let minX: CGFloat

        func minX(width cardWidth: CGFloat, anchor: CGRect) -> CGFloat {
            max(anchor.minX - max(0, cardWidth - width), min(anchor.minX, minX))
        }
    }

    static func place(
        size: CGSize, anchor: CGRect, preferred: Edge, alignment: Alignment,
        gap: CGFloat = FloatingCard.gap, bounds: CGRect, leftGrowth: LeftGrowth? = nil
    ) -> Result {
        if preferred == .trailing {
            let x = anchor.maxX + gap
            guard x + size.width <= bounds.maxX else {
                return place(
                    size: size, anchor: anchor, preferred: .below, alignment: alignment, gap: gap, bounds: bounds,
                    leftGrowth: leftGrowth)
            }
            let y = max(min(anchor.maxY, bounds.maxY) - size.height, bounds.minY)
            return Result(frame: CGRect(origin: CGPoint(x: x, y: y), size: size), edge: .trailing)
        }
        let roomAbove = bounds.maxY - anchor.maxY - gap
        let roomBelow = anchor.minY - gap - bounds.minY
        func room(_ edge: Edge) -> CGFloat { edge == .above ? roomAbove : roomBelow }
        let edge: Edge
        if size.height <= room(preferred) {
            edge = preferred
        } else if size.height <= room(preferred.opposite) {
            edge = preferred.opposite
        } else {
            edge = room(preferred) >= room(preferred.opposite) ? preferred : preferred.opposite
        }
        var y = edge == .above ? anchor.maxY + gap : anchor.minY - gap - size.height
        // Too tall for either side: kept on screen, over the anchor if it must be.
        y = min(max(y, bounds.minY), bounds.maxY - size.height)
        if size.height > bounds.height { y = bounds.maxY - size.height }

        var x: CGFloat = switch alignment {
        case .leading: leftGrowth?.minX(width: size.width, anchor: anchor) ?? anchor.minX
        case .center: anchor.midX - size.width / 2
        case .trailing: anchor.maxX - size.width
        }
        x = min(max(x, bounds.minX), bounds.maxX - size.width)
        if size.width > bounds.width { x = bounds.minX }
        return Result(frame: CGRect(origin: CGPoint(x: x, y: y), size: size), edge: edge)
    }

    /// How tall a card can be on `edge` without leaving `bounds` or covering its anchor.
    static func room(on edge: Edge, anchor: CGRect, gap: CGFloat = FloatingCard.gap, bounds: CGRect) -> CGFloat {
        switch edge {
        case .above: max(0, bounds.maxY - anchor.maxY - gap)
        case .below: max(0, anchor.minY - gap - bounds.minY)
        case .trailing: bounds.height
        }
    }

    /// The unit point of a card of `size` at `frame` nearest `anchor`, which the
    /// enter animation grows from.
    static func growthAnchor(frame: CGRect, anchor: CGRect, edge: Edge) -> UnitPoint {
        if edge == .trailing {
            let y = min(max(anchor.midY, frame.minY), frame.maxY)
            return UnitPoint(x: 0, y: frame.height > 0 ? (frame.maxY - y) / frame.height : 0.5)
        }
        let x = frame.width > 0 ? (min(max(anchor.midX, frame.minX), frame.maxX) - frame.minX) / frame.width : 0.5
        // SwiftUI's unit points are y-down: a card above its anchor grows from its bottom.
        return UnitPoint(x: x, y: edge == .above ? 1 : 0)
    }
}
