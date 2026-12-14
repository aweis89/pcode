import AppKit
import Foundation
import Network
import Testing
import WebKit
@testable import Ghostty

/// Browser profiles on tabs, per-profile agent blocking, and the trusted-sites gate.
/// Every store here gets its own settings in a throwaway `UserDefaults` suite and a stubbed
/// trust prompt, so nothing reads or writes the user's real settings or shows a sheet.
struct PCodeBrowserProfileTrustTests {
    // MARK: - Helpers

    @MainActor
    final class PromptRecorder {
        var hosts: [String] = []
        var answer: PCodeInspectorBrowserStore.TrustChoice = .block
        var delayNanoseconds: UInt64 = 0
        /// Per-host delays, overriding `delayNanoseconds`. A withdrawn prompt (its task
        /// cancelled) stops waiting at once, as the real sheet ends.
        var delays: [String: UInt64] = [:]

        var prompt: PCodeInspectorBrowserStore.TrustPrompt {
            { [self] host, _ in
                hosts.append(host)
                let delay = delays[host] ?? delayNanoseconds
                if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
                return answer
            }
        }
    }

    @MainActor
    static func makeSettings() -> PCodeBrowserSettingsStore {
        let defaults = UserDefaults(suiteName: "pcode-browser-profile-tests-\(UUID().uuidString)")!
        return PCodeBrowserSettingsStore(defaults: defaults, profileDeleted: { _ in })
    }

    /// History in a throwaway directory, never the user's.
    @MainActor
    static func makeHistory() -> PCodeBrowserHistory {
        PCodeBrowserHistory(
            directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("pcode-browser-history-test-\(UUID().uuidString)"),
            saveDelay: 60
        )
    }

    @MainActor
    static func makeStore(
        project: String? = "/proj",
        settings: PCodeBrowserSettingsStore? = nil,
        history: PCodeBrowserHistory? = nil,
        prompt: PromptRecorder? = nil
    ) -> (PCodeInspectorBrowserStore, PCodeBrowserSettingsStore, PromptRecorder) {
        let settings = settings ?? makeSettings()
        let recorder = prompt ?? PromptRecorder()
        let store = PCodeInspectorBrowserStore(
            projectPath: project, settings: settings, history: history ?? makeHistory(), trustPrompt: recorder.prompt)
        return (store, settings, recorder)
    }

    /// A page loaded the way the user would (not an agent action, so never gated).
    @MainActor
    static func loadAsUser(_ tab: PCodeBrowserTab, _ html: String, base: String = "http://localhost/") async throws {
        tab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        tab.webView.loadHTMLString(html, baseURL: URL(string: base)!)
        for _ in 0..<100 {
            try await Task.sleep(nanoseconds: 50_000_000)
            if !tab.webView.isLoading, tab.webView.url != nil { break }
        }
    }

