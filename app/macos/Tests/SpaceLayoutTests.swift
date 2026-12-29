import Foundation
import Testing
@testable import Pcode

struct SpaceLayoutTests {
    @Test func allPairsFocusAndReplaceWithoutDuplicates() {
        for first in WorkspaceSurface.allCases {
            for second in WorkspaceSurface.allCases where second != first {
                var layout = SpaceLayout()
                layout.activate(first)
                layout.split(with: second)
                #expect(layout.visible == [first, second])
                layout.activate(first)
                #expect(layout.visible == [first, second])
                let third = WorkspaceSurface.allCases.first { !layout.visible.contains($0) }!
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
        var solo = SpaceLayout()
        solo.activate(.terminal)
        solo.dockTerminal()
        #expect(solo.visible == [.sessions])

        for neighbor in [WorkspaceSurface.sessions, .board] {
            for left in [true, false] {
                var layout = SpaceLayout()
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

    /// Layouts saved while the app still had a Browser surface.
    @Test func aSavedLayoutLosesOnlyTheBrowser() throws {
        func load(_ left: String, _ right: String?, focused: String) throws -> SpaceLayout {
            let right = right.map { "\"\($0)\"" } ?? "null"
            return try JSONDecoder().decode(SpaceLayout.self, from: Data("""
                {"left":"\(left)","right":\(right),"focused":"\(focused)","maximized":false}
                """.utf8))
        }
        #expect(try load("browser", nil, focused: "browser").visible == [.sessions])
        let beside = try load("browser", "terminal", focused: "browser")
        #expect(beside.visible == [.terminal] && beside.focused == .terminal && beside.right == nil)
        #expect(try load("board", "sessions", focused: "sessions").visible == [.board, .sessions])
    }

    @Test func draggingEitherEdgeAndResizing() {
        var layout = SpaceLayout()
        layout.split(with: .terminal, onLeft: true)
        #expect(layout.visible == [.terminal, .sessions])
        layout.split(with: .sessions, onLeft: true)
        #expect(layout.visible == [.sessions, .terminal])
        layout.split(with: .board, onLeft: false)
        #expect(layout.visible == [.sessions, .board])
        #expect(SpaceLayout.leftWidth(500, fraction: 0.8) == 250)
        #expect(SpaceLayout.leftWidth(1200, fraction: 0.6) == 720)
        #expect(SpaceLayout.leftWidth(1200, fraction: 1) == 860)
    }

    @Test func undockingTerminalPreservesSessionsSideBySide() {
        var solo = SpaceLayout()
        solo.undockTerminal()
        #expect(solo.visible == [.sessions, .terminal])
        #expect(solo.focused == .terminal)
        #expect(solo.isSplit)

        var sessionsLeft = SpaceLayout()
        sessionsLeft.split(with: .board)
        sessionsLeft.activate(.sessions)
        sessionsLeft.undockTerminal()
        #expect(sessionsLeft.visible == [.sessions, .terminal])
        #expect(sessionsLeft.focused == .terminal)
        #expect(sessionsLeft.isSplit)

        var sessionsRight = SpaceLayout()
        sessionsRight.split(with: .board, onLeft: true)
        sessionsRight.activate(.sessions)
        sessionsRight.undockTerminal()
        #expect(sessionsRight.visible == [.terminal, .sessions])
        #expect(sessionsRight.focused == .terminal)
        #expect(sessionsRight.isSplit)

        // Maximized split with sessions on left unmaximizes and places terminal on right.
        var maxSessionsLeft = SpaceLayout()
        maxSessionsLeft.split(with: .board)
        maxSessionsLeft.activate(.sessions)
        maxSessionsLeft.maximize()
        #expect(maxSessionsLeft.maximized)
        maxSessionsLeft.undockTerminal()
        #expect(!maxSessionsLeft.maximized)
        #expect(maxSessionsLeft.visible == [.sessions, .terminal])
        #expect(maxSessionsLeft.focused == .terminal)
        #expect(maxSessionsLeft.isSplit)

        // Maximized split with sessions on right unmaximizes and places terminal on left.
        var maxSessionsRight = SpaceLayout()
        maxSessionsRight.split(with: .board, onLeft: true)
        maxSessionsRight.activate(.sessions)
        maxSessionsRight.maximize()
        #expect(maxSessionsRight.maximized)
        maxSessionsRight.undockTerminal()
        #expect(!maxSessionsRight.maximized)
        #expect(maxSessionsRight.visible == [.terminal, .sessions])
        #expect(maxSessionsRight.focused == .terminal)
        #expect(maxSessionsRight.isSplit)
    }

    @Test func removingSoloTerminalReturnsToSessions() {
        var soloTerminal = SpaceLayout()
        soloTerminal.activate(.terminal)
        #expect(soloTerminal.left == .terminal)
        #expect(soloTerminal.right == nil)
        #expect(soloTerminal.visible == [.terminal])

        soloTerminal.remove(.terminal)
        #expect(soloTerminal.visible == [.sessions])
        #expect(soloTerminal.focused == .sessions)
        #expect(!soloTerminal.isSplit)
    }

    @Test func removingTerminalHiddenBehindMaximizedSessionsClearsSplitAndMaximize() {
        for onLeft in [true, false] {
            var layout = SpaceLayout()
            layout.split(with: .terminal, onLeft: onLeft)
            layout.activate(.sessions)
            layout.maximize()
            #expect(layout.maximized)
            #expect(layout.visible == [.sessions])
            #expect(layout.contains(.terminal))

            layout.remove(.terminal)
            #expect(!layout.contains(.terminal))
            #expect(!layout.maximized)
            #expect(!layout.isSplit)
            #expect(layout.visible == [.sessions])
            #expect(layout.focused == .sessions)
        }
    }

    @Test func togglingTerminalSplitOpensClosesAndUnmaximizes() {
        var layout = SpaceLayout()
        layout.toggleSplit(with: .terminal)
        #expect(layout.visible == [.sessions, .terminal])
        #expect(layout.focused == .terminal)
        #expect(layout.isSplit)

        // Closing while terminal is focused returns to solo sessions.
        layout.toggleSplit(with: .terminal)
        #expect(layout.visible == [.sessions])
        #expect(layout.focused == .sessions)
        #expect(!layout.isSplit)

        // Closing while sessions is focused also removes the terminal split.
        layout.toggleSplit(with: .terminal)
        layout.activate(.sessions)
        #expect(layout.visible == [.sessions, .terminal])
        #expect(layout.focused == .sessions)
        layout.toggleSplit(with: .terminal)
        #expect(layout.visible == [.sessions])
        #expect(layout.focused == .sessions)
        #expect(!layout.isSplit)

        // Solo unsplit terminal is a no-op.
        var soloTerminal = SpaceLayout()
        soloTerminal.activate(.terminal)
        soloTerminal.toggleSplit(with: .terminal)
        #expect(soloTerminal.visible == [.terminal])
        #expect(soloTerminal.focused == .terminal)
        #expect(!soloTerminal.isSplit)

        // Maximized split (either focus) unmaximizes and focuses terminal.
        var maximizedTerminal = SpaceLayout()
        maximizedTerminal.split(with: .terminal)
        maximizedTerminal.maximize()
        #expect(maximizedTerminal.maximized)
        maximizedTerminal.toggleSplit(with: .terminal)
        #expect(!maximizedTerminal.maximized)
        #expect(maximizedTerminal.isSplit)
        #expect(maximizedTerminal.visible == [.sessions, .terminal])
        #expect(maximizedTerminal.focused == .terminal)

        var maximizedSessions = SpaceLayout()
        maximizedSessions.split(with: .terminal)
        maximizedSessions.activate(.sessions)
        maximizedSessions.maximize()
        #expect(maximizedSessions.maximized)
        maximizedSessions.toggleSplit(with: .terminal)
        #expect(!maximizedSessions.maximized)
        #expect(maximizedSessions.isSplit)
        #expect(maximizedSessions.visible == [.sessions, .terminal])
        #expect(maximizedSessions.focused == .terminal)
    }

    @Test func shellDrawerLayoutClampsHeightAndRespectsMinSession() {
        #expect(ShellDrawerLayout.minShell == 108)
        #expect(ShellDrawerLayout.clampedHeight(requested: 200, totalHeight: 800) == 200)
        #expect(ShellDrawerLayout.clampedHeight(requested: 50, totalHeight: 800) == 108)
        #expect(ShellDrawerLayout.clampedHeight(requested: 700, totalHeight: 800) == 600)
        // Cramped windows still preserve minSession (200pt) even if drawer drops below minShell.
        #expect(ShellDrawerLayout.clampedHeight(requested: 200, totalHeight: 260) == 60)
        #expect(ShellDrawerLayout.clampedHeight(requested: 50, totalHeight: 260) == 60)
        #expect(ShellDrawerLayout.clampedHeight(requested: 200, totalHeight: 150) == 0)
    }

    @Test func shellDrawerLayoutDisplayPathPrefersNonEmptyPwd() {
        let home = Paths.normalize(NSHomeDirectory())
        #expect(ShellDrawerLayout.effectivePath(pwd: "/tmp/sub", fallback: "/tmp/root") == "/tmp/sub")
        #expect(ShellDrawerLayout.effectivePath(pwd: "  /tmp/sub/  ", fallback: "/tmp/root") == "/tmp/sub")
        #expect(ShellDrawerLayout.effectivePath(pwd: "/", fallback: "/tmp/root") == "/")
        #expect(ShellDrawerLayout.effectivePath(pwd: nil, fallback: "/tmp/root") == "/tmp/root")
        #expect(ShellDrawerLayout.effectivePath(pwd: nil, fallback: "  /tmp/root/  ") == "/tmp/root")
        #expect(ShellDrawerLayout.effectivePath(pwd: "", fallback: "/tmp/root") == "/tmp/root")
        #expect(ShellDrawerLayout.effectivePath(pwd: "   ", fallback: "/tmp/root") == "/tmp/root")

        #expect(ShellDrawerLayout.displayPath(pwd: home + "/p/pcode", fallback: "/tmp") == "~/p/pcode")
        #expect(ShellDrawerLayout.displayPath(pwd: home + "/p/pcode/", fallback: "/tmp") == "~/p/pcode")
        #expect(ShellDrawerLayout.displayPath(pwd: "  " + home + "/  ", fallback: "/tmp") == "~")
        #expect(ShellDrawerLayout.displayPath(pwd: home, fallback: "/tmp") == "~")
        #expect(ShellDrawerLayout.displayPath(pwd: home + "/", fallback: "/tmp") == "~")
        #expect(ShellDrawerLayout.displayPath(pwd: nil, fallback: home + "/fallback/") == "~/fallback")
        #expect(ShellDrawerLayout.displayPath(pwd: nil, fallback: home + "/") == "~")
        #expect(ShellDrawerLayout.displayPath(pwd: "", fallback: "/tmp/other") == "/tmp/other")
    }
}
