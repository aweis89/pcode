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
}