    /// The first `@eN` ref in a snapshot.
    @MainActor
    static func firstRef(_ store: PCodeInspectorBrowserStore) async -> String {
        let snapshot = await store.performRPCAction("snapshot", params: [:])
        let elements = (snapshot["elements"] as? String) ?? ""
        guard let range = elements.range(of: #"@e\d+"#, options: .regularExpression) else { return "@e1" }
        return String(elements[range])
    }

    // MARK: - Profiles on tabs

    @Test @MainActor
    func windowOpenOpensALinkedTabInTheOpenersProfile() async throws {
        let settings = Self.makeSettings()
        let work = try #require(settings.addProfile(name: "Work"))
        let (store, _, _) = Self.makeStore(settings: settings)
        let opener = store.newTab(profileID: work.id)
        try await Self.loadAsUser(opener, "<title>Dashboard</title>")

        // The page keeps a live handle to the window it opened, as in Safari.
        let gotHandle = try await opener.webView.evaluateJavaScript(
            "window.__w = window.open('http://127.0.0.1:9/app'); !!window.__w && !window.__w.closed")
        #expect(gotHandle as? Bool == true)

        #expect(store.tabs.count == 3)
        let opened = try #require(store.tabs.last)
        #expect(opened !== opener)
        #expect(store.activeTabID == opened.id)
        #expect(opened.profileID == work.id)
        #expect(opened.dataStore === settings.dataStore(for: work.id))
        #expect(opened.webView.configuration.websiteDataStore === settings.dataStore(for: work.id))
        #expect(opened.webView.navigationDelegate === opened)
    }

    @Test @MainActor
    func windowOpenFromABackgroundTabDoesNotSwitchTabs() async throws {
        let (store, _, _) = Self.makeStore()
        let background = store.newTab()
        try await Self.loadAsUser(background, "<title>Background</title>")
        let front = store.newTab()

        _ = try await background.webView.evaluateJavaScript("window.open('http://127.0.0.1:9/app'); true")

        #expect(store.tabs.count == 4)
        #expect(store.activeTabID == front.id)
    }

    @Test @MainActor
    func newTabsUseTheProjectDefaultProfile() throws {
        let settings = Self.makeSettings()
        let work = try #require(settings.addProfile(name: "Work"))
        settings.setDefaultProfile(work.id, forProject: "/proj")

        let (store, _, _) = Self.makeStore(settings: settings)
        #expect(store.activeTab.profileID == work.id)
        #expect(store.newTab().profileID == work.id)
        #expect(store.newTab(profileID: PCodeBrowserProfile.defaultID).profileID == PCodeBrowserProfile.defaultID)
        // An unknown profile falls back to the project default.
        #expect(store.newTab(profileID: UUID()).profileID == work.id)
        #expect(store.activeTab.dataStore === settings.dataStore(for: work.id))

        // Another project, or none, gets Default.
        let (other, _, _) = Self.makeStore(project: "/other", settings: settings)
        #expect(other.activeTab.profileID == PCodeBrowserProfile.defaultID)
        let (none, _, _) = Self.makeStore(project: nil, settings: settings)
        #expect(none.activeTab.profileID == PCodeBrowserProfile.defaultID)

        // Unset the default: new tabs go back to Default.
        settings.setDefaultProfile(nil, forProject: "/proj")
        #expect(store.newTab().profileID == PCodeBrowserProfile.defaultID)
    }

    @Test @MainActor
    func deletingAProfileClosesItsTabsAndFallsBackToDefault() throws {
        let settings = Self.makeSettings()
        let work = try #require(settings.addProfile(name: "Work"))
        settings.setDefaultProfile(work.id, forProject: "/proj")
        let (store, _, _) = Self.makeStore(settings: settings)
        let defaultTab = store.newTab(profileID: PCodeBrowserProfile.defaultID)
        store.newTab()
        #expect(store.tabs.filter { $0.profileID == work.id }.count == 2)

        settings.deleteProfile(work.id)
        #expect(store.tabs.map(\.id) == [defaultTab.id])
        #expect(store.newTab().profileID == PCodeBrowserProfile.defaultID)

        // A last tab in a deleted profile is replaced by one in Default, not the deleted one.
        let solo = try #require(settings.addProfile(name: "Solo"))
        settings.setDefaultProfile(solo.id, forProject: "/proj")
        let (lone, _, _) = Self.makeStore(settings: settings)
        #expect(lone.tabs.count == 1 && lone.activeTab.profileID == solo.id)
        settings.deleteProfile(solo.id)
        #expect(lone.tabs.count == 1)
        #expect(lone.activeTab.profileID == PCodeBrowserProfile.defaultID)
    }

    @Test @MainActor
    func badgeColorIsStablePerProfile() {
        let id = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        #expect(PCodeBrowserProfileBadge.colorIndex(for: id) == PCodeBrowserProfileBadge.colorIndex(for: id))
        #expect((0..<8).contains(PCodeBrowserProfileBadge.colorIndex(for: UUID())))
    }

    // MARK: - Agent block

    @Test @MainActor
    func tabsListProfileAndAgentAllowed() async throws {
        let settings = Self.makeSettings()
        let bank = try #require(settings.addProfile(name: "Bank"))
        settings.setAllowAgent(false, forProfile: bank.id)
        let (store, _, _) = Self.makeStore(settings: settings)
        let blocked = store.newTab(profileID: bank.id)

        let listed = await store.performRPCAction("tabs", params: [:])
        let tabs = (listed["tabs"] as? [[String: Any]]) ?? []
        #expect(tabs.count == 2)
        #expect(tabs[0]["profile"] as? String == "Default")
        #expect(tabs[0]["agent_allowed"] as? Bool == true)
        #expect(tabs[1]["id"] as? String == blocked.id.uuidString)
        #expect(tabs[1]["profile"] as? String == "Bank")
        #expect(tabs[1]["agent_allowed"] as? Bool == false)
        #expect(tabs[1]["profile_id"] as? String == bank.id.uuidString)
        // What the user has open in a profile the agent may not use stays private.
        #expect(tabs[1]["url"] == nil && tabs[1]["title"] == nil)
        #expect(tabs[0]["url"] != nil)
    }

    @Test @MainActor
    func agentActionsOnABlockedProfileFailAndTogglingAppliesAtOnce() async throws {
        let settings = Self.makeSettings()
        let bank = try #require(settings.addProfile(name: "Bank"))
        settings.setAllowAgent(false, forProfile: bank.id)
        let (store, _, _) = Self.makeStore(settings: settings)
        let open = store.activeTab
        let blocked = store.newTab(profileID: bank.id)
        let message = "This tab's profile (Bank) doesn't allow agent control."

        // The blocked tab is active: an action without tab_id says how to move on.
        let implicit = await store.performRPCAction("console_logs", params: [:])
        #expect(implicit["ok"] as? Bool == false)
        let implicitError = (implicit["error"] as? String) ?? ""
        #expect(implicitError.hasPrefix(message))
        #expect(implicitError.contains("new tab"))

        for action in ["console_logs", "snapshot", "navigate", "click", "request_human", "screenshot"] {
            let result = await store.performRPCAction(
                action, params: ["tab_id": blocked.id.uuidString, "url": "http://localhost/", "ref": "@e1"])
            #expect(result["ok"] as? Bool == false, "\(action)")
            #expect(result["error"] as? String == message, "\(action)")
        }

        store.selectTab(open.id)
        let switched = await store.performRPCAction("switch_tab", params: ["tab_id": blocked.id.uuidString])
        #expect(switched["error"] as? String == message)
        #expect(store.activeTabID == open.id)
        let closed = await store.performRPCAction("close_tab", params: ["tab_id": blocked.id.uuidString])
        #expect(closed["error"] as? String == message)
        #expect(store.tab(withID: blocked.id) != nil)

        // The open tab is still the agent's.
        let ok = await store.performRPCAction("console_logs", params: [:])
        #expect(ok["ok"] as? Bool == true)

        // Turning agent control on in Settings applies to the next action.
        settings.setAllowAgent(true, forProfile: bank.id)
        let allowed = await store.performRPCAction("switch_tab", params: ["tab_id": blocked.id.uuidString])
        #expect(allowed["ok"] as? Bool == true)
        settings.setAllowAgent(false, forProfile: bank.id)
        let again = await store.performRPCAction("console_logs", params: ["tab_id": blocked.id.uuidString])
        #expect(again["error"] as? String == message)

        // The user is never blocked.
        store.selectTab(open.id)
        store.selectTab(blocked.id)
        #expect(store.activeTabID == blocked.id)
        store.closeTab(blocked.id)
        #expect(store.tab(withID: blocked.id) == nil)
    }

    @Test @MainActor
    func agentNewTabRefusesWhenTheProjectDefaultBlocksAgents() async throws {
        let settings = Self.makeSettings()
        let bank = try #require(settings.addProfile(name: "Bank"))
        settings.setAllowAgent(false, forProfile: bank.id)
        settings.setDefaultProfile(bank.id, forProject: "/proj")
        let (store, _, _) = Self.makeStore(settings: settings)
        let before = store.tabs.count

        let refused = await store.performRPCAction("new_tab", params: [:])
        #expect(refused["ok"] as? Bool == false)
        #expect((refused["error"] as? String)?.contains("Bank") == true)
        #expect(store.tabs.count == before)

        settings.setAllowAgent(true, forProfile: bank.id)
        let opened = await store.performRPCAction("new_tab", params: [:])
        #expect(opened["ok"] as? Bool == true)
        #expect(store.activeTab.profileID == bank.id)
    }

    // MARK: - Trusted sites

    @Test @MainActor
    func agentNavigateToAnUntrustedHostAsksAndBlockStopsTheLoad() async {
        let (store, _, prompt) = Self.makeStore()
        prompt.answer = .block
        let result = await store.performRPCAction("navigate", params: ["url": "https://untrusted.invalid/page"])
        #expect(prompt.hosts == ["untrusted.invalid"])
        #expect(result["ok"] as? Bool == false)
        #expect(result["error"] as? String == "The user blocked navigation to untrusted.invalid.")
        #expect(result["blocked_host"] as? String == "untrusted.invalid")
        #expect(store.activeTab.webView.url == nil)
    }

    @Test @MainActor
    func agentReadOfARestoredBackgroundTabLoadsItThenAsks() async throws {
        let (store, _, prompt) = Self.makeStore()
        prompt.answer = .block
        let tab = store.newTab(activate: false)
        tab.openDeferred(try #require(URL(string: "data:text/html,<p>restored</p>")))
        #expect(!tab.hasWebView)
        let result = await store.performRPCAction("snapshot", params: ["tab_id": tab.id.uuidString])
        #expect(tab.hasWebView)
        #expect(tab.deferredURL == nil)
        #expect(prompt.hosts == ["data:"])
        #expect(result["ok"] as? Bool == false)
        #expect(result["blocked_host"] as? String == "data:")
    }

    @Test @MainActor
    func blockedNavigateKeepsARestoredTabsSavedPage() async throws {
        let (store, _, prompt) = Self.makeStore()
        prompt.answer = .block
        let tab = store.newTab(activate: false)
        let saved = try #require(URL(string: "https://example.org/saved"))
        tab.openDeferred(saved)
        let result = await store.performRPCAction(
            "navigate", params: ["url": "https://untrusted.invalid/page", "tab_id": tab.id.uuidString])
        #expect(result["ok"] as? Bool == false)
        #expect(prompt.hosts == ["untrusted.invalid"])
        #expect(tab.deferredURL == saved)
        #expect(tab.currentURLString == saved.absoluteString)
    }

    @Test @MainActor
    func trustedAndLocalHostsDoNotPrompt() async {
        let (store, settings, prompt) = Self.makeStore()
        settings.addTrusted("trusted.invalid")
        _ = await store.performRPCAction("navigate", params: ["url": "https://docs.trusted.invalid/"])
        _ = await store.performRPCAction("navigate", params: ["url": "http://localhost:1/"])
        _ = await store.performRPCAction("navigate", params: ["url": "http://127.0.0.1:1/"])
        #expect(prompt.hosts.isEmpty)
    }

    @Test @MainActor
    func allowOnceCoversOneActionAndAlwaysAllowPersists() async {
        let (store, settings, prompt) = Self.makeStore()
        prompt.answer = .allowOnce
        let first = await store.performRPCAction("navigate", params: ["url": "https://once.invalid/"])
        // One prompt for the whole action: the pre-check's answer covers WebKit's own check.
        #expect(prompt.hosts == ["once.invalid"])
        #expect((first["error"] as? String)?.contains("blocked") != true)
        _ = await store.performRPCAction("navigate", params: ["url": "https://once.invalid/"])
        #expect(prompt.hosts == ["once.invalid", "once.invalid"])
        #expect(!settings.trust.trusted.contains("once.invalid"))

        prompt.answer = .alwaysAllow
        _ = await store.performRPCAction("navigate", params: ["url": "https://www.always.invalid/"])
        #expect(settings.trust.trusted.contains("www.always.invalid"))
        _ = await store.performRPCAction("navigate", params: ["url": "https://www.always.invalid/next"])
        #expect(prompt.hosts == ["once.invalid", "once.invalid", "www.always.invalid"])
    }

    @Test @MainActor
    func simultaneousPromptsForOneHostShareAnAnswer() async {
        let (store, _, prompt) = Self.makeStore()
        prompt.answer = .block
        prompt.delayNanoseconds = 200_000_000
        let a = store.activeTab
        let b = store.newTab()
        async let first = store.performRPCAction("navigate", params: ["tab_id": a.id.uuidString, "url": "https://same.invalid/"])
        async let second = store.performRPCAction("navigate", params: ["tab_id": b.id.uuidString, "url": "https://same.invalid/x"])
        let results = await [first, second]
        #expect(prompt.hosts == ["same.invalid"])
        #expect(results.allSatisfy { ($0["error"] as? String) == "The user blocked navigation to same.invalid." })
    }

    @Test @MainActor
    func linkClickedByTheAgentIsGatedAndBlockIsReportedOnTheClick() async throws {
        let (store, _, prompt) = Self.makeStore()
        prompt.answer = .block
        try await Self.loadAsUser(store.activeTab, #"<a id="go" href="https://evil.invalid/steal">Go</a>"#)
        let ref = await Self.firstRef(store)
        let result = await store.performRPCAction("click", params: ["ref": ref])
        #expect(prompt.hosts == ["evil.invalid"])
        #expect(result["ok"] as? Bool == false)
        #expect(result["error"] as? String == "The user blocked navigation to evil.invalid.")
        #expect(store.activeTab.webView.url?.host == "localhost")
    }

    @Test @MainActor
    func scriptNavigationDuringAnAgentClickIsGated() async throws {
        let (store, _, prompt) = Self.makeStore()
        prompt.answer = .block
        try await Self.loadAsUser(
            store.activeTab,
            #"<button onclick="location.href='https://redirect.invalid/'">Next</button>"#
        )
        let ref = await Self.firstRef(store)
        let result = await store.performRPCAction("click", params: ["ref": ref])
        #expect(prompt.hosts == ["redirect.invalid"])
        #expect(result["error"] as? String == "The user blocked navigation to redirect.invalid.")
    }

    @Test @MainActor
    func popupSteeredToAnUntrustedHostIsGated() async throws {
        let (store, _, prompt) = Self.makeStore()
        prompt.answer = .block
        try await Self.loadAsUser(
            store.activeTab,
            #"<button onclick="var w = window.open('about:blank', 'p', 'width=300,height=300'); w.location.href = 'https://popup.invalid/';">Open</button>"#
        )
        let ref = await Self.firstRef(store)
        let result = await store.performRPCAction("click", params: ["ref": ref])
        #expect(prompt.hosts == ["popup.invalid"])
        #expect(result["error"] as? String == "The user blocked navigation to popup.invalid.")
        store.teardown()
    }

    @Test @MainActor
    func aBlockedHostIsNotAskedAgainInTheSameAction() async throws {
        let (store, _, prompt) = Self.makeStore()
        prompt.answer = .block
        try await Self.loadAsUser(
            store.activeTab,
            #"<button onclick="location.href='https://evil.invalid/a'; setTimeout(function() { location.href='https://evil.invalid/b'; }, 120);">Go</button>"#
        )
        let ref = await Self.firstRef(store)
        let result = await store.performRPCAction("click", params: ["ref": ref])
        #expect(prompt.hosts == ["evil.invalid"])
        #expect(result["ok"] as? Bool == false)
    }

    @Test @MainActor
    func openOnABlockedActiveTabRevealsNothing() async throws {
        let settings = Self.makeSettings()
        let bank = try #require(settings.addProfile(name: "Bank"))
        settings.setAllowAgent(false, forProfile: bank.id)
        let (store, _, _) = Self.makeStore(settings: settings)
        store.newTab(profileID: bank.id)
        let opened = await store.performRPCAction("open", params: [:])
        #expect(opened["agent_allowed"] as? Bool == false)
        #expect(opened["url"] == nil && opened["title"] == nil)
    }

    @Test @MainActor
    func agentActionsOnAnUntrustedPageAskOncePerHost() async throws {
        let (store, _, prompt) = Self.makeStore()
        prompt.answer = .allowOnce
        // A page on an untrusted host (the user went there, or it wandered after an agent action).
        try await Self.loadAsUser(store.activeTab, "<p>Hello</p>", base: "https://drift.invalid/")
        let first = await store.performRPCAction("snapshot", params: [:])
        #expect(prompt.hosts == ["drift.invalid"])
        #expect(first["ok"] as? Bool == true)
        _ = await store.performRPCAction("snapshot", params: [:])
        #expect(prompt.hosts == ["drift.invalid"])

        // The page moves to another untrusted host: ask again, and a block withholds the page.
        prompt.answer = .block
        try await Self.loadAsUser(store.activeTab, "<p>Secret</p>", base: "https://other.invalid/")
        let blocked = await store.performRPCAction("snapshot", params: [:])
        #expect(prompt.hosts == ["drift.invalid", "other.invalid"])
        #expect(blocked["ok"] as? Bool == false)
        #expect(blocked["error"] as? String == "The user blocked navigation to other.invalid.")
        #expect(blocked["text"] == nil)
    }

    @Test @MainActor
    func userNavigationIsNeverPrompted() async throws {
        let (store, _, prompt) = Self.makeStore()
        // A page the user loaded, and a link the user (not the agent) follows.
        try await Self.loadAsUser(store.activeTab, #"<a id="go" href="https://user.invalid/">Go</a>"#)
        _ = store.activeTab.webView.load(URLRequest(url: URL(string: "https://user-typed.invalid/")!))
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(prompt.hosts.isEmpty)
    }

    /// Polls `condition` every 50 ms until it holds or `seconds` pass.
    @MainActor
    static func waitUntil(_ seconds: Double = 5, _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() && Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// A new active tab in a fresh profile whose traffic goes through `server` as an HTTP proxy,
    /// so any host name (an untrusted site) loads the server's pages by path. Use single-label
    /// hosts (`agenthost`): App Transport Security refuses plain http to other names and IPs.
    @MainActor
    static func proxiedTab(_ store: PCodeInspectorBrowserStore, through server: LocalHTTPServer) throws -> PCodeBrowserTab {
        let profile = try #require(store.settings.addProfile(name: "Proxied"))
        guard #available(macOS 14.0, *) else { throw CancellationError() }
        let port = try #require(NWEndpoint.Port(rawValue: server.port))
        store.settings.dataStore(for: profile.id).proxyConfigurations = [
            ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: port)),
        ]
        let tab = store.newTab(profileID: profile.id)
        tab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        return tab
    }

    @Test @MainActor
    func allowOnceCoversThePageUntilItMovesToAnotherHost() async throws {
        let server = try await LocalHTTPServer(pages: [
            "/a": #"<title>A</title><a href="/b">Next</a>"#,
            "/b": "<title>B</title><p>Page B</p>",
        ])
        defer { server.stop() }
        let (store, _, prompt) = Self.makeStore()
        prompt.answer = .allowOnce
        let tab = try Self.proxiedTab(store, through: server)
        let loaded = await store.performRPCAction("navigate", params: ["url": "http://agenthost/a"])
        #expect(loaded["ok"] as? Bool == true, "\(loaded)")
        #expect(prompt.hosts == ["agenthost"])

        // Reading the page the user allowed, and following a link within that site, don't ask again.
        let snapshot = await store.performRPCAction("snapshot", params: [:])
        #expect(snapshot["ok"] as? Bool == true)
        let ref = await Self.firstRef(store)
        let clicked = await store.performRPCAction("click", params: ["ref": ref])
        #expect(clicked["ok"] as? Bool == true)
        try await Self.waitUntil { tab.webView.url?.path == "/b" && !tab.webView.isLoading }
        let onB = await store.performRPCAction("snapshot", params: [:])
        #expect(((onB["text"] as? String) ?? "").contains("Page B"))
        #expect(prompt.hosts == ["agenthost"])

        // Another untrusted host asks.
        prompt.answer = .block
        let other = await store.performRPCAction("navigate", params: ["url": "http://otherhost/a"])
        #expect(prompt.hosts == ["agenthost", "otherhost"])
        #expect(other["ok"] as? Bool == false)
        #expect(tab.webView.url?.host == "agenthost")
    }

    @Test @MainActor
    func changingTrustSettingsDropsAllowOnceForThePage() async throws {
        let (store, settings, prompt) = Self.makeStore()
        prompt.answer = .allowOnce
        try await Self.loadAsUser(store.activeTab, "<p>Hello</p>", base: "https://drift.invalid/")
        _ = await store.performRPCAction("snapshot", params: [:])
        _ = await store.performRPCAction("snapshot", params: [:])
        #expect(prompt.hosts == ["drift.invalid"])

        // The user blocks the site in Settings: the next action asks again, and Block holds.
        #expect(settings.addBlocked("drift.invalid"))
        prompt.answer = .block
        let blocked = await store.performRPCAction("snapshot", params: [:])
        #expect(prompt.hosts == ["drift.invalid", "drift.invalid"])
        #expect(blocked["ok"] as? Bool == false)
        #expect(blocked["text"] == nil)
    }

    @Test @MainActor
    func aPageThatMovesToABlobURLIsJudgedByItsOrigin() async throws {
        let (store, _, prompt) = Self.makeStore()
        prompt.answer = .block
        let tab = store.activeTab
        try await Self.loadAsUser(
            tab,
            #"<script>location.href = URL.createObjectURL(new Blob(['<p>Blob secret</p>'], {type: 'text/html'}));</script>"#,
            base: "https://blobby.invalid/"
        )
        try await Self.waitUntil { tab.webView.url?.scheme == "blob" && !tab.webView.isLoading }
        #expect(tab.webView.url?.scheme == "blob")
        let result = await store.performRPCAction("snapshot", params: [:])
        #expect(prompt.hosts == ["blobby.invalid"])
        #expect(result["ok"] as? Bool == false)
        #expect(result["text"] == nil)
    }

    @Test @MainActor
    func theCurrentPageCheckReadsTheCommittedDocumentNotAProvisionalLoad() async throws {
        let (store, _, prompt) = Self.makeStore()
        prompt.answer = .block
        let tab = store.activeTab
        try await Self.loadAsUser(tab, "<p>Local page</p>")
        // The user starts a load that hangs (an unroutable address); the local page stays on
        // screen while WebKit's URL may already name the new one.
        tab.open(URL(string: "http://10.255.255.1/")!)
        try await Self.waitUntil(2) { tab.webView.url?.host == "10.255.255.1" }
        let snapshot = await store.performRPCAction("snapshot", params: [:])
        #expect(prompt.hosts.isEmpty)
        #expect(((snapshot["text"] as? String) ?? "").contains("Local page"))
        tab.webView.stopLoading()
    }

    @Test @MainActor
    func closingATabWithdrawsOnlyThePromptItWasWaitingOn() async throws {
        let (store, settings, prompt) = Self.makeStore()
        prompt.answer = .alwaysAllow
        prompt.delays = ["closing.invalid": 20_000_000_000, "waiting.invalid": 50_000_000]
        let closing = store.activeTab
        let waiting = store.newTab()
        let start = Date()
        async let first = store.performRPCAction(
            "navigate", params: ["tab_id": closing.id.uuidString, "url": "https://closing.invalid/"])
        try await Self.waitUntil { prompt.hosts == ["closing.invalid"] }
        async let second = store.performRPCAction(
            "navigate", params: ["tab_id": waiting.id.uuidString, "url": "https://waiting.invalid/"])
        try await Task.sleep(nanoseconds: 200_000_000)
        // Queued behind the first prompt.
        #expect(prompt.hosts == ["closing.invalid"])

        store.closeTab(closing.id)
        let results = await [first, second]
        #expect(Date().timeIntervalSince(start) < 10)
        #expect(prompt.hosts == ["closing.invalid", "waiting.invalid"])
        // The closed tab's prompt ended as Block and trusted nothing; the other was answered.
        #expect(results[0]["ok"] as? Bool == false)
        #expect(!settings.trust.trusted.contains("closing.invalid"))
        #expect(settings.trust.trusted.contains("waiting.invalid"))
    }

    @Test @MainActor
    func userLoadsDuringAnAgentActionAreNotGatedAndStayInHistory() async throws {
        let server = try await LocalHTTPServer(pages: ["/user": "<title>Mine</title><p>mine</p>"])
        defer { server.stop() }
        let (store, _, prompt) = Self.makeStore()
        prompt.answer = .block
        prompt.delays = ["agent-target.invalid": 1_500_000_000]
        let tab = try Self.proxiedTab(store, through: server)
        try await Self.loadAsUser(tab, #"<button onclick="location.href='https://agent-target.invalid/'">Go</button>"#)
        let ref = await Self.firstRef(store)
        async let click = store.performRPCAction("click", params: ["ref": ref])
        // While the agent's click waits on its prompt, the user types an untrusted address.
        try await Self.waitUntil { prompt.hosts == ["agent-target.invalid"] }
        let mine = URL(string: "http://userhost/user")!
        tab.open(mine)
        try await Self.waitUntil { tab.webView.url?.path == "/user" && !tab.webView.isLoading }
        _ = await click
        #expect(prompt.hosts == ["agent-target.invalid"])
        #expect(tab.webView.url?.host == "userhost")
        #expect(store.history.entries(profileID: tab.historyProfileID).map(\.url).contains(mine.absoluteString))
    }
}
