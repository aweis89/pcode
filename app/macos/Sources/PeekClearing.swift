import SwiftUI

/// Where a row that opens Peek is.
enum PeekRowPlace: Equatable {
    case sidebar
    /// In the tree on the right of the sidebar's drawer.
    case besidePeek
    /// In a card floating over the window, with its frame in the window's coordinates.
    case card(CGRect)

    var isCard: Bool { if case .card = self { true } else { false } }

    func clearing(in area: CGRect, trailingReserve: CGFloat) -> PeekClearing? {
        guard case .card(let card) = self else { return nil }
        return PeekClearing(card, in: area, trailingReserve: trailingReserve)
    }
}

/// Where Peek goes when its rows are in a card floating over the window (the fork tree) and not
/// in the sidebar: right beside that card, so neither covers the other.
struct PeekClearing: Equatable {
    enum Side {
        case right, left, below

        /// Pointer travel in screen points (y up), turned so that going to Peek is going right.
        func towardPeek(dx: CGFloat, dy: CGFloat) -> CGVector {
            switch self {
            case .right: CGVector(dx: dx, dy: dy)
            case .left: CGVector(dx: -dx, dy: dy)
            case .below: CGVector(dx: -dy, dy: dx)
            }
        }
    }

    let side: Side
    /// From the edges of the area Peek has.
    let insets: EdgeInsets

    static let gap: CGFloat = 10
    private static let minimumHeight: CGFloat = 240

    /// Clear of a split Inspector (`trailingReserve`) too, where there is room.
    init(_ card: CGRect, in area: CGRect, trailingReserve: CGFloat = 0) {
        var free = area
        free.size.width -= trailingReserve
        var place = Self.place(beside: card, in: free)
        if place.side == .below, trailingReserve > 0 {
            place = Self.place(beside: card, in: area)
        } else {
            place.insets.trailing += trailingReserve
        }
        (side, insets) = place
    }

    /// To the right, where Peek is beside the sidebar too, unless only the left has the room.
    /// Below in a window too narrow for either.
    private static func place(beside card: CGRect, in area: CGRect) -> (side: Side, insets: EdgeInsets) {
        let outer = PeekOverlay.cardVerticalInset
        let fromLeft = max(outer, card.maxX + gap - area.minX)
        let fromRight = max(outer, area.maxX - card.minX + gap)
        var insets = EdgeInsets(top: outer, leading: outer, bottom: outer, trailing: outer)
        if area.width - fromLeft - outer >= PeekOverlay.minimumCardWidth {
            insets.leading = fromLeft
            return (.right, insets)
        }
        if area.width - fromRight - outer >= PeekOverlay.minimumCardWidth {
            insets.trailing = fromRight
            return (.left, insets)
        }
        // A tall tree in a short window: part of Peek under it beats none to read.
        insets.top = max(outer, min(card.maxY + gap - area.minY, area.height - outer - minimumHeight))
        return (.below, insets)
    }

    func card(in area: CGRect) -> CGRect {
        CGRect(
            x: area.minX + insets.leading, y: area.minY + insets.top,
            width: max(0, area.width - insets.leading - insets.trailing),
            height: max(0, area.height - insets.top - insets.bottom))
    }

    var alignment: Alignment {
        switch side {
        case .right: .leading
        case .left: .trailing
        case .below: .center
        }
    }
}

extension Workspace {
    /// `card` is a card floating over the window, in screen coordinates.
    func peekPlace(besideCard card: CGRect) -> PeekRowPlace {
        guard let window, let content = window.contentView else { return .besidePeek }
        var frame = content.convert(window.convertFromScreen(card), from: nil)
        if !content.isFlipped { frame.origin.y = content.bounds.maxY - frame.maxY }
        return .card(frame)
    }
}
