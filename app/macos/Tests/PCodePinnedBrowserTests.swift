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

    @Test func hubTeardownReconcilesStoresWithOnlyPinnedTabs() {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let hub = PCodePinnedBrowserHub(settings: settings)
        let store = PCodeInspectorBrowserStore(projectPath: nil, settings: settings, pinnedHub: hub)
        defer { store.teardown() }

        let onlyTab = store.activeTab
        store.pinTab(onlyTab.id)
        #expect(store.sessionTabs.isEmpty)
        #expect(store.tabs.count == 1)

        // Tearing down the hub must leave every live store with a valid blank tab (never crash).
        hub.teardown()
        #expect(onlyTab.isClosed)
        #expect(store.tabs.count == 1)
        #expect(store.activeTab.id != onlyTab.id)
    }

    @Test func sessionBOffDoesNotUnpausePinnedTabOrCancelSessionAHandoff() async {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let hub = PCodePinnedBrowserHub(settings: settings)
        let storeA = PCodeInspectorBrowserStore(projectPath: nil, settings: settings, pinnedHub: hub)
        let storeB = PCodeInspectorBrowserStore(projectPath: nil, settings: settings, pinnedHub: hub)
        defer {
            storeA.teardown()
            storeB.teardown()
            hub.teardown()
        }

        let pinned = storeA.activeTab
        storeA.pinTab(pinned.id)

        // Session A starts a human handoff on the pinned tab.
        let handoffA = Task { @MainActor in
            await storeA.performRPCAction(
                "request_human",
                params: ["tab_id": pinned.id.uuidString, "reason": "Session A login"]
            )
        }
        await Task.yield()
        #expect(pinned.isWaitingForHuman)

        // Session B running `/browser off` (`cancel_handoff`) must NOT cancel Session A's handoff.
        _ = await storeB.performRPCAction("cancel_handoff", params: [:])
        #expect(pinned.isWaitingForHuman)
        #expect(pinned.humanHandoffReason == "Session A login")

        // Session A resuming completes Session A's handoff cleanly.
        storeA.resumeAgent(tabID: pinned.id)
        let resA = await handoffA.value
        #expect((resA["ok"] as? Bool) == true)

        // User pausing the pinned tab must NOT be cleared by Session B's `cancel_handoff` either.
        storeA.takeControl(tabID: pinned.id)
        #expect(pinned.isPausedByUser)
        _ = await storeB.performRPCAction("cancel_handoff", params: [:])
        #expect(pinned.isPausedByUser)
        storeA.resumeAgent(tabID: pinned.id)
    }

    @Test func closeTabWaitsWhileTabIsPaused() async {
        let store = PCodeBrowserTabTests.makeStore()
        defer { store.teardown() }

        let tab1 = store.activeTab
        let tab2 = store.newTab()
        store.selectTab(tab1.id)
        store.takeControl(tabID: tab1.id)

        let closeTask = Task { @MainActor in
            await store.performRPCAction("close_tab", params: ["tab_id": tab1.id.uuidString])
        }
        await Task.yield()
        // Still open while paused.
        #expect(store.tab(withID: tab1.id) != nil)
        #expect(store.tab(withID: tab2.id) != nil)

        store.cancelHumanHandoff(tabID: tab1.id)
        let result = await closeTask.value
        #expect((result["ok"] as? Bool) == false)
        #expect(store.tab(withID: tab1.id) != nil)
    }
}
