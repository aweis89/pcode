import AppKit
import Combine
import Testing
@testable import Pcode

/// Browser views observe `PCodeWindowBrowser` alone, so what it relays is what they redraw for.
@MainActor
struct PCodeWindowBrowserTests {
    private func makeWorkspace(sharing first: PCodeWorkspace? = nil) throws -> PCodeWorkspace {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        return PCodeWorkspace(ghostty: ghostty, sharing: first)
    }

    private func makePane() -> PCodeSessionPane {
        let path = PCodePaths.normalize("/tmp/window-browser-\(UUID())")
        let composer = PCodeComposerSession(
            directory: path, resumeSessionID: nil, launchHostID: "cafe0001", existingHostID: "cafe0001")
        return PCodeSessionPane(composer: composer, directory: path, projectPath: path, sessionID: "window-browser")
    }

    @Test func everythingItReadsFromTheWindowRedrawsBrowserViews() throws {
        let workspace = try makeWorkspace()
        let pane = makePane()
        defer {
            workspace.resources.panes = []
            pane.browserStore.teardown()
            pane.composer.stop()
        }
        var changes = 0
        let subscription = workspace.browser.objectWillChange.sink { changes += 1 }
        defer { subscription.cancel() }
        func redraws(_ change: () -> Void) -> Bool {
            changes = 0
            change()
            return changes > 0
        }
        #expect(redraws { workspace.spaceLayout.activate(.browser) })
        #expect(redraws { workspace.presentedSpaceID = UUID() })
        #expect(redraws { workspace.presentedSpaceID = nil })
        #expect(redraws { workspace.resources.panes = [pane] })
        #expect(redraws { workspace.selected = pane.id })
        #expect(workspace.browser.selectedPane === pane)
        #expect(redraws { workspace.selected = nil })
        #expect(redraws { workspace.showingDirectoryPicker = true })
        #expect(workspace.browser.host.hasSheet())
        #expect(redraws { workspace.showingDirectoryPicker = false })
        #expect(redraws { workspace.showingQuickAddTask = true })
        #expect(redraws { workspace.showingQuickAddTask = false })
        #expect(redraws { workspace.editingTask = nil })
        #expect(redraws { workspace.sessionSearch.begin(projectPath: nil, spaceID: UUID(), projects: nil) })
        #expect(redraws { workspace.sessionSearch.end() })
        #expect(redraws { workspace.browserRegistry.objectWillChange.send() })
        #expect(redraws { workspace.resources.sessionHistory.objectWillChange.send() })
        #expect(redraws { workspace.navigator.leave(nil) })
        #expect(redraws { workspace.conductor.objectWillChange.send() })
        #expect(redraws { workspace.resources.dormant = [] })
    }

    @Test func itsOwnStateRedrawsBothItsViewsAndTheWindows() throws {
        let workspace = try makeWorkspace()
        let browser = workspace.browser
        var views = 0, window = 0
        let subscriptions = [
            browser.objectWillChange.sink { views += 1 }, workspace.objectWillChange.sink { window += 1 },
        ]
        defer { subscriptions.forEach { $0.cancel() } }
        browser.palette = PCodeBrowserPaletteRequest(mode: .all, poppedOut: false)
        #expect((views, window) == (1, 1))
        browser.presentation.toolbarFitsAddress.toggle()
        #expect((views, window) == (2, 2))
        browser.presentation.isPoppedOut = true
        #expect((views, window) == (3, 3))
        browser.presentation.isPoppedOut = false
    }

    /// Tab titles change all the time; only Browser views should redraw for them.
    @Test func relayedChangesDoNotComeBackToTheWindow() throws {
        let workspace = try makeWorkspace()
        var window = 0
        let subscription = workspace.objectWillChange.sink { window += 1 }
        defer { subscription.cancel() }
        workspace.browserRegistry.objectWillChange.send()
        #expect(window == 0)
        workspace.showingDirectoryPicker = true
        #expect(window == 1)
    }

    @Test func windowsShareTheAssistantAndTabsButNotThePresentation() throws {
        let first = try makeWorkspace()
        let second = try makeWorkspace(sharing: first)
        let third = try makeWorkspace(sharing: second)
        #expect(second.browser !== first.browser)
        #expect(second.browser.assistant === first.browser.assistant)
        #expect(third.browser.assistant === first.browser.assistant)
        #expect(second.browser.registry === first.browser.registry)
        second.browser.presentation.isPoppedOut = true
        second.browser.palette = PCodeBrowserPaletteRequest(mode: .tabs, poppedOut: true)
        #expect(!first.browser.presentation.isPoppedOut)
        #expect(first.browser.palette == nil)
        second.browser.presentation.isPoppedOut = false
    }

    @Test func aStoreShownInOneWindowBelongsToItFromTheOther() throws {
        let first = try makeWorkspace()
        let second = try makeWorkspace(sharing: first)
        first.resources.activePresentations = { [weak first, weak second] in [first, second].compactMap { $0 } }
        let store = PCodeInspectorBrowserStore(projectPath: nil, supportsAgent: false)
        defer { store.teardown() }
        #expect(first.browser.otherOwner(of: store) == nil)
        second.browser.presentation.focusStore = store
        #expect(first.browser.otherOwner(of: store) === second.browser)
        #expect(second.browser.otherOwner(of: store) == nil)
        second.browser.presentation.focusStore = nil
    }

    @Test func aClosedWindowsWorkspaceIsReleasedWithItsBrowser() throws {
        let first = try makeWorkspace()
        weak var workspace: PCodeWorkspace?
        weak var browser: PCodeWindowBrowser?
        try autoreleasepool {
            let second = try makeWorkspace(sharing: first)
            second.browser.palette = PCodeBrowserPaletteRequest(mode: .all, poppedOut: false)
            _ = second.browser.assistant
            workspace = second
            browser = second.browser
        }
        #expect(workspace == nil)
        #expect(browser == nil)
    }
}
