import Foundation
import Testing
import WebKit
@testable import Ghostty

struct PCodeBrowserHandoffTests {
    @Test @MainActor
    func backgroundTabsReturnPinWithoutMovingFocus() async throws {
        let store = PCodeBrowserTabTests.makeStore()
        let first = store.activeTab
        let opened = await store.performRPCAction("new_tab", params: ["background": true])
        let second = try #require(store.tabs.last)
        #expect(first.id != second.id)
        #expect(opened["tab_id"] as? String == second.id.uuidString)
        #expect(store.activeTabID == first.id)
        store.takeControl()
        let pinned = await store.performRPCAction("switch_tab", params: ["tab_id": second.id.uuidString, "background": true])
        #expect(pinned["tab_id"] as? String == second.id.uuidString)
        #expect(store.activeTabID == first.id)
        #expect(store.describe(first)["status"] as? String == "paused")
        let blocked = await store.performRPCAction("switch_tab", params: ["tab_id": second.id.uuidString])
        #expect(blocked["ok"] as? Bool == false)
        let screenshot = await store.performRPCAction("screenshot", params: ["tab_id": second.id.uuidString])
        #expect(screenshot["ok"] as? Bool == false)
        #expect(store.activeTabID == first.id)
        store.resumeAgent()
    }

    @Test @MainActor
    func approvalBringsPinnedTabForwardAndRequiresExplicitResume() async throws {
        let store = PCodeBrowserTabTests.makeStore()
        let tab = store.newTab(activate: false)
        let task = Task { @MainActor in
            await store.performRPCAction("request_human", params: [
                "tab_id": tab.id.uuidString, "reason": "Review the changes", "kind": "approval",
                "next_step": "Submit the changes", "resume_on_navigation": true,
            ])
        }
        for _ in 0..<100 where !tab.isWaitingForHuman { await Task.yield() }
        defer { tab.cancelHumanHandoff() }
        try #require(tab.isWaitingForHuman)
        #expect(store.activeTabID == tab.id)
        #expect(store.describe(tab)["status"] as? String == "waiting_for_human")
        #expect(store.describe(tab)["handoff_kind"] as? String == "approval")
        #expect(tab.handoff?.nextStep == "Submit the changes")
        #expect(!tab.canOfferNavigationResume)
        store.resumeAgent()
        let result = await task.value
        #expect(result["status"] as? String == "resumed")
        #expect(tab.handoff == nil)
        #expect(store.describe(tab)["status"] as? String == "ready")
    }

    @Test @MainActor
    func onlyManualHandoffsCanBeArmedAndTakeControlDisarms() async throws {
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }
        for kind in [PCodeBrowserTab.Handoff.Kind.login, .approval, .manual] {
            let task = Task { @MainActor in
                await tab.requestHumanHandoff(reason: "Continue", details: .init(kind: kind, resumeOnNavigation: true))
            }
            for _ in 0..<100 where !tab.isWaitingForHuman { await Task.yield() }
            try #require(tab.isWaitingForHuman)
            #expect(!tab.resumeOnNavigation)
            tab.resumeOnNavigation = true
            #expect(tab.resumeOnNavigation == (kind == .manual))
            tab.takeControl()
            #expect(!tab.resumeOnNavigation)
            tab.clearPauseState()
            let status = await task.value
            #expect(status == "cancelled")
        }
    }

    @Test @MainActor
    func expectedTransitionRequiresDifferentPathOnSameOrigin() {
        let start = URL(string: "https://example.org/start")!
        for target in ["https://example.org/start?retry", "https://example.org/start#done",
                       "https://example.org/login", "https://example.org/approval", "https://example.org/sign-in",
                       "https://other.example.org/done", "http://example.org/done", "https://example.org:8443/done"] {
            #expect(!PCodeBrowserTab.Handoff.matchesTransition(from: start, to: URL(string: target)!))
        }
        #expect(PCodeBrowserTab.Handoff.matchesTransition(from: start, to: URL(string: "https://example.org/done")!))
    }
}
