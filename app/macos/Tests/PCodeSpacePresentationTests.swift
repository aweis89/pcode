import Foundation
import Testing
@testable import Ghostty

struct PCodeSpacePresentationTests {
    @Test func switchingRetainsTransientStateButRestartOnlyRestoresStableReferences() throws {
        let suite = "SpacePresentationTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let work = UUID(), personal = UUID()
        let store = PCodeSpacePresentations(defaults: defaults)
        var state = PCodeSpacePresentation()
        state.layout.split(with: .browser, onLeft: true)
        state.layout.activate(.sessions)
        state.fraction = 0.38
        state.boardProject = "/project"
        state.boardSearch = "temporary search text"
        state.collapsed = ["/project"]
        state.expandedBacklogs = ["/second"]
        state.unreadOnly = true
        state.browserTab = UUID()
        state.selection = try JSONDecoder().decode(PCodeSpacePane.self, from: Data(#"{"sessionID":"saved"}"#.utf8))
        state.selection?.paneID = UUID()
        store[work] = state
        store[personal] = PCodeSpacePresentation()
        #expect(store[work]?.boardSearch == state.boardSearch)
        #expect(store[work]?.browserTab == state.browserTab)
        #expect(store[work]?.selection == state.selection)
        #expect(store[personal]?.layout.focused == .sessions)
        #expect(store[personal]?.layout.right == nil)
        #expect(store[personal]?.boardProject == nil)

        let reopened = PCodeSpacePresentations(defaults: defaults)
        let restored = try #require(reopened[work])
        #expect(restored.selection?.sessionID == "saved")
        #expect(restored.selection?.paneID == nil)
        #expect(restored.layout == state.layout)
        #expect(restored.fraction == 0.38)
        #expect(restored.unreadOnly && restored.collapsed == ["/project"])
        #expect(restored.expandedBacklogs == ["/second"])
        #expect(restored.boardSearch.isEmpty)
        #expect(restored.browserTab == nil)
        reopened[work] = nil
        let afterDeletion = PCodeSpacePresentations(defaults: defaults)
        #expect(afterDeletion[work] == nil)
        #expect(afterDeletion[personal] != nil)
    }

    @Test func damagedLayoutCannotMountTheSameSurfaceTwice() throws {
        let data = Data(#"{"left":"terminal","right":"terminal","focused":"board","maximized":true}"#.utf8)
        let layout = try JSONDecoder().decode(PCodeSpaceLayout.self, from: data)
        #expect(layout.visible == [.terminal])
        #expect(layout.focused == .terminal)
        #expect(layout.right == nil && !layout.maximized)
    }
}
