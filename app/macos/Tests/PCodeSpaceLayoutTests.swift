import Foundation
import Testing
@testable import Ghostty

struct PCodeSpaceLayoutTests {
    @Test func allPairsFocusAndReplaceWithoutDuplicates() {
        for first in PCodeSurface.allCases {
            for second in PCodeSurface.allCases where second != first {
                var layout = PCodeSpaceLayout()
                layout.activate(first)
                layout.split(with: second)
                #expect(layout.visible == [first, second])
                layout.activate(first)
                #expect(layout.visible == [first, second])
                let third = PCodeSurface.allCases.first { !layout.visible.contains($0) }!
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

        for neighbor in [PCodeSurface.sessions, .browser, .board] {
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

    @Test func undockingTerminalPreservesSessionsSideBySide() {
        var solo = PCodeSpaceLayout()
        solo.undockTerminal()
        #expect(solo.visible == [.sessions, .terminal])
        #expect(solo.focused == .terminal)
        #expect(solo.isSplit)

        var sessionsLeft = PCodeSpaceLayout()
        sessionsLeft.split(with: .browser)
        sessionsLeft.activate(.sessions)
        sessionsLeft.undockTerminal()
        #expect(sessionsLeft.visible == [.sessions, .terminal])
        #expect(sessionsLeft.focused == .terminal)
        #expect(sessionsLeft.isSplit)

        var sessionsRight = PCodeSpaceLayout()
        sessionsRight.split(with: .browser, onLeft: true)
        sessionsRight.activate(.sessions)
        sessionsRight.undockTerminal()
        #expect(sessionsRight.visible == [.terminal, .sessions])
        #expect(sessionsRight.focused == .terminal)
        #expect(sessionsRight.isSplit)

        // Maximized split with sessions on left unmaximizes and places terminal on right.
        var maxSessionsLeft = PCodeSpaceLayout()
        maxSessionsLeft.split(with: .browser)
        maxSessionsLeft.activate(.sessions)
        maxSessionsLeft.maximize()
        #expect(maxSessionsLeft.maximized)
        maxSessionsLeft.undockTerminal()
        #expect(!maxSessionsLeft.maximized)
        #expect(maxSessionsLeft.visible == [.sessions, .terminal])
        #expect(maxSessionsLeft.focused == .terminal)
        #expect(maxSessionsLeft.isSplit)

        // Maximized split with sessions on right unmaximizes and places terminal on left.
        var maxSessionsRight = PCodeSpaceLayout()
        maxSessionsRight.split(with: .browser, onLeft: true)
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
        var soloTerminal = PCodeSpaceLayout()
        soloTerminal.activate(.terminal)
        #expect(soloTerminal.left == .terminal)
        #expect(soloTerminal.right == nil)
        #expect(soloTerminal.visible == [.terminal])

        soloTerminal.remove(.terminal)
        #expect(soloTerminal.visible == [.sessions])
        #expect(soloTerminal.focused == .sessions)
        #expect(!soloTerminal.isSplit)
    }

    @Test func togglingTerminalSplitOpensClosesAndUnmaximizes() {
        var layout = PCodeSpaceLayout()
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
        var soloTerminal = PCodeSpaceLayout()
        soloTerminal.activate(.terminal)
        soloTerminal.toggleSplit(with: .terminal)
        #expect(soloTerminal.visible == [.terminal])
        #expect(soloTerminal.focused == .terminal)
        #expect(!soloTerminal.isSplit)

        // Maximized split (either focus) unmaximizes and focuses terminal.
        var maximizedTerminal = PCodeSpaceLayout()
        maximizedTerminal.split(with: .terminal)
        maximizedTerminal.maximize()
        #expect(maximizedTerminal.maximized)
        maximizedTerminal.toggleSplit(with: .terminal)
        #expect(!maximizedTerminal.maximized)
        #expect(maximizedTerminal.isSplit)
        #expect(maximizedTerminal.visible == [.sessions, .terminal])
        #expect(maximizedTerminal.focused == .terminal)

        var maximizedSessions = PCodeSpaceLayout()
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
        #expect(PCodeShellDrawerLayout.minShell == 108)
        #expect(PCodeShellDrawerLayout.clampedHeight(requested: 200, totalHeight: 800) == 200)
        #expect(PCodeShellDrawerLayout.clampedHeight(requested: 50, totalHeight: 800) == 108)
        #expect(PCodeShellDrawerLayout.clampedHeight(requested: 700, totalHeight: 800) == 600)
        // Cramped windows still preserve minSession (200pt) even if drawer drops below minShell.
        #expect(PCodeShellDrawerLayout.clampedHeight(requested: 200, totalHeight: 260) == 60)
        #expect(PCodeShellDrawerLayout.clampedHeight(requested: 50, totalHeight: 260) == 60)
        #expect(PCodeShellDrawerLayout.clampedHeight(requested: 200, totalHeight: 150) == 0)
    }

    @Test func shellDrawerLayoutDisplayPathPrefersNonEmptyPwd() {
        let home = PCodeWorkspace.normalizePath(NSHomeDirectory())
        #expect(PCodeShellDrawerLayout.effectivePath(pwd: "/tmp/sub", fallback: "/tmp/root") == "/tmp/sub")
        #expect(PCodeShellDrawerLayout.effectivePath(pwd: "  /tmp/sub/  ", fallback: "/tmp/root") == "/tmp/sub")
        #expect(PCodeShellDrawerLayout.effectivePath(pwd: "/", fallback: "/tmp/root") == "/")
        #expect(PCodeShellDrawerLayout.effectivePath(pwd: nil, fallback: "/tmp/root") == "/tmp/root")
        #expect(PCodeShellDrawerLayout.effectivePath(pwd: nil, fallback: "  /tmp/root/  ") == "/tmp/root")
        #expect(PCodeShellDrawerLayout.effectivePath(pwd: "", fallback: "/tmp/root") == "/tmp/root")
        #expect(PCodeShellDrawerLayout.effectivePath(pwd: "   ", fallback: "/tmp/root") == "/tmp/root")

        #expect(PCodeShellDrawerLayout.displayPath(pwd: home + "/p/pcode", fallback: "/tmp") == "~/p/pcode")
        #expect(PCodeShellDrawerLayout.displayPath(pwd: home + "/p/pcode/", fallback: "/tmp") == "~/p/pcode")
        #expect(PCodeShellDrawerLayout.displayPath(pwd: "  " + home + "/  ", fallback: "/tmp") == "~")
        #expect(PCodeShellDrawerLayout.displayPath(pwd: home, fallback: "/tmp") == "~")
        #expect(PCodeShellDrawerLayout.displayPath(pwd: home + "/", fallback: "/tmp") == "~")
        #expect(PCodeShellDrawerLayout.displayPath(pwd: nil, fallback: home + "/fallback/") == "~/fallback")
        #expect(PCodeShellDrawerLayout.displayPath(pwd: nil, fallback: home + "/") == "~")
        #expect(PCodeShellDrawerLayout.displayPath(pwd: "", fallback: "/tmp/other") == "/tmp/other")
    }
}
