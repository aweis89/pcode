import Foundation
import Testing
import WebKit
@testable import Ghostty

@MainActor
struct PCodeBrowserAuthHandoffTests {
    @Test func onlyReviewedTextReturnsToTheRequestingAgent() async throws {
        let suite = "auth-handoff-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(UUID().uuidString, forKey: "BitwardenProfileID")
        let settings = PCodeBrowserSettingsStore(defaults: defaults)
        let profile = try #require(settings.addProfile(name: "Fixture"))
        defer { settings.deleteProfile(profile.id) }
        let history = PCodeBrowserProfileTrustTests.makeHistory()
        let store = PCodeInspectorBrowserStore(settings: settings, history: history)
        let sibling = PCodeInspectorBrowserStore(settings: settings, history: history)
        let isolated = PCodeBrowserSettingsStore(defaults: defaults, isolatedBitwarden: true)
        let destination = PCodeInspectorBrowserStore(supportsAgent: false, settings: isolated, history: history)
        defer { store.teardown(); sibling.teardown(); destination.teardown() }
        let tab = store.newTab(profileID: profile.id)
        let other = sibling.newTab(profileID: profile.id)
        let page = destination.activeTab
        #expect(tab.dataStore === other.dataStore)
        #expect(page.dataStore !== tab.dataStore)
        let base = "https://fixture.invalid"
        _ = settings.alwaysTrust(host: "fixture.invalid")
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<input type=password>", base: base + "/login?return=private")
        let grant = PCodeBrowserAssistantGrant(tabIDs: [tab.id])
        let params = ["tab_id": tab.id.uuidString]
        let pending = Task { @MainActor in
            let response = await store.performAssistantAction("snapshot", params: params, grant: grant)
            return response["elements"] as? String
        }
        defer { pending.cancel(); grant.revoke() }
        let version = other.agentAccessVersion
        for _ in 0..<160 where settings.loginBoundary == nil { try await Task.sleep(for: .milliseconds(25)) }
        let boundary = try #require(settings.loginBoundary)
        #expect(boundary.origin.absoluteString == base + "/")
        #expect(version != other.agentAccessVersion)
        tab.resumeAgent()
        #expect(tab.isAgentBlocked && other.isAgentBlocked)
        for action in ["open", "tabs", "new_tab", "close_tab", "switch_tab", "snapshot", "screenshot", "console_logs", "timeline", "network", "click", "press", "type", "fill_form", "navigate"] {
            let result = await sibling.performRPCAction(action, params: [:])
            #expect(result["blocked"] as? Bool == true, "\(action)")
        }
        let direct = await other.performAgentAction("screenshot", params: [:])
        #expect(direct["blocked"] as? Bool == true)
        boundary.destination = destination
        for url in [base + "/challenge", base + "/callback?code=sample", "https://other.invalid/home"] {
            try await PCodeBrowserProfileTrustTests.loadAsUser(page, "<p>Redirect</p>", base: url)
            await boundary.review(page) { _ in Issue.record("Off-origin or intermediate page offered"); return true }
            #expect(!boundary.sharing)
        }
        try await PCodeBrowserProfileTrustTests.loadAsUser(page, "<p>Account overview</p><form>Excluded</form>", base: base + "/home")
        await boundary.review(page) { _ in false }
        #expect(!boundary.sharing)
        await boundary.review(page) { $0 == "Account overview" }
        try #require(boundary.sharing)
        #expect(await pending.value == "Account overview")
        let pane = await store.performRPCAction("snapshot", params: params)
        #expect(pane["blocked"] as? Bool == true)
        for action in ["click", "screenshot", "navigate", "fill_form", "press"] {
            let result = await store.performAssistantAction(action, params: params, grant: grant)
            #expect(result["blocked"] as? Bool == true)
        }
        try await PCodeBrowserProfileTrustTests.loadAsUser(page, "<p>New page</p>", base: base + "/home")
        let stale = await store.performAssistantAction("snapshot", params: params, grant: grant)
        #expect(stale["blocked"] as? Bool == true)
        grant.revoke()
        #expect(settings.loginBoundary == nil)
        #expect(!other.isAgentBlocked)
    }

    @Test func queuedWorkDoesNotSurviveCancellation() async throws {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let store = PCodeInspectorBrowserStore(settings: settings, history: PCodeBrowserProfileTrustTests.makeHistory())
        defer { store.teardown() }
        let tab = store.activeTab
        let boundary = PCodeBrowserAuthHandoff(store: store, source: tab, origin: URL(string: "https://fixture.invalid/")!, request: UUID())
        let queued = await tab.withAgentActionLock {
            let work = Task { @MainActor in
                let result = await store.performRPCAction("snapshot", params: [:])
                return result["ok"] as? Bool
            }
            for _ in 0..<100 where tab.agentActionLockWaiters.isEmpty { await Task.yield() }
            #expect(!tab.agentActionLockWaiters.isEmpty)
            boundary.start()
            boundary.stop()
            return work
        }
        #expect(await queued.value == false)
        #expect(!tab.hasWebView)
    }
}
