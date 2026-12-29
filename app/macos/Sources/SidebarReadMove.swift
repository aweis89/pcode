import SwiftUI

/// Notices a row leaving Status's Unread for Read, so the list can show where it went: Read is
/// usually folded, and then lists only that row, one click away until the next takes its place.
///
/// One per window, kept by its `SidebarStore`. A plain class updated while the list draws, like
/// `SidebarFolderTransitionState`: a removed row's transition has to know in the same update why
/// the row left.
final class SidebarReadMove {
    /// The row that left in the last change to Unread.
    private(set) var key: String?
    /// How many rows have left, to pulse Read's count by.
    private(set) var arrivals = 0
    /// The row folded Read is handing over to, while the row it shows is one that just moved there.
    private(set) var arriving: String?
    /// The sessions last left or moved to Read, newest first.
    private var recent: [String] = []
    private var shown: String?
    private var shownArrivals = 0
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
        if let key {
            arrivals += 1
            note(key)
        }
    }

    /// `key` was read or left: the way back, once it is in Read.
    func note(_ key: String) {
        recent.removeAll { $0 == key }
        recent = [key] + recent.prefix(19)
    }

    /// Pure lookup of the row folded Read displays without updating arrival-transition state.
    func peekFoldedRow(of read: [SidebarRowList.FolderRow], open: String?) -> SidebarRowList.FolderRow? {
        ([open].compactMap { $0 } + recent).lazy
            .compactMap { key in read.first { $0.row.key == key } }.first ?? read.first
    }

    /// The one row of Read to show while it is folded: the open session, else the last one read,
    /// else (after a launch) the newest.
    func foldedRow(of read: [SidebarRowList.FolderRow], open: String?) -> SidebarRowList.FolderRow? {
        let row = peekFoldedRow(of: read, open: open)
        // Only a change made by a move is a handoff; one made later swaps at once.
        if row?.row.key != shown {
            shown = row?.row.key
            arriving = arrivals != shownArrivals && key == shown ? key : nil
        }
        shownArrivals = arrivals
        return row
    }

    /// Whether an expanded Read tray should scroll to reveal the row that just arrived
    /// from Unread: only when the tray is open, not under an active user drag/scroll,
    /// and the arrived row is the currently selected session.
    static func shouldRevealExpandedArrival(
        arrivedKey: String?,
        selectedKey: String?,
        trayExpanded: Bool,
        isUserDragging: Bool
    ) -> Bool {
        guard trayExpanded, !isUserDragging, let arrivedKey, let selectedKey else { return false }
        return arrivedKey == selectedKey
    }

    func shouldRevealExpandedArrival(
        selectedKey: String?,
        trayExpanded: Bool,
        isUserDragging: Bool
    ) -> Bool {
        Self.shouldRevealExpandedArrival(
            arrivedKey: key,
            selectedKey: selectedKey,
            trayExpanded: trayExpanded,
            isUserDragging: isUserDragging
        )
    }
}

/// Folded Read's one row handing over to the row that just left Unread: the old one sinks away,
/// and the new one drops in where it was, carrying on its fall. Any other change swaps at once.
struct SidebarReadArrivalTransition: Transition {
    let move: SidebarReadMove
    let key: String

    func body(content: Content, phase: TransitionPhase) -> some View {
        let arrives = move.arriving == key
        let offset: CGFloat = switch phase {
        case .willAppear: arrives ? -Motion.readMoveDrop : 0
        case .identity: 0
        case .didDisappear: move.arriving == nil ? 0 : Motion.readMoveDrop
        }
        content
            .geometryGroup()
            .opacity(phase == .identity || (phase == .willAppear && !arrives) ? 1 : 0)
            .offset(y: offset)
            .transaction(value: phase) { transaction in
                guard transaction.animation != nil else { return }
                switch phase {
                case .willAppear: break
                case .identity:
                    transaction.animation = arrives
                        ? .easeOut(duration: Motion.scaled(Motion.readArrivalDuration))
                            .delay(Motion.scaled(Motion.readMoveGapDelay)) : nil
                case .didDisappear:
                    transaction.animation = move.arriving == nil
                        ? nil : .easeOut(duration: Motion.scaled(Motion.readMoveGapDelay))
                }
            }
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
