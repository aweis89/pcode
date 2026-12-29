import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Pcode

struct ShellTabsTests {
    @Test func closingATabKeepsAnAdjacentTabActive() {
        func next(_ removed: Int, _ active: Int, _ remaining: Int) -> Int {
            TerminalStore.activeIndex(afterRemoving: removed, active: active, remaining: remaining)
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
        #expect(ShellTab.label(title: "  vim  ", pwd: "/tmp/a", fallback: "/b") == "vim")
        #expect(ShellTab.label(title: "", pwd: "/tmp/proj", fallback: "/b") == "proj")
        #expect(ShellTab.label(title: "", pwd: nil, fallback: "/Users/me/repo") == "repo")
    }

    @Test func longLabelsLoseTheirMiddle() {
        let long = String(repeating: "a", count: 20) + String(repeating: "b", count: 20)
        let label = ShellTab.label(title: long, pwd: nil, fallback: "/")
        #expect(label.count == ShellTab.maxLabelLength)
        #expect(label.hasPrefix("aaaa") && label.hasSuffix("bbbb") && label.contains("…"))
    }

    @Test func offersSessionDirectoryOnlyWhenItDiffersFromActiveShell() {
        #expect(TerminalStore.sessionDirectoryToOffer(
            shellPWD: "/tmp/repo", shellFallback: "/tmp/repo", sessionDirectory: "/tmp/repo/"
        ) == nil)
        #expect(TerminalStore.sessionDirectoryToOffer(
            shellPWD: nil, shellFallback: "/tmp/repo", sessionDirectory: "/tmp/repo"
        ) == nil)
        #expect(TerminalStore.sessionDirectoryToOffer(
            shellPWD: "/tmp/repo", shellFallback: "/tmp/repo", sessionDirectory: nil
        ) == nil)
        #expect(TerminalStore.sessionDirectoryToOffer(
            shellPWD: "/tmp/repo", shellFallback: "/tmp/repo", sessionDirectory: "   "
        ) == nil)
        #expect(TerminalStore.sessionDirectoryToOffer(
            shellPWD: "/tmp/repo", shellFallback: "/tmp/repo", sessionDirectory: "/tmp/repo/.worktrees/feat/"
        ) == "/tmp/repo/.worktrees/feat")
        #expect(TerminalStore.sessionDirectoryToOffer(
            shellPWD: nil, shellFallback: "/tmp/other", sessionDirectory: "/tmp/repo"
        ) == "/tmp/repo")
    }

    @Test @MainActor func sharedTerminalsStayPutAcrossSessionsAndMoveWhenSpaceDeletes() throws {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let workspace = Workspace(ghostty: ghostty)
        let spaceA = workspace.spaceStore.activeSpaceID
        let spaceB = workspace.spaceStore.add(name: "Second").id
        workspace.presentedSpaceID = spaceA
        let rootA = Paths.normalize("/tmp/term-a-\(UUID())")
        let rootB = Paths.normalize("/tmp/term-b-\(UUID())")
        let paneA = SessionPane(
            composer: ComposerSession(directory: rootA, resumeSessionID: nil, launchHostID: "aaaa0001", existingHostID: "aaaa0001"),
            directory: rootA, projectPath: rootA, sessionID: "term-s1")
        let paneB = SessionPane(
            composer: ComposerSession(directory: rootB, resumeSessionID: nil, launchHostID: "bbbb0002", existingHostID: "bbbb0002"),
            directory: rootB, projectPath: rootB, sessionID: "term-s2")
        defer {
            workspace.terminals.retireAll()
            for pane in [paneA, paneB] { pane.composer.stop() }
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
        workspace.deleteSpace(spaceA)
        #expect(workspace.terminals.tabs(in: spaceA).isEmpty)
        #expect(workspace.terminals.tabs(in: spaceB).map(\.id) == [tab1.id, tab2.id])
        #expect(workspace.terminals.activeTab(in: spaceB)?.id == tab2.id)
    }

    @Test func newTabContextInheritsActiveProjectAndHonorsExplicitSessionDirectory() {
        // Plain `+` inherits active terminal's directory and project even if another session is selected.
        let inherited = TerminalStore.resolvedTabContext(
            directory: nil,
            projectPath: nil,
            currentPath: "/tmp/proj-a/sub",
            currentProject: "/tmp/proj-a",
            fallbackDirectory: "/tmp/proj-b",
            fallbackProject: "/tmp/proj-b"
        )
        #expect(inherited.directory == "/tmp/proj-a/sub")
        #expect(inherited.projectPath == "/tmp/proj-a")

        // Explicit session-directory chip opens in the session's directory and project.
        let explicit = TerminalStore.resolvedTabContext(
            directory: "/tmp/proj-b/.worktrees/feat/",
            projectPath: "/tmp/proj-b",
            currentPath: "/tmp/proj-a",
            currentProject: "/tmp/proj-a",
            fallbackDirectory: "/tmp/proj-b",
            fallbackProject: "/tmp/proj-b"
        )
        #expect(explicit.directory == "/tmp/proj-b/.worktrees/feat")
        #expect(explicit.projectPath == "/tmp/proj-b")
    }

    @Test @MainActor func terminalRevealAndDockHandleHiddenSessionsSplitsAndRestoredDirectory() throws {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let workspace = Workspace(ghostty: ghostty)
        let spaceA = workspace.spaceStore.activeSpaceID
        let spaceB = workspace.spaceStore.add(name: "Second").id
        workspace.resources.hasRestored = true
        workspace.presentedSpaceID = spaceA
        let rootA = Paths.normalize("/tmp/restore-a-\(UUID())")
        let rootB = Paths.normalize("/tmp/restore-b-\(UUID())")
        let paneA = SessionPane(
            composer: ComposerSession(directory: rootA, resumeSessionID: nil, launchHostID: "cccc0001", existingHostID: "cccc0001"),
            directory: rootA, projectPath: rootA, sessionID: "restore-a")
        let paneB = SessionPane(
            composer: ComposerSession(directory: rootB, resumeSessionID: nil, launchHostID: "dddd0002", existingHostID: "dddd0002"),
            directory: rootB, projectPath: rootB, sessionID: "restore-b")
        defer {
            workspace.resources.spacePresentations[spaceA] = nil
            workspace.resources.spacePresentations[spaceB] = nil
            workspace.terminals.retireAll()
            for pane in [paneA, paneB] { pane.composer.stop() }
        }
        workspace.resources.panes = [paneA, paneB]
        workspace.selected = paneA.id

        // Drawer left open while on a full-width Board is NOT mounted, so reveal switches to Terminal.
        let tab1 = try #require(workspace.ensureTerminal())
        workspace.shellDrawerVisible = true
        workspace.spaceLayout.activate(.board)
        #expect(!workspace.isTerminalDrawerMounted)
        workspace.selectTerminalTab(tab1.id, reveal: true)
        #expect(workspace.spaceLayout.focused == .terminal)

        // In a Sessions+Terminal split with Sessions focused, selecting a terminal tab focuses Terminal.
        workspace.spaceLayout.split(with: .sessions, onLeft: true)
        workspace.spaceLayout.activate(.sessions)
        #expect(workspace.spaceLayout.focused == .sessions)
        workspace.selectTerminalTab(tab1.id, reveal: true)
        #expect(workspace.spaceLayout.focused == .terminal)

        // ⌘J docks Terminal even when Board is focused in a Board+Terminal split.
        workspace.spaceLayout.keep(.board)
        workspace.spaceLayout.split(with: .terminal)
        workspace.spaceLayout.activate(.board)
        #expect(workspace.canPerform(.toggleShell))
        workspace.toggleShell()
        #expect(workspace.shellDrawerVisible && !workspace.spaceLayout.visible.contains(.terminal))

        // Restoring Space B with a saved drawer or Terminal surface starts its shell in paneB's directory.
        var savedB = SpacePresentation()
        savedB.selection = SpacePane(paneB)
        savedB.shellDrawerVisible = true
        workspace.resources.spacePresentations[spaceB] = savedB
        workspace.activateSpace(spaceB)
        #expect(workspace.selectedPane === paneB)
        #expect(workspace.activeTerminalTab?.initialDirectory == rootB)
    }

    @Test @MainActor func closingLastTerminalTabWhileHiddenBehindMaximizedSessionsRemovesTerminalSplit() throws {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let workspace = Workspace(ghostty: ghostty)
        let spaceA = workspace.spaceStore.activeSpaceID
        let spaceB = workspace.spaceStore.add(name: "Second").id
        workspace.presentedSpaceID = spaceA
        defer {
            workspace.resources.spacePresentations[spaceA] = nil
            workspace.resources.spacePresentations[spaceB] = nil
            workspace.terminals.retireAll()
        }

        let tab = try #require(workspace.ensureTerminal())
        workspace.spaceLayout.split(with: .terminal)
        workspace.spaceLayout.activate(.sessions)
        workspace.spaceLayout.maximize()
        #expect(workspace.spaceLayout.maximized)
        #expect(workspace.spaceLayout.visible == [.sessions])
        #expect(workspace.spaceLayout.contains(.terminal))

        // Closing the last terminal tab via Ghostty removes `.terminal` even while hidden behind maximized Sessions.
        workspace.terminals.surfaceClosed(tab.surface, processAlive: false)
        #expect(workspace.terminalTabs.isEmpty)
        #expect(!workspace.spaceLayout.contains(.terminal))
        #expect(!workspace.spaceLayout.maximized)
        #expect(workspace.spaceLayout.visible == [.sessions])
        #expect(!workspace.shellDrawerVisible)

        // Saved background Space presentation with `.terminal` hidden behind maximized Sessions is also cleaned up.
        var savedB = SpacePresentation()
        savedB.layout.split(with: .terminal)
        savedB.layout.activate(.sessions)
        savedB.layout.maximize()
        savedB.shellDrawerVisible = true
        workspace.resources.spacePresentations[spaceB] = savedB

        workspace.lastShellTabClosed(in: spaceB, hadFocus: false)
        let updatedB = try #require(workspace.resources.spacePresentations[spaceB])
        #expect(!updatedB.layout.contains(.terminal))
        #expect(!updatedB.layout.maximized)
        #expect(!updatedB.shellDrawerVisible)
    }

    @Test func terminalDrawerDividerControlsGrowUpwardAndShrinkDownward() {
        #expect(DividerControls.Growth.up.step(for: .upArrow) == 20)
        #expect(DividerControls.Growth.up.step(for: .downArrow) == -20)
        #expect(DividerControls.Growth.up.step(for: .leftArrow) == nil)
        #expect(DividerControls.Growth.up.step(for: .rightArrow) == nil)
    }
}
