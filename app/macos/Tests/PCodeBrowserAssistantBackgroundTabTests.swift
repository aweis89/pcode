import Foundation
import Testing
@testable import Ghostty

struct PCodeBrowserAssistantBackgroundTabTests {
    @MainActor
    private func makeStore(_ settings: PCodeBrowserSettingsStore) -> PCodeInspectorBrowserStore {
        PCodeInspectorBrowserStore(
            projectPath: "/proj", supportsAgent: true, requiresTabConsent: true,
            settings: settings, history: PCodeBrowserProfileTrustTests.makeHistory(),
            trustPrompt: { _, _ in .allowOnce })
    }

    @MainActor
    private func makeAssistant(_ store: PCodeInspectorBrowserStore) -> (PCodeBrowserAssistant, FakeBrowserAssistantTransport) {
        let transport = FakeBrowserAssistantTransport()
        let assistant = PCodeBrowserAssistant(
            source: .init(stores: { [store] }, currentTabID: { store.activeTabID }), makeTransport: { transport })
        return (assistant, transport)
    }

    @Test @MainActor
    func opensBehindFocusedTabInItsProfileAndSharesOnlyIt() throws {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let work = try #require(settings.addProfile(name: "Work"))
        let store = makeStore(settings)
        let focused = store.newTab(profileID: work.id)
        let other = store.newTab(activate: false)
        let (assistant, transport) = makeAssistant(store)
        assistant.ask(tabIDs: [focused.id, other.id], selection: "unrelated", prompt: "Find flights")
        #expect(assistant.selection == "unrelated")

        let id = try #require(assistant.openBackgroundTabForAgent())
        let tab = try #require(store.tab(withID: id))
        #expect(store.activeTabID == focused.id)  // No focus stealing.
        #expect(tab.profileID == work.id)
        #expect(assistant.nextScope.map(\.id) == [id])
        #expect(!assistant.isFollowingCurrentTab)
        #expect(assistant.draft == "Find flights")
        #expect(assistant.selection == nil)

        assistant.receive(.ready(protocol: 1, model: nil, error: nil))
        #expect(assistant.submit())
        let send = try #require(transport.sent.last)
        #expect(send["tab_ids"] as? [String] == [id.uuidString])
        #expect(!(send["text"] as? String ?? "").contains("unrelated"))
    }

    @Test @MainActor
    func disabledWhenFocusedProfileBlocksAgents() throws {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let locked = try #require(settings.addProfile(name: "Prod"))
        settings.setAllowAgent(false, forProfile: locked.id)
        let store = makeStore(settings)
        store.newTab(profileID: locked.id)
        let (assistant, _) = makeAssistant(store)
        let before = store.tabs.count
        #expect(!assistant.canOpenBackgroundTab)
        #expect(assistant.openBackgroundTabForAgent() == nil)
        #expect(store.tabs.count == before)
        #expect(assistant.isFollowingCurrentTab)
    }

    @Test @MainActor
    func activityStatusNamesWorkingPausedAndApproval() throws {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let store = makeStore(settings)
        let shared = store.activeTab
        let (assistant, _) = makeAssistant(store)
        #expect(assistant.activityStatus == nil)
        assistant.ask(tabIDs: [shared.id], prompt: "Go")
        assistant.receive(.ready(protocol: 1, model: nil, error: nil))
        assistant.submit()
        let turn = try #require(assistant.activeTurnID)
        #expect(assistant.activityStatus == "Working")
        assistant.pause()
        #expect(assistant.activityStatus == "Paused")
        assistant.resume()
        assistant.receive(.browserAction(callID: "c1", turnID: turn, action: "click", params: ["tab_id": shared.id.uuidString]))
        #expect(assistant.activityStatus == "Waiting for approval")
        assistant.cancel()
        #expect(assistant.activityStatus == nil)
    }
}
