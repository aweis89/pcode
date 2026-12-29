import Testing
@testable import Pcode

struct SidebarReadMoveTests {
    @Test func followsOneRowFromUnreadToRead() {
        let move = SidebarReadMove()
        move.sync(unread: ["a", "b"], read: [])
        #expect(move.key == nil && move.arrivals == 0)

        move.sync(unread: ["b"], read: ["a"])
        #expect(move.key == "a" && move.arrivals == 1)
        // Drawn again while the row is still on its way out.
        move.sync(unread: ["b"], read: ["a"])
        #expect(move.key == "a" && move.arrivals == 1)

        // The last one leaves an empty Unread behind.
        move.sync(unread: [], read: ["a", "b"])
        #expect(move.key == "b" && move.arrivals == 2)
        // To Do has neither section, and must not wait for a move that is over.
        move.sync(unread: [], read: [])
        #expect(move.key == nil && move.arrivals == 2)
        // Back with a new reply.
        move.sync(unread: ["b"], read: ["a"])
        #expect(move.key == nil && move.arrivals == 2)
    }

    @Test func ignoresRowsThatWentElsewhereOrTogether() {
        let move = SidebarReadMove()
        move.sync(unread: ["a", "b", "c", "d"], read: [])
        // Archived, pinned, running again, or hidden by a filter.
        move.sync(unread: ["b", "c", "d"], read: [])
        #expect(move.key == nil)
        // Mark All as Read.
        move.sync(unread: ["d"], read: ["b", "c"])
        #expect(move.key == nil && move.arrivals == 0)
    }

    @Test func expandedReadRevealsOnlyActiveArrivalAndRespectsUserDrag() {
        let move = SidebarReadMove()
        move.sync(unread: ["a", "b"], read: [])
        move.sync(unread: ["b"], read: ["a"])
        #expect(move.key == "a" && move.arrivals == 1)

        // Expanded Read reveals the newly moved active row when not dragging/scrolling.
        #expect(move.shouldRevealExpandedArrival(selectedKey: "a", trayExpanded: true, isUserDragging: false))

        // Folded Read uses the folded row handoff instead of scrolling an expanded list.
        #expect(!move.shouldRevealExpandedArrival(selectedKey: "a", trayExpanded: false, isUserDragging: false))

        // Never fight an active user drag or scroll gesture.
        #expect(!move.shouldRevealExpandedArrival(selectedKey: "a", trayExpanded: true, isUserDragging: true))

        // Marking a non-selected row read must not jump the expanded Read scroll position.
        #expect(!move.shouldRevealExpandedArrival(selectedKey: "b", trayExpanded: true, isUserDragging: false))
        #expect(!move.shouldRevealExpandedArrival(selectedKey: nil, trayExpanded: true, isUserDragging: false))

        // No single arrival -> no reveal.
        move.sync(unread: [], read: ["a", "b"])
        #expect(move.shouldRevealExpandedArrival(selectedKey: "b", trayExpanded: true, isUserDragging: false))
        move.sync(unread: ["c", "d"], read: ["a", "b"])
        move.sync(unread: [], read: ["a", "b", "c", "d"])
        #expect(!move.shouldRevealExpandedArrival(selectedKey: "c", trayExpanded: true, isUserDragging: false))
    }
}
