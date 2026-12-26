import Foundation
import Testing
@testable import Pcode

@MainActor
struct AppExtensionsTests {
    @Test func tabsAreSessionsPlusWhatWasAddedOrIsOpen() {
        var layout = SpaceLayout()
        #expect(WorkspaceSurface.available(added: [], open: layout, order: "") == [.sessions])
        #expect(WorkspaceSurface.available(added: [.terminal], open: layout, order: "") == [.sessions, .terminal])

        // A link can open Browser without it being added; its tab lasts as long as the page.
        layout.activate(.browser)
        #expect(WorkspaceSurface.available(added: [], open: layout, order: "browser,sessions") == [.browser, .sessions])
        layout.activate(.sessions)
        #expect(WorkspaceSurface.available(added: [], open: layout, order: "") == [.sessions])

        // Behind a maximized neighbour it is still open.
        layout.split(with: .browser)
        layout.activate(.sessions)
        layout.maximize()
        #expect(layout.visible == [.sessions])
        #expect(WorkspaceSurface.available(added: [], open: layout, order: "") == [.sessions, .browser])
    }

    @Test func splitToggleFallsBackToAnAddedPage() {
        #expect(SpaceLayout().reopen(boardEnabled: true) == .browser)
        #expect(SpaceLayout().reopen(boardEnabled: true, fallback: .terminal) == .terminal)
    }

    @Test func savedListDropsUnknownIdsAndLeavesTheBoardToItsPreference() {
        #expect(ExtensionStore.decode("", board: false) == [])
        #expect(ExtensionStore.decode("browser,retired,board", board: false) == [.browser])
        #expect(ExtensionStore.decode("terminal", board: true) == [.terminal, .board])
        #expect(ExtensionStore.encode([.terminal, .board, .browser]) == "browser,terminal")
    }

    @Test func addingAndRemovingIsRemembered() throws {
        let suite = "AppExtensionsTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ExtensionStore(defaults: defaults)
        store.set(.browser, added: true)
        store.set(.terminal, added: true)
        store.set(.browser, added: false)
        #expect(!store.isAdded(.browser) && store.isAdded(.terminal))
        #expect(ExtensionStore(defaults: defaults).added == store.added)
    }

    @Test func everyPageButSessionsIsAnExtension() {
        #expect(WorkspaceSurface.allCases.filter { AppExtension($0) == nil } == [.sessions])
        #expect(AppExtension.allCases.allSatisfy { AppExtension($0.surface) == $0 })
    }
}
