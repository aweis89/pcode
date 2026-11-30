import AppKit
import Foundation
import Testing
import WebKit
@testable import Ghostty

struct PCodeBrowserTabTests {
    @Test @MainActor
    func storeStartsWithOneActiveTab() {
        let store = Self.makeStore()
        #expect(store.tabs.count == 1)
        #expect(store.activeTabID == store.tabs[0].id)
        #expect(store.activeTab.profileID == PCodeBrowserProfile.defaultID)
    }

    @Test @MainActor
    func newTabSelectAndCloseKeepAValidActiveTab() throws {
        let store = Self.makeStore()
        let first = store.activeTab
        let profile = try #require(store.settings.addProfile(name: "Work")).id
        let second = store.newTab(profileID: profile)
        let third = store.newTab()
        #expect(store.tabs.map(\.id) == [first.id, second.id, third.id])
        #expect(store.activeTabID == third.id)
        #expect(second.profileID == profile)

        store.selectTab(second.id)
        #expect(store.activeTabID == second.id)

        // Closing the active tab activates the one that took its place.
        store.closeTab(second.id)
        #expect(store.tabs.map(\.id) == [first.id, third.id])
        #expect(store.activeTabID == third.id)

        // Closing a background tab leaves the active one alone.
        store.closeTab(first.id)
        #expect(store.tabs.map(\.id) == [third.id])
        #expect(store.activeTabID == third.id)

        // The last tab is replaced with a blank one, never removed.
        store.closeTab(third.id)
        #expect(store.tabs.count == 1)
        #expect(store.activeTabID != third.id)
        #expect(store.activeTab.currentURLString.isEmpty)

        store.closeTab(UUID())
        #expect(store.tabs.count == 1)
    }

    @Test @MainActor
    func teardownLeavesOneBlankTab() {
        let store = Self.makeStore()
        store.newTab()
        store.newTab()
        store.teardown()
        #expect(store.tabs.count == 1)
        #expect(store.activeTabID == store.tabs[0].id)
    }

    @Test @MainActor
    func rpcTabActionsListSwitchAndClose() async {
        let store = Self.makeStore()
        let first = store.activeTab.id.uuidString

        let created = await store.performRPCAction("new_tab", params: [:])
        #expect(created["ok"] as? Bool == true)
        let createdID = (created["tab"] as? [String: Any])?["id"] as? String
        #expect(createdID == store.activeTab.id.uuidString)

        let listed = await store.performRPCAction("tabs", params: [:])
        let tabs = (listed["tabs"] as? [[String: Any]]) ?? []
        #expect(tabs.compactMap { $0["id"] as? String } == [first, createdID])
        #expect(tabs.map { $0["active"] as? Bool } == [false, true])

        let switched = await store.performRPCAction("switch_tab", params: ["tab_id": first])
        #expect(switched["ok"] as? Bool == true)
        #expect(store.activeTab.id.uuidString == first)

        let missing = await store.performRPCAction("switch_tab", params: [:])
        #expect(missing["ok"] as? Bool == false)
        let unknown = await store.performRPCAction("close_tab", params: ["tab_id": UUID().uuidString])
        #expect(unknown["ok"] as? Bool == false)
        #expect((unknown["error"] as? String)?.contains("No browser tab") == true)
        let badTarget = await store.performRPCAction("console_logs", params: ["tab_id": "nope"])
        #expect(badTarget["ok"] as? Bool == false)

        let closed = await store.performRPCAction("close_tab", params: ["tab_id": first])
        #expect(closed["ok"] as? Bool == true)
        #expect(store.tabs.count == 1)
        #expect(((closed["active_tab"] as? [String: Any])?["id"] as? String) == createdID)

        // Closing the last tab over RPC also leaves a fresh blank tab.
        let closedLast = await store.performRPCAction("close_tab", params: ["tab_id": createdID ?? ""])
        #expect(closedLast["ok"] as? Bool == true)
        #expect(store.tabs.count == 1)
        #expect(store.activeTab.id.uuidString != createdID)
    }

    @Test @MainActor
    func rpcActionsTargetTabIDOrDefaultToActiveTab() async throws {
        let store = Self.makeStore()
        let docs = store.activeTab
        let app = store.newTab()
        try await load(docs, "<h1>Docs page</h1>")
        try await load(app, "<h1>App page</h1>")
        #expect(store.activeTabID == app.id)

        let active = await store.performRPCAction("snapshot", params: [:])
        #expect(((active["text"] as? String) ?? "").contains("App page"))

        let targeted = await store.performRPCAction("snapshot", params: ["tab_id": docs.id.uuidString])
        #expect(((targeted["text"] as? String) ?? "").contains("Docs page"))
        // Targeting a background tab doesn't switch to it.
        #expect(store.activeTabID == app.id)
    }

    @Test @MainActor
    func pauseGateHoldsTabActionsPaneWide() async {
        let store = Self.makeStore()
        store.takeControl()
        let task = Task { @MainActor in
            await store.performRPCAction("new_tab", params: [:])
        }
        await Task.yield()
        #expect(store.tabs.count == 1)
        store.resumeAgent()
        let result = await task.value
        #expect(result["ok"] as? Bool == true)
        #expect(store.tabs.count == 2)
    }

    @Test @MainActor
    func closedTabRefusesPageWork() async {
        let store = Self.makeStore()
        let background = store.activeTab
        store.newTab()
        store.closeTab(background.id)
        #expect(background.isClosed)
        let result = await background.performAgentAction("snapshot", params: [:])
        #expect(result["ok"] as? Bool == false)
        #expect((result["error"] as? String)?.contains("closed") == true)
    }

    /// A store with its own settings (never the user's) and a prompt that blocks.
    @MainActor
    static func makeStore() -> PCodeInspectorBrowserStore {
        PCodeBrowserProfileTrustTests.makeStore().0
    }

    @MainActor
    private func load(_ tab: PCodeBrowserTab, _ html: String) async throws {
        tab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        tab.webView.loadHTMLString(html, baseURL: URL(string: "https://example.com/")!)
        for _ in 0..<100 {
            try await Task.sleep(nanoseconds: 50_000_000)
            if !tab.webView.isLoading, tab.webView.url != nil { break }
        }
    }
}
