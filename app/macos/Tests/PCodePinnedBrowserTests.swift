import Foundation
import Testing
@testable import Ghostty

@MainActor
struct PCodePinnedBrowserTests {
    @Test func pinnedTabsAreSharedAcrossSessionsAndSurviveSessionTeardown() {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let hub = PCodePinnedBrowserHub(settings: settings)
        let storeA = PCodeInspectorBrowserStore(projectPath: nil, settings: settings, pinnedHub: hub)
        let storeB = PCodeInspectorBrowserStore(projectPath: nil, settings: settings, pinnedHub: hub)
        defer {
            storeA.teardown()
            storeB.teardown()
            hub.teardown()
        }

        let tabA = storeA.activeTab
        let tabB = storeB.activeTab
        #expect(storeA.tabs.map(\.id) == [tabA.id])
        #expect(storeB.tabs.map(\.id) == [tabB.id])

        // Pinning Tab A places it at the front of both stores' tab strips.
        storeA.pinTab(tabA.id)
        #expect(tabA.isPinned)
        #expect(storeA.tabs.map(\.id) == [tabA.id])
        #expect(storeB.tabs.map(\.id) == [tabA.id, tabB.id])
        #expect(storeB.tab(withID: tabA.id) === tabA)

        // Closing Session A tears down only its session tabs, leaving the pinned tab alive.
        storeA.teardown()
        #expect(!tabA.isClosed)
        #expect(tabA.isPinned)
        #expect(storeB.tabs.map(\.id) == [tabA.id, tabB.id])

        // Unpinning from Session B moves Tab A into Session B's session tabs without closing it.
        storeB.selectTab(tabA.id)
        storeB.unpinTab(tabA.id)
        #expect(!tabA.isPinned)
        #expect(!tabA.isClosed)
        #expect(hub.tabs.isEmpty)
        #expect(storeB.tabs.map(\.id) == [tabA.id, tabB.id])
        #expect(storeB.activeTabID == tabA.id)
    }

    @Test func perTabHandoffAndPauseDoNotBlockOtherTabs() async {
        let store = PCodeBrowserTabTests.makeStore()
        defer { store.teardown() }

        let tab1 = store.activeTab
        let tab2 = store.newTab()
        store.selectTab(tab1.id)

        // Request human handoff on Tab 1.
        let handoffTask = Task { @MainActor in
            await store.performRPCAction(
                "request_human",
                params: ["tab_id": tab1.id.uuidString, "reason": "Sign in on Tab 1"]
            )
        }
        await Task.yield()

        #expect(tab1.isWaitingForHuman)
        #expect(tab1.humanHandoffReason == "Sign in on Tab 1")
        #expect(!tab2.isWaitingForHuman)
        #expect(!tab2.isPausedByUser)
        #expect(tab2.humanHandoffReason == nil)

        // Switching to Tab 2 reflects Tab 2's unpaused state on the store conveniences.
        store.selectTab(tab2.id)
        #expect(!store.isWaitingForHuman)
        #expect(!store.isPausedByUser)
        #expect(store.hasAnyTabWaitingForHuman)

        // Agent actions targeting Tab 2 proceed immediately even while Tab 1 is waiting for human.
        let tab2Result = await store.performRPCAction("console_logs", params: ["tab_id": tab2.id.uuidString])
        #expect((tab2Result["ok"] as? Bool) == true)

        // Agent actions targeting Tab 1 wait until Tab 1 is resumed.
        let tab1BlockedTask = Task { @MainActor in
            await store.performRPCAction("console_logs", params: ["tab_id": tab1.id.uuidString])
        }
        await Task.yield()

        store.resumeAgent(tabID: tab1.id)
        let handoffResult = await handoffTask.value
        let tab1Result = await tab1BlockedTask.value
        #expect((handoffResult["ok"] as? Bool) == true)
        #expect((tab1Result["ok"] as? Bool) == true)
        #expect(!tab1.isWaitingForHuman)
    }

    @Test func closingPausedTabCancelsItsHandoff() async {
        let store = PCodeBrowserTabTests.makeStore()
        defer { store.teardown() }

        let tab1 = store.activeTab
        _ = store.newTab()

        let handoffTask = Task { @MainActor in
            await store.performRPCAction(
                "request_human",
                params: ["tab_id": tab1.id.uuidString, "reason": "Enter code"]
            )
        }
        await Task.yield()
        #expect(tab1.isWaitingForHuman)

        store.closeTab(tab1.id)
        let result = await handoffTask.value
        #expect((result["ok"] as? Bool) == false)
        #expect((result["status"] as? String) == "cancelled")
        #expect(!tab1.isWaitingForHuman)
    }

    @Test func hostClientStateDecodesBrowserPaneEnabled() {
        var state = PCodeHostClientState()
        #expect(!state.browserPaneEnabled)

        state.applySession(["browser_pane": true])
        #expect(state.browserPaneEnabled)

        state.applySession(["browser_pane": false])
        #expect(!state.browserPaneEnabled)
    }
}
