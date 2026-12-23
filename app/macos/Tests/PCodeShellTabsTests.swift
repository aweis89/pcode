import AppKit
import Foundation
import Testing
@testable import Pcode

struct PCodeShellTabsTests {
    @Test func closingATabKeepsAnAdjacentTabActive() {
        func next(_ removed: Int, _ active: Int, _ remaining: Int) -> Int {
            PCodeTerminalStore.activeIndex(afterRemoving: removed, active: active, remaining: remaining)
        }
        // Closing the active tab moves to its right neighbour, or left when it was last.
        #expect(next(1, 1, 2) == 1)
        #expect(next(2, 2, 2) == 1)
        // Closing a tab before the active one keeps the same tab active.
        #expect(next(0, 2, 2) == 1)
        // Closing a tab after the active one changes nothing.
        #expect(next(2, 0, 2) == 0)
        // Closing the only tab leaves index 0.
        #expect(next(0, 0, 0) == 0)
    }

    @Test func tabLabelPrefersTitleThenDirectoryName() {
        #expect(PCodeShellTab.label(title: "  vim  ", pwd: "/tmp/a", fallback: "/b") == "vim")
        #expect(PCodeShellTab.label(title: "", pwd: "/tmp/proj", fallback: "/b") == "proj")
        #expect(PCodeShellTab.label(title: "", pwd: nil, fallback: "/Users/me/repo") == "repo")
    }

    @Test func longLabelsLoseTheirMiddle() {
        let long = String(repeating: "a", count: 20) + String(repeating: "b", count: 20)
        let label = PCodeShellTab.label(title: long, pwd: nil, fallback: "/")
        #expect(label.count == PCodeShellTab.maxLabelLength)
        #expect(label.hasPrefix("aaaa") && label.hasSuffix("bbbb") && label.contains("…"))
    }

    @Test func offersSessionDirectoryOnlyWhenItDiffersFromActiveShell() {
        #expect(PCodeTerminalStore.sessionDirectoryToOffer(
            shellPWD: "/tmp/repo", shellFallback: "/tmp/repo", sessionDirectory: "/tmp/repo/"
        ) == nil)
        #expect(PCodeTerminalStore.sessionDirectoryToOffer(
            shellPWD: nil, shellFallback: "/tmp/repo", sessionDirectory: "/tmp/repo"
        ) == nil)
        #expect(PCodeTerminalStore.sessionDirectoryToOffer(
            shellPWD: "/tmp/repo", shellFallback: "/tmp/repo", sessionDirectory: nil
        ) == nil)
        #expect(PCodeTerminalStore.sessionDirectoryToOffer(
            shellPWD: "/tmp/repo", shellFallback: "/tmp/repo", sessionDirectory: "   "
        ) == nil)
        #expect(PCodeTerminalStore.sessionDirectoryToOffer(
            shellPWD: "/tmp/repo", shellFallback: "/tmp/repo", sessionDirectory: "/tmp/repo/.worktrees/feat/"
        ) == "/tmp/repo/.worktrees/feat")
        #expect(PCodeTerminalStore.sessionDirectoryToOffer(
            shellPWD: nil, shellFallback: "/tmp/other", sessionDirectory: "/tmp/repo"
        ) == "/tmp/repo")
    }

    @Test @MainActor func sharedTerminalsStayPutAcrossSessionsAndMoveWhenSpaceDeletes() throws {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let workspace = PCodeWorkspace(ghostty: ghostty)
        let spaceA = workspace.browserRegistry.activeSpaceID
        let spaceB = workspace.browserRegistry.addSpace(name: "Second").id
        workspace.presentedSpaceID = spaceA
        let rootA = PCodePaths.normalize("/tmp/term-a-\(UUID())")
        let rootB = PCodePaths.normalize("/tmp/term-b-\(UUID())")
        let paneA = PCodeSessionPane(
            composer: PCodeComposerSession(directory: rootA, resumeSessionID: nil, launchHostID: "aaaa0001", existingHostID: "aaaa0001"),
            directory: rootA, projectPath: rootA, sessionID: "term-s1")
        let paneB = PCodeSessionPane(
            composer: PCodeComposerSession(directory: rootB, resumeSessionID: nil, launchHostID: "bbbb0002", existingHostID: "bbbb0002"),
            directory: rootB, projectPath: rootB, sessionID: "term-s2")
        defer {
            workspace.terminals.retireAll()
            workspace.browserRegistry.stop()
            for pane in [paneA, paneB] { pane.browserStore.teardown(); pane.composer.stop() }
        }
        workspace.resources.panes = [paneA, paneB]
        workspace.selected = paneA.id

        // Opening a terminal in Space A binds it to the Space, not to paneA.
        let tab1 = try #require(workspace.ensureTerminal())
        #expect(workspace.terminalTabs.map(\.id) == [tab1.id])
        #expect(workspace.activeTerminalTab?.id == tab1.id)

        // Switching sessions keeps the exact same active terminal tab.
        workspace.selected = paneB.id
        #expect(workspace.activeTerminalTab?.id == tab1.id)

        // Opening a second tab works across sessions, and closing paneA leaves both tabs alive.
        let tab2 = try #require(workspace.newTerminalTab(directory: rootB, projectPath: rootB))
        #expect(workspace.terminalTabs.map(\.id) == [tab1.id, tab2.id])
        #expect(workspace.activeTerminalTab?.id == tab2.id)
        workspace.close(paneA, stopHost: false, preserveLayout: false)
        #expect(workspace.terminalTabs.map(\.id) == [tab1.id, tab2.id])

        // Moving tabs when a Space is deleted preserves them in the heir Space.
        workspace.terminals.moveAllTabs(from: spaceA, to: spaceB)
        #expect(workspace.terminals.tabs(in: spaceA).isEmpty)
        #expect(workspace.terminals.tabs(in: spaceB).map(\.id) == [tab1.id, tab2.id])
        #expect(workspace.terminals.activeTab(in: spaceB)?.id == tab2.id)
    }
}
