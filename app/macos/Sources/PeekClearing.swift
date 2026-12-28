import SwiftUI

/// Where Peek goes when its rows are in a card floating over the window (the fork tree) and not
/// in the sidebar: right beside that card, so neither covers the other.
struct PeekClearing: Equatable {
    enum Side { case right, left, below }

    let side: Side
    /// From the edges of the area Peek has.
    let insets: EdgeInsets

    static let gap: CGFloat = 10

    /// To the right, where Peek is beside the sidebar too, unless only the left has the room.
    /// Below in a window too narrow for either.
    init(_ card: CGRect, in area: CGRect) {
        let outer = PeekOverlay.cardVerticalInset
        let fromLeft = max(outer, card.maxX + Self.gap - area.minX)
        let fromRight = max(outer, area.maxX - card.minX + Self.gap)
        var insets = EdgeInsets(top: outer, leading: outer, bottom: outer, trailing: outer)
        if area.width - fromLeft - outer >= PeekOverlay.minimumCardWidth {
            side = .right
            insets.leading = fromLeft
        } else if area.width - fromRight - outer >= PeekOverlay.minimumCardWidth {
            side = .left
            insets.trailing = fromRight
        } else {
            side = .below
            insets.top = max(outer, card.maxY + Self.gap - area.minY)
        }
        self.insets = insets
    }

    var alignment: Alignment {
        switch side {
        case .right: .leading
        case .left: .trailing
        case .below: .center
        }
    }

    /// Pointer travel in screen points (y up), turned so that going to Peek is going right.
    func towardPeek(dx: CGFloat, dy: CGFloat) -> CGVector {
        switch side {
        case .right: CGVector(dx: dx, dy: dy)
        case .left: CGVector(dx: -dx, dy: dy)
        case .below: CGVector(dx: -dy, dy: dx)
        }
    }
}
