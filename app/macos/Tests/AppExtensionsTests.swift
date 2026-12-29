import Foundation
import Testing
@testable import Pcode

@MainActor
struct AppExtensionsTests {
    @Test func tabsAreSessionsPlusWhatWasAddedOrIsOpen() {
        var layout = SpaceLayout()
        #expect(WorkspaceSurface.available(added: [], open: layout, order: "") == [.sessions])
        #expect(WorkspaceSurface.available(added: [.terminal], open: layout, order: "") == [.sessions, .terminal])

        // A shortcut can open Terminal without it being added; its tab lasts as long as the page.
        layout.activate(.terminal)
        #expect(WorkspaceSurface.available(added: [], open: layout, order: "terminal,sessions") == [.terminal, .sessions])
        layout.activate(.sessions)
        #expect(WorkspaceSurface.available(added: [], open: layout, order: "") == [.sessions])

        // Behind a maximized neighbour it is still open.
        layout.split(with: .terminal)
        layout.activate(.sessions)
        layout.maximize()
        #expect(layout.visible == [.sessions])
        #expect(WorkspaceSurface.available(added: [], open: layout, order: "") == [.sessions, .terminal])
    }

    @Test func splitToggleFallsBackToAnAddedPage() {
        #expect(SpaceLayout().reopen(boardEnabled: true) == .terminal)
        #expect(SpaceLayout().reopen(boardEnabled: true, fallback: .board) == .board)
    }

    @Test func savedListDropsUnknownIdsAndLeavesTheBoardToItsPreference() {
        #expect(ExtensionStore.decode("", board: false) == [])
        #expect(ExtensionStore.decode("terminal,browser,board", board: false) == [.terminal])
        #expect(ExtensionStore.decode("terminal", board: true) == [.terminal, .board])
        #expect(ExtensionStore.encode([.terminal, .board]) == "terminal")
    }

    @Test func addingAndRemovingIsRemembered() throws {
        let suite = "AppExtensionsTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ExtensionStore(defaults: defaults)
        store.set(.terminal, added: true)
        #expect(store.isAdded(.terminal))
        #expect(ExtensionStore(defaults: defaults).added == store.added)
        store.set(.terminal, added: false)
        #expect(ExtensionStore(defaults: defaults).added.isEmpty)
    }

    @Test func everyPageButSessionsIsAnExtension() {
        #expect(WorkspaceSurface.allCases.filter { AppExtension($0) == nil } == [.sessions])
        #expect(AppExtension.allCases.allSatisfy { AppExtension($0.surface) == $0 })
    }

    @Test func boardExtensionSummaryKeepsSlashTodoTogether() {
        #expect(AppExtension.board.summary.contains("/\u{2060}todo"))
        #expect(!AppExtension.board.summary.contains("/todo"))
    }
}
