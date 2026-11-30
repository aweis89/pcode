import Foundation
import Testing
@testable import Ghostty

struct PCodeInspectorBrowserTests {
    @Test @MainActor
    func tabMetadataAndOpenBrowser() {
        #expect(PCodeInspectorTab.browser.title == "Browser")
        #expect(PCodeInspectorTab.browser.systemImage == "globe")

        let state = PCodeInspectorState()
        state.close()
        #expect(!state.isOpen)
        state.openBrowser()
        #expect(state.isOpen)
        #expect(state.activeTab == .browser)
    }

    @Test @MainActor
    func normalizeURLHandlesLocalhostAndBareDomains() {
        #expect(PCodeInspectorBrowserStore.normalizeURL("localhost:3000")?.absoluteString == "http://localhost:3000")
        #expect(PCodeInspectorBrowserStore.normalizeURL("127.0.0.1:8080/api")?.absoluteString == "http://127.0.0.1:8080/api")
        #expect(PCodeInspectorBrowserStore.normalizeURL("example.com/docs")?.absoluteString == "https://example.com/docs")
        #expect(PCodeInspectorBrowserStore.normalizeURL("https://github.com")?.absoluteString == "https://github.com")
        #expect(PCodeInspectorBrowserStore.normalizeURL("HTTPS://github.com")?.absoluteString == "HTTPS://github.com")
        #expect(PCodeInspectorBrowserStore.normalizeURL("about:blank")?.absoluteString == "about:blank")
        #expect(PCodeInspectorBrowserStore.normalizeURL("   ") == nil)
    }

    @Test @MainActor
    func humanHandoffPausesAndResumes() async {
        let store = PCodeBrowserTabTests.makeStore()
        let task = Task { @MainActor in
            await store.performRPCAction("request_human", params: ["reason": "Sign in to GitHub"])
        }

        // Let the task suspend on the human handoff continuation.
        await Task.yield()
        #expect(store.isWaitingForHuman)
        #expect(store.humanHandoffReason == "Sign in to GitHub")

        store.resumeAgent()
        let result = await task.value
        #expect((result["ok"] as? Bool) == true)
        #expect((result["status"] as? String) == "resumed")
        #expect(!store.isWaitingForHuman)
        #expect(store.humanHandoffReason == nil)
    }

    @Test @MainActor
    func humanHandoffCancelReturnsError() async {
        let store = PCodeBrowserTabTests.makeStore()
        let task = Task { @MainActor in
            await store.performRPCAction("request_human", params: ["reason": "Enter 2FA"])
        }

        await Task.yield()
        #expect(store.isWaitingForHuman)

        store.cancelHumanHandoff()
        let result = await task.value
        #expect((result["ok"] as? Bool) == false)
        #expect((result["status"] as? String) == "cancelled")
        #expect(!store.isWaitingForHuman)
    }

    @Test @MainActor
    func takeControlHoldsSubsequentAgentActionUntilResumed() async {
        let store = PCodeBrowserTabTests.makeStore()
        store.takeControl()
        #expect(store.isPausedByUser)

        let task = Task { @MainActor in
            await store.performRPCAction("console_logs", params: [:])
        }

        await Task.yield()
        store.resumeAgent()
        let result = await task.value
        #expect((result["ok"] as? Bool) == true)
        #expect(!store.isPausedByUser)
    }
}
