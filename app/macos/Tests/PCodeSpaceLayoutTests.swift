import Testing
@testable import Ghostty

struct PCodeSpaceLayoutTests {
    @Test func allPairsFocusAndReplaceWithoutDuplicates() {
        for first in PCodeSpace.allCases {
            for second in PCodeSpace.allCases where second != first {
                var layout = PCodeSpaceLayout()
                layout.activate(first)
                layout.split(with: second)
                #expect(layout.visible == [first, second])
                layout.activate(first)
                #expect(layout.visible == [first, second])
                let third = PCodeSpace.allCases.first { !layout.visible.contains($0) }!
                layout.activate(third)
                #expect(layout.visible == [third, second])
                layout.maximize()
                #expect(layout.visible == [third])
                layout.maximize()
                #expect(layout.visible == [third, second])
                layout.remove(third)
                #expect(layout.visible == [second])
                #expect(layout.reopen(boardEnabled: true) == third && layout.reopenOnLeft)
                #expect(layout.reopen(boardEnabled: false) != .board)
            }
        }
    }

    @Test func dockingTerminalReturnsToSessionsWithoutLosingOtherSpaces() {
        var solo = PCodeSpaceLayout()
        solo.activate(.terminal)
        solo.dockTerminal()
        #expect(solo.visible == [.sessions])

        for neighbor in [PCodeSpace.sessions, .browser, .board] {
            for left in [true, false] {
                var layout = PCodeSpaceLayout()
                layout.activate(neighbor)
                layout.split(with: .terminal, onLeft: left)
                layout.maximize()
                layout.dockTerminal()
                #expect(layout.focused == .sessions)
                if neighbor == .sessions {
                    #expect(layout.visible == [.sessions])
                    #expect(layout.reopen(boardEnabled: true) == .terminal)
                } else {
                    #expect(layout.visible == (left ? [.sessions, neighbor] : [neighbor, .sessions]))
                }
            }
        }
    }

    @Test func draggingEitherEdgeAndResizing() {
        var layout = PCodeSpaceLayout()
        layout.split(with: .browser, onLeft: true)
        #expect(layout.visible == [.browser, .sessions])
        layout.split(with: .sessions, onLeft: true)
        #expect(layout.visible == [.sessions, .browser])
        layout.split(with: .board, onLeft: false)
        #expect(layout.visible == [.sessions, .board])
        #expect(PCodeSpaceLayout.leftWidth(500, fraction: 0.8) == 250)
        #expect(PCodeSpaceLayout.leftWidth(1200, fraction: 0.6) == 720)
        #expect(PCodeSpaceLayout.leftWidth(1200, fraction: 1) == 860)
    }
}
