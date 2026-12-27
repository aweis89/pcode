import SwiftUI

/// Notices a row leaving Status's Unread for Read, so the list can show where it went: Read is
/// usually folded, and the row would otherwise just be gone.
///
/// A plain class updated while the list draws, like `SidebarFolderTransitionState`: a removed
/// row's transition has to know in the same update why the row left.
final class SidebarReadMove {
    /// The row that left in the last change to Unread.
    private(set) var key: String?
    /// How many rows have left, to pulse Read's count by.
    private(set) var arrivals = 0
    private var unread: Set<String> = []
    private var pinned: Set<String> = []

    func sync(_ sections: [SidebarRowList.FlatSection]) {
        func keys(_ kind: SidebarFlatSectionKind) -> Set<String> {
            Set(sections.first { $0.kind == kind }?.entries.map(\.row.key) ?? [])
        }
        sync(unread: keys(.unread), pinned: keys(.pinned), read: keys(.read))
    }

    func sync(unread now: Set<String>, pinned nowPinned: Set<String> = [], read: Set<String>) {
        // Gone from Read too, or in a view without it, where the move means nothing.
        if let key, !read.contains(key) { self.key = nil }
        // Drawing the same rows again must not forget a move still on screen.
        guard now != unread || nowPinned != pinned else { return }
        let left = unread.subtracting(now)
        unread = now
        pinned = nowPinned
        // Several at once is Mark All as Read or another project filter, not a row to follow.
        key = left.count == 1 ? left.first.flatMap { read.contains($0) ? $0 : nil } : nil
        if key != nil { arrivals += 1 }
    }
}

/// Tucks a row down and out as it leaves Unread for Read. Any other removal keeps the look it
/// had: at once, or fading out for a whole section.
struct SidebarReadMoveTransition: Transition {
    let move: SidebarReadMove
    /// The row this removes, if it is only one.
    let key: String?
    var fadesOtherwise = false

    func body(content: Content, phase: TransitionPhase) -> some View {
        let tucks = phase == .didDisappear && key != nil && move.key == key
        let hidden = phase == .didDisappear || (phase == .willAppear && fadesOtherwise)
        content
            // Moves the row as one: its parts turn off animation for their own changes, and
            // would jump to the end.
            .geometryGroup()
            .opacity(hidden ? 0 : 1)
            .offset(y: tucks ? Motion.readMoveDrop : 0)
            .transaction(value: phase) { transaction in
                // Nil under Reduce Motion, and for changes that don't animate. A row coming in keeps
                // its animation, which its matched position glides by.
                guard phase == .didDisappear, transaction.animation != nil, !fadesOtherwise || tucks else { return }
                transaction.animation = tucks ? .easeOut(duration: Motion.scaled(Motion.readMoveDuration)) : nil
            }
    }
}
