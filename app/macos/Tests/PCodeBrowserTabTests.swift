import AppKit
import Foundation
import Network
import Testing
import WebKit
@testable import Ghostty

// Opt in with scripts/login_benchmark.py. This suite is outside the normal app-test list.
struct PCodeLoginBenchmark {
    private final class Offline: NSObject, WKNavigationDelegate {
        func webView(
            _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction
        ) async -> WKNavigationActionPolicy {
            .cancel
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PCODE_LOGIN_BENCHMARK"] != nil))
    @MainActor
    func classify() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["PCODE_LOGIN_BENCHMARK"])
        let directory = URL(fileURLWithPath: path)
        let data = try Data(contentsOf: directory.appendingPathComponent("forms.json"))
        let forms = try JSONDecoder().decode([String].self, from: data)
        #expect(forms.count == 457)

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 1200, height: 900), configuration: config)
        let offline = Offline()
        view.navigationDelegate = offline
        defer { withExtendedLifetime(offline) {} }
        let world = WKContentWorld.world(name: "login-benchmark")
        // Expose only the classifier from the production closure, not a copy of its logic.
        let bridge = PCodeInspectorBrowserStore.agentBridgeJS.replacingOccurrences(
            of: "function findLoginFields() {",
            with: "window.classify = findLoginFields; function findLoginFields() {"
        )
        // Stay on the initial blank document. The runner emits only escaped, inert form
        // structure, passed as data, never as JavaScript. No navigation or fill actions.
        _ = try await view.callAsyncJavaScript("""
            const policy = document.createElement('meta');
            policy.httpEquiv = 'Content-Security-Policy';
            policy.content = "default-src 'none'; form-action 'none'; base-uri 'none'";
            document.head.append(policy);
            \(bridge)
            """, contentWorld: world)
        let result = try await view.callAsyncJavaScript("""
            return JSON.stringify(forms.map(html => {
                document.body.innerHTML = html;
                const fields = window.classify();
                const inputs = Array.from(document.querySelectorAll('input'));
                return {
                    username: inputs.indexOf(fields.username),
                    password: inputs.indexOf(fields.password),
                    passwordCount: inputs.filter(input => input.type === 'password').length,
                    labels: inputs.map(input => input.getAttribute('data-manual-scoring') || '-')
                };
            }));
            """, arguments: ["forms": forms], contentWorld: world)
        let json = try #require(result as? String)
        try Data(json.utf8).write(to: directory.appendingPathComponent("scores.json"))
    }
}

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
    func untitledDocumentTabsShowTheFileNameAndBlankTabsCannotReload() {
        #expect(PCodeBrowserTab.documentFileName(
            "https://www.w3.org/WAI/ER/tests/xhtml/testfiles/resources/pdf/dummy.pdf") == "dummy.pdf")
        #expect(PCodeBrowserTab.documentFileName(
            "https://example.com/files/My%20Report.pdf?dl=1#page=2") == "My Report.pdf")
        #expect(PCodeBrowserTab.documentFileName("file:///tmp/Notes.TXT") == "Notes.TXT")
        for noFile in ["", "about:blank", "https://example.com", "https://example.com/",
                       "https://example.com/docs/", "https://example.com/docs",
                       "https://example.com/index.html", "https://example.com/app.php?id=1",
                       "https://nextjs.org/next.js", "https://example.com/logo.png"] {
            #expect(PCodeBrowserTab.documentFileName(noFile) == nil, "\(noFile)")
        }

        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }
        #expect(tab.displayTitle == "New Tab")
        #expect(!tab.canReloadOrStop)
        tab.addressBarText = "example.com"
        #expect(!tab.canReloadOrStop, "typing an address doesn't give Reload a page")
        tab.currentURLString = "https://www.w3.org/a/dummy.pdf"
        #expect(tab.canReloadOrStop)
        #expect(tab.displayTitle == "dummy.pdf")
        tab.pageTitle = "Dummy PDF"
        #expect(tab.displayTitle == "Dummy PDF")
        tab.currentURLString = "https://example.org/three"
        tab.pageTitle = ""
        #expect(tab.displayTitle == "example.org")
    }

    @Test @MainActor
    func pageDialogShowsAsSheetAndDismissingAnswersIt() async throws {
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = tab.webView
        PCodeTestDisplay.show(window)
        tab.webView.loadHTMLString("<p>hi</p>", baseURL: nil)
        for _ in 0..<100 where tab.webView.isLoading || tab.webView.url == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        let webView = tab.webView
        let answer = Task { @MainActor in
            try await webView.callAsyncJavaScript("return confirm('Delete?')", contentWorld: .page) as? Bool
        }
        for _ in 0..<100 where tab.openDialogCount == 0 {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(tab.openDialogCount == 1)
        #expect(window.attachedSheet != nil)

        // What an agent action does first: the blocked page gets its default answer.
        tab.dismissPageDialogsForAgent()
        #expect(try await answer.value == false)
        #expect(tab.openDialogCount == 0)
        #expect(window.attachedSheet == nil)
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
    func aClosedTabNeverRebuildsItsWebView() {
        let store = Self.makeStore()
        let tab = store.newTab()
        _ = tab.webView
        store.closeTab(tab.id)
        #expect(!tab.hasWebView)
        // The chrome's controls do nothing on a closed tab (its profile's data may be gone).
        tab.open(URL(string: "https://example.com/")!)
        #expect(tab.loadAddressBar("example.com") == nil)
        tab.goBack()
        tab.goForward()
        tab.reloadOrStop()
        #expect(!tab.hasWebView)
        // A stray read gets a throwaway web view, never one on the profile's data store.
        #expect(!tab.webView.configuration.websiteDataStore.isPersistent)
        #expect(!tab.hasWebView)
    }

    @Test @MainActor
    func tabListingsShowURLsWithoutSecrets() {
        typealias Store = PCodeInspectorBrowserStore
        #expect(Store.agentFacingURL("https://user:pw@example.com/cb?code=abc&page=2#access_token=x")
            == "https://example.com/cb?page=2")
        #expect(Store.agentFacingURL("file:///Users/me/a.html#frag") == "file:///Users/me/a.html")
        #expect(Store.agentFacingURL("") == "")
    }

    @Test @MainActor
    func signInPagesPauseOncePerProfile() async throws {
        let server = try await LocalHTTPServer(pages: [
            "/login": #"<title>Sign in</title><form><input name="username"><input type="password" name="password"></form>"#,
        ])
        defer { server.stop() }
        let store = Self.makeStore()
        let work = try #require(store.settings.addProfile(name: "Work")).id
        let login = "http://localhost:\(server.port)/login"

        // Navigates `tab` to the sign-in page, resuming the pause if one comes.
        func visit(_ tab: PCodeBrowserTab) async -> [String: Any] {
            tab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
            let resumer = Task { @MainActor in
                for _ in 0..<200 {
                    if store.isWaitingForHuman {
                        store.resumeAgent()
                        return
                    }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
            }
            defer { resumer.cancel() }
            return await store.performRPCAction("navigate", params: ["tab_id": tab.id.uuidString, "url": login])
        }

        let personal = store.activeTab
        let first = await visit(personal)
        #expect((first["auth_wall"] as? [String: Any])?["status"] as? String == "resumed")
        let again = await visit(personal)
        #expect(again["auth_wall"] == nil)
        // The same page in another profile (another account) pauses again.
        let other = await visit(store.newTab(profileID: work))
        #expect((other["auth_wall"] as? [String: Any])?["status"] as? String == "resumed")

        typealias Store = PCodeInspectorBrowserStore
        let url = URL(string: login)!
        #expect(Store.authWallKey(for: url, profileID: work) != Store.authWallKey(for: url, profileID: personal.historyProfileID))
        #expect(Store.fillMemoryKey(host: "example.com", profileID: work)
            != Store.fillMemoryKey(host: "example.com", profileID: personal.historyProfileID))
    }


    @Test @MainActor
    func agentResultsNameTheirTabAndAClosedTabSaysSo() async throws {
        let store = Self.makeStore()
        let docs = store.activeTab
        try await load(docs, "<h1>Docs page</h1>")

        // Every page action names the tab it ran on, so the agent can stay there.
        let snapshot = await store.performRPCAction("snapshot", params: [:])
        #expect(snapshot["tab_id"] as? String == docs.id.uuidString)
        let logs = await store.performRPCAction("console_logs", params: ["tab_id": docs.id.uuidString])
        #expect(logs["tab_id"] as? String == docs.id.uuidString)
        let failedClick = await store.performRPCAction("click", params: ["ref": "@e999"])
        #expect(failedClick["tab_id"] as? String == docs.id.uuidString)
        let blank = await store.performRPCAction("new_tab", params: [:])
        #expect(blank["tab_id"] as? String == store.activeTab.id.uuidString)
        let switched = await store.performRPCAction("switch_tab", params: ["tab_id": docs.id.uuidString])
        #expect(switched["tab_id"] as? String == docs.id.uuidString)

        // The agent's tab closes (say, the user closed it): its next action says so.
        store.closeTab(docs.id)
        let after = await store.performRPCAction("click", params: ["tab_id": docs.id.uuidString, "ref": "@e1"])
        #expect(after["ok"] as? Bool == false)
        #expect(after["tab_closed"] as? Bool == true)
        #expect(after["error"] as? String == "Browser tab \(docs.id.uuidString) was closed.")
        // An id that never was a tab here is a plain miss.
        let unknown = await store.performRPCAction("click", params: ["tab_id": UUID().uuidString, "ref": "@e1"])
        #expect(unknown["tab_closed"] == nil)
    }

    @Test @MainActor
    func pauseGateHoldsOnlyPausedTabAndAllowsNewTab() async {
        let store = Self.makeStore()
        let paused = store.activeTab
        store.takeControl()
        // Tab-management actions like new_tab are not blocked by another tab's pause.
        let created = await store.performRPCAction("new_tab", params: [:])
        #expect(created["ok"] as? Bool == true)
        #expect(store.tabs.count == 2)
        // Actions targeting the paused tab still wait until it is resumed.
        let task = Task { @MainActor in
            await store.performRPCAction("console_logs", params: ["tab_id": paused.id.uuidString])
        }
        await Task.yield()
        store.resumeAgent(tabID: paused.id)
        let result = await task.value
        #expect(result["ok"] as? Bool == true)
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

    // MARK: - Embedded-frame fill

    @Test
    func frameSelectorPrefersMainFrameThenLargestVisibleFrame() {
        typealias C = PCodeLoginFrameSelector.Candidate
        let main = C(isMainFrame: true, hasFillableFields: true, isVisible: false, width: 0, height: 0)
        let emptyMain = C(isMainFrame: true, hasFillableFields: false, isVisible: true, width: 800, height: 600)
        let small = C(isMainFrame: false, hasFillableFields: true, isVisible: true, width: 300, height: 200)
        let large = C(isMainFrame: false, hasFillableFields: true, isVisible: true, width: 500, height: 400)
        let hidden = C(isMainFrame: false, hasFillableFields: true, isVisible: false, width: 900, height: 900)
        let tiny = C(isMainFrame: false, hasFillableFields: true, isVisible: true, width: 1, height: 1)
        let narrow = C(isMainFrame: false, hasFillableFields: true, isVisible: true, width: 199, height: 900)
        let noForm = C(isMainFrame: false, hasFillableFields: false, isVisible: true, width: 900, height: 900)

        #expect(PCodeLoginFrameSelector.pick([small, main, large]) == 1)
        #expect(PCodeLoginFrameSelector.pick([emptyMain, small, large]) == 2)
        #expect(PCodeLoginFrameSelector.pick([emptyMain, large, small]) == 1)
        #expect(PCodeLoginFrameSelector.pick([emptyMain, hidden, tiny, narrow, noForm]) == nil)
        #expect(PCodeLoginFrameSelector.pick([hidden, small]) == 1)
        #expect(PCodeLoginFrameSelector.pick([]) == nil)
    }

    @Test
    func frameOriginStringMatchesLocationOrigin() {
        #expect(PCodeBrowserTab.originString(scheme: "https", host: "Auth.Example.com", port: 0) == "https://auth.example.com")
        #expect(PCodeBrowserTab.originString(scheme: "https", host: "auth.example.com", port: 443) == "https://auth.example.com")
        #expect(PCodeBrowserTab.originString(scheme: "http", host: "127.0.0.1", port: 8080) == "http://127.0.0.1:8080")
        #expect(PCodeBrowserTab.originString(scheme: "http", host: "::1", port: 3000) == "http://[::1]:3000")
        #expect(PCodeBrowserTab.originString(scheme: "file", host: "", port: 0) == nil)
        #expect(PCodeBrowserTab.originString(scheme: "https", host: "", port: 0) == nil)
        #expect(PCodeBrowserTab.isFrameToken(String(repeating: "a1", count: 16)))
        #expect(!PCodeBrowserTab.isFrameToken(""))
        #expect(!PCodeBrowserTab.isFrameToken(String(repeating: "A1", count: 16)))
    }

    private static let loginFrameHTML = """
    <form><input id="user" autocomplete="username"><input id="pass" type="password" autocomplete="current-password"></form>
    """

    /// A top page on `localhost:PORT` embedding a login form from `127.0.0.1:PORT` (another origin).
    @MainActor
    private func loadEmbeddedLogin(
        topHeaders: String = "",
        pages: [String: String] = [:],
        topHTML: ((UInt16) -> String)? = nil
    ) async throws -> (store: PCodeInspectorBrowserStore, server: LocalHTTPServer, window: NSWindow) {
        let server = try await LocalHTTPServer(pages: pages.merging(["/frame": Self.loginFrameHTML]) { kept, _ in kept })
        let port = server.port
        server.setPage("/top", topHTML?(port) ?? """
        <h1>Shop</h1>
        <iframe id="login" src="http://127.0.0.1:\(port)/frame" style="width:420px;height:300px;border:0"></iframe>
        """, headers: topHeaders)
        let store = Self.makeStore()
        store.installedCredentialProviders = [.onePassword]
        store.settings.setCLIFillEnabled(true)
        let tab = store.activeTab
        // Frame visibility uses IntersectionObserver, which needs the view in a window.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = tab.webView
        PCodeTestDisplay.show(window)
        tab.webView.load(URLRequest(url: URL(string: "http://localhost:\(port)/top")!))
        for _ in 0..<100 {
            try await Task.sleep(nanoseconds: 50_000_000)
            if !tab.webView.isLoading, tab.webView.url != nil { break }
        }
        return (store, server, window)
    }

    /// Waits for the subframe bridge to register and describe a login form.
    @MainActor
    private func waitForLoginFrame(_ tab: PCodeBrowserTab, host: String) async throws -> PCodeBrowserTab.EmbeddedLoginFrame? {
        for _ in 0..<60 {
            if let frame = await tab.describeEmbeddedLoginFrames().first(where: { $0.host == host && $0.shape.password }) {
                return frame
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        return nil
    }

    @MainActor
    private func frameValue(_ tab: PCodeBrowserTab, _ frame: PCodeBrowserTab.EmbeddedLoginFrame, _ id: String) async throws -> String {
        let raw = try await tab.webView.callAsyncJavaScript(
            "return document.getElementById(id).value;",
            arguments: ["id": id],
            in: frame.frameInfo,
            contentWorld: .page
        )
        return (raw as? String) ?? ""
    }

    private static func item(_ urls: [String], id: String = "i1") -> PCodeCredentialItem {
        PCodeCredentialItem(provider: .onePassword, itemID: id, title: "Login", username: "octocat", urls: urls)
    }

    @Test @MainActor
    func embeddedLoginStopsIfUsernameHandlerChangesRoute() async throws {
        let html = """
        <form><input id="user" autocomplete="username"><input id="pass" type="password"></form>
        <script>document.getElementById('user').oninput = () => history.pushState({}, '', '/different');</script>
        """
        let (store, server, window) = try await loadEmbeddedLogin(pages: ["/frame": html])
        defer { window.close(); server.stop(); store.teardown() }
        let tab = store.activeTab
        let frame = try #require(try await waitForLoginFrame(tab, host: "127.0.0.1"))
        let result = await tab.injectCredentials(into: frame, secret: .init(username: "fixture", password: "dummy", totp: ""))
        #expect(result["ok"] as? Bool == false)
        #expect(try await frameValue(tab, frame, "user") == "fixture")
        #expect(try await frameValue(tab, frame, "pass") == "")
    }

    @Test @MainActor
    func embeddedLoginFrameIsDetectedFilledAndRedacted() async throws {
        let (store, server, window) = try await loadEmbeddedLogin()
        defer { window.close(); server.stop() }
        let tab = store.activeTab
        let port = server.port

        let detected = try await waitForLoginFrame(tab, host: "127.0.0.1")
        #expect(detected?.origin == "http://127.0.0.1:\(port)")
        #expect(detected?.isVisible == true)

        // The main frame has no form, so Fill targets the frame, named by the frame's host.
        let found = await store.findFillTarget(in: tab)
        let target = try #require(found.target)
        #expect(target.frame != nil)
        #expect(target.url.absoluteString == "http://127.0.0.1:\(port)/")
        #expect(target.isCrossSite)
        #expect(target.label == "127.0.0.1 (embedded in localhost)")

        var fetchedFor: URL?
        store.fetchSecret = { _, url, _ in
            fetchedFor = url
            return PCodeCredentialSecret(username: "octocat", password: "hunter2-frame", totp: "")
        }
        // Confirmed, as a picker click would (the frame is from another site than the top page).
        await store.fill(
            Self.item(["http://127.0.0.1:\(port)"]),
            target: target,
            in: tab,
            generation: store.currentFillGeneration,
            confirmed: true
        )
        #expect(fetchedFor?.absoluteString == "http://127.0.0.1:\(port)/")
        #expect(store.fillStatus?.contains("for 127.0.0.1 (embedded in localhost)") == true)
        let frame = try #require(target.frame)
        #expect(try await frameValue(tab, frame, "user") == "octocat")
        #expect(try await frameValue(tab, frame, "pass") == "hunter2-frame")

        // Both filled fields are tainted inside the frame (the username only through tainting).
        let masked = await tab.evalBridge(
            "window.__pcodeBrowser.maskTargets().map(function(el) { return el.id; })",
            arguments: [:],
            in: frame.frameInfo
        )
        let maskedIDs = (masked["value"] as? [String]) ?? []
        #expect(maskedIDs.contains("user"))
        #expect(maskedIDs.contains("pass"))

        // The snapshot merges the cross-origin frame in, with the filled fields redacted.
        let snapshot = await store.performRPCAction("snapshot", params: [:])
        let snapshotText = ((snapshot["elements"] as? String) ?? "") + ((snapshot["text"] as? String) ?? "")
        #expect(snapshotText.contains("Shop"))
        #expect(snapshotText.contains("[frame f") && snapshotText.contains("value=[REDACTED]"), "\(snapshotText)")
        #expect(!snapshotText.contains("octocat"))
        #expect(!snapshotText.contains("hunter2-frame"))

        // Screenshots still mask the cross-origin frame as a whole.
        _ = await tab.evalBridge("window.__pcodeBrowser.setSensitiveMask(true)", arguments: [:])
        let filter = try await tab.webView.callAsyncJavaScript(
            "return document.getElementById('login').style.getPropertyValue('filter');",
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        _ = await tab.evalBridge("window.__pcodeBrowser.setSensitiveMask(false)", arguments: [:])
        #expect((filter as? String)?.contains("blur") == true)
    }

    @Test @MainActor
    func valuesFilledIntoSameOriginShadowFrameAreRedactedFromTopSnapshot() async throws {
        let (store, server, window) = try await loadEmbeddedLogin(topHTML: { port in
            """
            <h1>Shop</h1>
            <div id="host"></div>
            <div id="copy"></div>
            <script>
            var root = document.getElementById('host').attachShadow({mode: 'open'});
            root.innerHTML = '<iframe src="http://localhost:\(port)/frame" style="width:420px;height:300px;border:0"></iframe>';
            </script>
            """
        })
        defer { window.close(); server.stop() }
        let tab = store.activeTab
        let port = server.port
        let frame = try #require(try await waitForLoginFrame(tab, host: "localhost"))

        // The bridge reports the frame's origin, never its full URL.
        let raw = await tab.evalBridge("await window.__pcodeBrowser.describeFrame()", arguments: [:], in: frame.frameInfo)
        let described = (raw["value"] as? [String: Any]) ?? raw
        #expect(described["ok"] as? Bool == true)
        #expect(described["origin"] as? String == "http://localhost:\(port)")
        #expect(described["href"] == nil)

        store.fetchSecret = { _, _, _ in PCodeCredentialSecret(username: "octocat", password: "hunter2-shadow", totp: "") }
        let target = try #require(await store.findFillTarget(in: tab).target)
        await store.fill(Self.item(["http://localhost:\(port)"]), target: target, in: tab, generation: store.currentFillGeneration)
        #expect(try await frameValue(tab, frame, "pass") == "hunter2-shadow")

        // The page copies the filled password out of its same-origin frame into the top document.
        _ = try await tab.webView.callAsyncJavaScript(
            """
            var f = document.getElementById('host').shadowRoot.querySelector('iframe');
            document.getElementById('copy').textContent = 'pw: ' + f.contentDocument.getElementById('pass').value;
            """,
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        let snapshot = await store.performRPCAction("snapshot", params: [:])
        let snapshotText = ((snapshot["elements"] as? String) ?? "") + ((snapshot["text"] as? String) ?? "")
        #expect(snapshotText.contains("pw:"))
        #expect(!snapshotText.contains("hunter2-shadow"), "\(snapshotText)")
    }

    @Test @MainActor
    func topOriginItemNeverFillsCrossOriginFrame() async throws {
        let (store, server, window) = try await loadEmbeddedLogin()
        defer { window.close(); server.stop() }
        let tab = store.activeTab
        let port = server.port
        _ = try await waitForLoginFrame(tab, host: "127.0.0.1")
        let target = try #require(await store.findFillTarget(in: tab).target)

        var fetched = false
        store.fetchSecret = { _, _, _ in
            fetched = true
            return PCodeCredentialSecret(username: "octocat", password: "hunter2-frame", totp: "")
        }
        // Saved for the top page (localhost), not for the frame's own origin (127.0.0.1). Not
        // even the user's confirmation makes it count.
        await store.fill(
            Self.item(["http://localhost:\(port)"]),
            target: target,
            in: tab,
            generation: store.currentFillGeneration,
            confirmed: true
        )
        #expect(!fetched)
        let frame = try #require(target.frame)
        #expect(try await frameValue(tab, frame, "pass") == "")
        #expect(try await frameValue(tab, frame, "user") == "")
    }

    @Test @MainActor
    func frameFillRefusesAfterTheFrameNavigates() async throws {
        let (store, server, window) = try await loadEmbeddedLogin()
        defer { window.close(); server.stop() }
        let tab = store.activeTab
        let port = server.port
        let old = try #require(try await waitForLoginFrame(tab, host: "127.0.0.1"))
        let target = try #require(await store.findFillTarget(in: tab).target)

        // The frame moves to another origin (the top page's) after the user picked it.
        _ = try await tab.webView.callAsyncJavaScript(
            "document.getElementById('login').src = src;",
            arguments: ["src": "http://localhost:\(port)/frame"],
            in: nil,
            contentWorld: .page
        )
        #expect(try await waitForLoginFrame(tab, host: "localhost") != nil)

        // Injecting with the old frame handle refuses: different document and origin.
        let secret = PCodeCredentialSecret(username: "octocat", password: "hunter2-frame", totp: "")
        let direct = await tab.injectCredentials(into: old, secret: secret)
        #expect(direct["ok"] as? Bool != true)

        // The store path refuses before even fetching the secret.
        var fetched = false
        store.fetchSecret = { _, _, _ in
            fetched = true
            return secret
        }
        await store.fill(
            Self.item(["http://127.0.0.1:\(port)", "http://localhost:\(port)"]),
            target: target,
            in: tab,
            generation: store.currentFillGeneration,
            confirmed: true
        )
        #expect(!fetched)
        #expect(store.fillStatus?.contains("changed") == true)

        let newPass = try await tab.webView.callAsyncJavaScript(
            "return document.getElementById('login').contentDocument.getElementById('pass').value;",
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        #expect((newPass as? String) == "")
    }

    @Test @MainActor
    func hiddenAndTinyFramesAreNotFillTargets() async throws {
        let (store, server, window) = try await loadEmbeddedLogin(topHTML: { port in
            """
            <h1>Shop</h1>
            <iframe src="http://127.0.0.1:\(port)/frame" style="display:none"></iframe>
            <iframe src="http://127.0.0.1:\(port)/frame" style="width:1px;height:1px;border:0"></iframe>
            <iframe src="http://127.0.0.1:\(port)/frame" style="position:absolute;left:-5000px;width:400px;height:300px"></iframe>
            """
        })
        defer { window.close(); server.stop() }
        let tab = store.activeTab
        // The tiny and off-screen frames answer; WebKit may suspend the display:none one, which
        // then times out and is skipped either way.
        var answered = 0
        for _ in 0..<20 {
            answered = await tab.describeEmbeddedLoginFrames().count
            if answered >= 2 { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        #expect(answered >= 2)
        #expect(await tab.bestEmbeddedLoginFrame() == nil)
        #expect(await store.findFillTarget(in: tab).target == nil)
    }

    // MARK: - Embedded-frame fill: site and host rules

    @Test
    func credentialMatcherExactHostAndSameSite() {
        let page = URL(string: "https://auth.example.com/login")!
        #expect(PCodeCredentialMatcher.matchesExactHost(itemURL: "auth.example.com", pageURL: page))
        #expect(PCodeCredentialMatcher.matchesExactHost(itemURL: "https://www.auth.example.com/x", pageURL: page))
        // A parent domain matches the loose rule only.
        #expect(PCodeCredentialMatcher.matches(itemURL: "https://example.com", pageURL: page))
        #expect(!PCodeCredentialMatcher.matchesExactHost(itemURL: "https://example.com", pageURL: page))
        // `www.` on the page side is ignored too.
        #expect(PCodeCredentialMatcher.matchesExactHost(itemURL: "https://example.com", pageURL: URL(string: "https://www.example.com/")!))
        // Everything `matches` refuses stays refused.
        #expect(!PCodeCredentialMatcher.matchesExactHost(itemURL: "https://auth.example.com", pageURL: URL(string: "http://auth.example.com/")!))

        #expect(PCodeCredentialMatcher.isSameSite("www.shop.com", "shop.com"))
        #expect(PCodeCredentialMatcher.isSameSite("Shop.com", "shop.com"))
        #expect(!PCodeCredentialMatcher.isSameSite("auth.example.com", "shop.com"))
        // No public-suffix list: a subdomain frame counts as another site (asks, never fills silently).
        #expect(!PCodeCredentialMatcher.isSameSite("auth.example.com", "example.com"))
        #expect(!PCodeCredentialMatcher.isSameSite("", ""))
        // Origins, not just hosts: another port or scheme is another site for fills.
        let top = URL(string: "https://example.com/login")!
        #expect(PCodeCredentialMatcher.isSameSite(frame: URL(string: "https://www.example.com")!, top: top))
        #expect(PCodeCredentialMatcher.isSameSite(frame: URL(string: "https://example.com:443")!, top: top))
        #expect(!PCodeCredentialMatcher.isSameSite(frame: URL(string: "https://example.com:8443")!, top: top))
        #expect(!PCodeCredentialMatcher.isSameSite(frame: URL(string: "http://example.com")!, top: top))
    }

    @Test
    func fillPlanForFramesNeedsExactHostOrConfirmation() {
        typealias Store = PCodeInspectorBrowserStore
        func login(_ id: String, _ urls: [String]) -> PCodeCredentialItem {
            PCodeCredentialItem(provider: .onePassword, itemID: id, title: id, username: "u", urls: urls)
        }
        let frame = URL(string: "https://auth.example.com/")!
        let exact = login("exact", ["https://auth.example.com"])
        let wwwExact = login("www", ["https://www.auth.example.com"])
        let parent = login("parent", ["https://example.com/login"])
        let other = login("other", ["https://other.com"])
        let prompt = "Fill login for auth.example.com inside shop.com?"
        func plan(_ items: [PCodeCredentialItem], crossSite: Bool, remembered: PCodeCredentialItem? = nil, frameURL: URL? = frame) -> Store.FillPlan {
            Store.planFill(items: items, frameURL: frameURL, isCrossSite: crossSite, confirmationPrompt: prompt, remembered: remembered)
        }

        // Same site, one login saved for exactly the frame's host: fills at once, as before.
        #expect(plan([exact], crossSite: false).action == .fill(exact))
        #expect(plan([wwwExact], crossSite: false).action == .fill(wwwExact))
        #expect(plan([], crossSite: false, remembered: exact).action == .fill(exact))

        // A parent-domain match alone never fills at once: picker, confirmation, labelled.
        let suffixOnly = plan([parent], crossSite: false)
        #expect(suffixOnly.action == .choose)
        #expect(suffixOnly.choices == [parent])
        #expect(suffixOnly.confirmation == prompt)
        #expect(suffixOnly.notes[parent.id] == "Subdomain match: saved for example.com")
        #expect(plan([], crossSite: false, remembered: parent).action == .choose)

        // Exact matches are listed first; the parent-domain one still needs the confirmation.
        let mixed = plan([parent, exact], crossSite: false)
        #expect(mixed.action == .choose)
        #expect(mixed.choices == [exact, parent])
        #expect(mixed.confirmation == prompt)
        #expect(mixed.notes[exact.id] == nil)

        // Several exact matches: a plain picker.
        let several = plan([exact, wwwExact], crossSite: false)
        #expect(several.action == .choose)
        #expect(several.confirmation == nil)

        // Another site: always the picker with the confirmation, even for one exact match or the
        // login remembered for the OTP step.
        let cross = plan([exact], crossSite: true)
        #expect(cross.action == .choose)
        #expect(cross.choices == [exact])
        #expect(cross.confirmation == prompt)
        let crossOTP = plan([], crossSite: true, remembered: exact)
        #expect(crossOTP.action == .choose)
        #expect(crossOTP.confirmation == prompt)

        // Logins that don't match the frame at all are dropped.
        #expect(plan([other], crossSite: false).action == .none)
        #expect(plan([], crossSite: true, remembered: other).action == .none)

        // The main frame keeps its rule: one match (parent domain included) fills at once.
        #expect(plan([parent], crossSite: false, frameURL: nil).action == .fill(parent))
        #expect(plan([parent, exact], crossSite: false, frameURL: nil).action == .choose)
    }

    /// Clicks Fill and waits for the lookup (and any automatic fill) to finish.
    @MainActor
    private func runFill(_ store: PCodeInspectorBrowserStore) async throws {
        store.beginFill(from: .onePassword)
        try await waitWhileFetching(store)
    }

    @MainActor
    private func waitWhileFetching(_ store: PCodeInspectorBrowserStore) async throws {
        for _ in 0..<200 {
            if !store.isFetchingCredentials { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    @Test @MainActor
    func crossSiteFrameNeverAutoFillsAndNeedsConfirmation() async throws {
        // Top page on localhost, login frame on 127.0.0.1.
        let (store, server, window) = try await loadEmbeddedLogin()
        defer { window.close(); server.stop() }
        let tab = store.activeTab
        let port = server.port
        let frame = try #require(try await waitForLoginFrame(tab, host: "127.0.0.1"))

        let exact = Self.item(["http://127.0.0.1:\(port)"])
        var fetches = 0
        store.fetchSecret = { _, _, _ in
            fetches += 1
            return PCodeCredentialSecret(username: "octocat", password: "hunter2-cross", totp: "")
        }
        store.installedCredentialProviders = [.bitwarden, .onePassword]
        store.listItems = { provider, _ in
            #expect(provider == .onePassword)
            return [exact]
        }

        // One login saved for exactly the frame's host still only opens the picker.
        try await runFill(store)
        #expect(fetches == 0)
        #expect(store.credentialChoices == [exact])
        #expect(store.credentialConfirmation == "Fill login for 127.0.0.1 inside localhost?")
        #expect(try await frameValue(tab, frame, "pass") == "")

        // A fill without the confirmation (what a single match used to do) refuses unfetched.
        let target = try #require(await store.findFillTarget(in: tab).target)
        await store.fill(exact, target: target, in: tab, generation: store.currentFillGeneration)
        #expect(fetches == 0)
        #expect(store.fillStatus?.contains("confirmation") == true)
        #expect(try await frameValue(tab, frame, "pass") == "")

        // Picking it in the picker is the confirmation.
        store.chooseCredential(exact)
        try await waitWhileFetching(store)
        #expect(fetches == 1)
        #expect(try await frameValue(tab, frame, "pass") == "hunter2-cross")

        // A login the picker never offered can't be chosen.
        store.chooseCredential(Self.item(["http://127.0.0.1:\(port)"], id: "not-offered"))
        try await waitWhileFetching(store)
        #expect(fetches == 1)
    }

    @Test @MainActor
    func sameSiteFrameWithOneExactMatchStillFillsAtOnce() async throws {
        let (store, server, window) = try await loadEmbeddedLogin(topHTML: { port in
            """
            <h1>Shop</h1>
            <iframe src="http://localhost:\(port)/frame" style="width:420px;height:300px;border:0"></iframe>
            """
        })
        defer { window.close(); server.stop() }
        let tab = store.activeTab
        let port = server.port
        let frame = try #require(try await waitForLoginFrame(tab, host: "localhost"))

        var fetches = 0
        store.fetchSecret = { _, _, _ in
            fetches += 1
            return PCodeCredentialSecret(username: "octocat", password: "hunter2-same", totp: "")
        }
        store.installedCredentialProviders = [.onePassword]
        store.listItems = { _, _ in [Self.item(["http://localhost:\(port)"])] }

        try await runFill(store)
        #expect(fetches == 1)
        #expect(store.credentialChoices.isEmpty)
        #expect(try await frameValue(tab, frame, "pass") == "hunter2-same")
        #expect(store.fillStatus?.contains("for localhost (embedded)") == true)
    }

    // MARK: - Embedded-frame fill: opaque origins, console, enumeration

    @Test @MainActor
    func sandboxedAndSrcdocFramesAreNotFillable() async throws {
        let (store, server, window) = try await loadEmbeddedLogin(topHTML: { port in
            """
            <iframe id="control" src="http://127.0.0.1:\(port)/frame" style="width:220px;height:120px;border:0"></iframe>
            <iframe id="sandboxed" sandbox="allow-scripts allow-forms" src="http://127.0.0.1:\(port)/frame" style="width:420px;height:200px;border:0"></iframe>
            <iframe id="srcdoc" srcdoc='\(Self.loginFrameHTML)' style="width:420px;height:200px;border:0"></iframe>
            """
        })
        defer { window.close(); server.stop() }
        let tab = store.activeTab
        let control = try #require(try await waitForLoginFrame(tab, host: "127.0.0.1"))
        // Give the other two frames time to load and register, if they do at all.
        try await Task.sleep(nanoseconds: 1_000_000_000)

        // Only the ordinary frame is described, even though the other two are bigger.
        let frames = await tab.describeEmbeddedLoginFrames()
        #expect(frames.map(\.token) == [control.token])
        let target = await store.findFillTarget(in: tab).target
        #expect(target?.frame?.token == control.token)

        // Neither got a value through a fill of the chosen target.
        store.fetchSecret = { _, _, _ in PCodeCredentialSecret(username: "octocat", password: "hunter2-sbx", totp: "") }
        if let target {
            await store.fill(Self.item(["http://127.0.0.1:\(server.port)"]), target: target, in: tab, generation: store.currentFillGeneration, confirmed: true)
        }
        let srcdocPass = try await tab.webView.callAsyncJavaScript(
            "return document.getElementById('srcdoc').contentDocument.getElementById('pass').value;",
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        #expect((srcdocPass as? String) == "")
    }

    @Test @MainActor
    func cspSandboxedTopPageIsNotFillable() async throws {
        let (store, server, window) = try await loadEmbeddedLogin(
            topHeaders: "Content-Security-Policy: sandbox allow-scripts allow-forms",
            topHTML: { _ in Self.loginFrameHTML }
        )
        defer { window.close(); server.stop() }
        let tab = store.activeTab
        let port = server.port

        let form = await tab.describeLoginForm()
        #expect(form.password)
        #expect(form.opaqueOrigin)
        #expect(!form.isFillable)
        let found = await store.findFillTarget(in: tab)
        #expect(found.target == nil)
        #expect(found.error?.contains("sandboxed") == true)

        // The bridge itself refuses, even when asked with the URL's origin.
        let secret = PCodeCredentialSecret(username: "octocat", password: "hunter2-csp", totp: "")
        let injected = await tab.injectCredentials(origin: "http://localhost:\(port)", secret: secret)
        #expect(injected["ok"] as? Bool != true)
        let pass = try await tab.webView.callAsyncJavaScript(
            "return document.getElementById('pass').value;",
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        #expect((pass as? String) == "")
    }

    @Test @MainActor
    func consoleIgnoresSubframeAndPopupPosts() async throws {
        let post = "window.webkit.messageHandlers.pcodeConsole.postMessage"
        let (store, server, window) = try await loadEmbeddedLogin(
            pages: [
                "/child": "<script>\(post)({level: 'error', message: 'frame-injected'});</script>",
                "/popup": "<script>console.log('popup-log'); \(post)({level: 'error', message: 'popup-injected'});</script>",
            ],
            topHTML: { _ in
                """
                <script>console.log('top-ok');</script>
                <iframe src="/child"></iframe>
                <script>window.open('/popup', 'p', 'width=300,height=300');</script>
                """
            }
        )
        defer { window.close(); server.stop(); store.teardown() }
        let tab = store.activeTab
        var messages: [String] = []
        for _ in 0..<40 {
            messages = tab.consoleEntries.map(\.message)
            if messages.contains(where: { $0.contains("top-ok") }) { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        // Let the frame and the popup post too.
        try await Task.sleep(nanoseconds: 1_000_000_000)
        messages = tab.consoleEntries.map(\.message)
        #expect(messages.contains { $0.contains("top-ok") })
        #expect(!messages.contains { $0.contains("frame-injected") })
        #expect(!messages.contains { $0.contains("popup") })
    }

    @Test @MainActor
    func frameThatNeverAnswersDoesNotBlockPastTheDeadline() async throws {
        let (store, server, window) = try await loadEmbeddedLogin(topHTML: { port in
            """
            <iframe src="http://127.0.0.1:\(port)/frame" style="width:300px;height:200px;border:0"></iframe>
            <iframe src="http://localhost:\(port)/frame" style="width:300px;height:200px;border:0"></iframe>
            """
        })
        defer { window.close(); server.stop() }
        let tab = store.activeTab
        let port = server.port
        let hung = try #require(try await waitForLoginFrame(tab, host: "127.0.0.1"))
        _ = try #require(try await waitForLoginFrame(tab, host: "localhost"))
        // This frame now never answers (as when WebKit suspends a hidden frame). The resolvers
        // stay reachable: WebKit rejects a pending promise once it is garbage collected.
        _ = await tab.evalBridge(
            "(window.__pcodeHang = [], window.__pcodeBrowser.describeFrame = function() { return new Promise(function(r) { window.__pcodeHang.push(r); }); }, true)",
            arguments: [:],
            in: hung.frameInfo
        )

        var start = Date()
        let frames = await tab.describeEmbeddedLoginFrames()
        let elapsed = Date().timeIntervalSince(start)
        #expect(elapsed < PCodeBrowserTab.frameEnumerationDeadlineSeconds + 1)
        // It really waited on the silent frame, then gave up on it.
        #expect(elapsed >= PCodeBrowserTab.frameEnumerationDeadlineSeconds - 0.5)
        #expect(frames.map(\.host) == ["localhost"])

        // The user moving on (the fill generation changing) ends the pass early.
        let movedOnAt = Date().addingTimeInterval(0.3)
        start = Date()
        let early = await tab.describeEmbeddedLoginFrames(isCurrent: { Date() < movedOnAt })
        #expect(Date().timeIntervalSince(start) < 1.2)
        #expect(early.isEmpty)

        // So does cancelling the task.
        start = Date()
        let task = Task { @MainActor in await tab.describeEmbeddedLoginFrames() }
        try await Task.sleep(nanoseconds: 300_000_000)
        task.cancel()
        let cancelled = await task.value
        #expect(Date().timeIntervalSince(start) < 1.2)
        #expect(cancelled.isEmpty)

        // A new main-frame document forgets every registered frame.
        #expect(tab.registeredFrameCount >= 2)
        server.setPage("/plain", "<p>plain</p>")
        tab.webView.load(URLRequest(url: URL(string: "http://localhost:\(port)/plain")!))
        for _ in 0..<100 {
            try await Task.sleep(nanoseconds: 50_000_000)
            if !tab.webView.isLoading, tab.webView.url?.path == "/plain" { break }
        }
        #expect(tab.registeredFrameCount == 0)
    }

    // MARK: - Popups, External App Schemes, Safari UA, and Client Certificates

    @Test @MainActor
    func externalAppURLDetectionOnlyFlagsNonWebKitSchemes() {
        #expect(PCodeBrowserTab.isExternalAppURL(URL(string: "slack://open?team=T123")!))
        #expect(PCodeBrowserTab.isExternalAppURL(URL(string: "com.okta.authenticator://verify?token=abc")!))
        #expect(PCodeBrowserTab.isExternalAppURL(URL(string: "okta-verify://challenge")!))
        #expect(PCodeBrowserTab.isExternalAppURL(URL(string: "mailto:user@example.com")!))
        #expect(PCodeBrowserTab.isExternalAppURL(URL(string: "zoommtg://zoom.us/join")!))

        #expect(!PCodeBrowserTab.isExternalAppURL(URL(string: "https://example.com/")!))
        #expect(!PCodeBrowserTab.isExternalAppURL(URL(string: "http://localhost:8769/probe")!))
        #expect(!PCodeBrowserTab.isExternalAppURL(URL(string: "about:blank")!))
        #expect(!PCodeBrowserTab.isExternalAppURL(URL(string: "blob:https://example.com/1234")!))
        #expect(!PCodeBrowserTab.isExternalAppURL(URL(string: "data:text/html,hi")!))
        #expect(!PCodeBrowserTab.isExternalAppURL(URL(string: "file:///tmp/a.html")!))
        #expect(!PCodeBrowserTab.isExternalAppURL(URL(string: "javascript:void(0)")!))
    }

    @Test @MainActor
    func mainTabAndPopupsAdvertiseSafariUserAgent() async throws {
        let server = try await LocalHTTPServer(pages: [
            "/": "<title>Opener</title><p>hi</p>",
            "/popup": "<title>Okta Login</title><p>popup</p>",
        ])
        defer { server.stop() }
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }

        tab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        tab.webView.load(URLRequest(url: URL(string: "http://localhost:\(server.port)/")!))
        for _ in 0..<100 where tab.webView.isLoading || tab.webView.url == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        let mainUA = try await tab.webView.callAsyncJavaScript("return navigator.userAgent;", contentWorld: .page) as? String ?? ""
        #expect(mainUA.contains("Version/"))
        #expect(mainUA.contains("Safari/605.1.15"))

        _ = try? await tab.webView.callAsyncJavaScript(
            "window.open('/popup', 'okta', 'width=500,height=600');",
            contentWorld: .page
        )
        for _ in 0..<100 where tab.openPopupCount == 0 {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let popup = try #require(tab.openPopupWindows.first)
        for _ in 0..<100 where popup.webView.isLoading || popup.state.title.isEmpty {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let popupUA = try await popup.webView.callAsyncJavaScript("return navigator.userAgent;", contentWorld: .page) as? String ?? ""
        #expect(popupUA.contains("Version/"))
        #expect(popupUA.contains("Safari/605.1.15"))
        #expect(popup.window.title == "Okta Login")
        #expect(popup.hasCommittedWebPage)

        // window.close() from inside the popup removes and closes it cleanly.
        _ = try? await popup.webView.callAsyncJavaScript("window.close();", contentWorld: .page)
        for _ in 0..<100 where tab.openPopupCount > 0 {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(tab.openPopupCount == 0)
    }

    @Test @MainActor
    func windowOpenExternalSchemeHandsOffWithoutOpeningBlankPopup() async throws {
        let server = try await LocalHTTPServer(pages: [
            "/": "<title>Okta</title><p>Launch Slack</p>",
        ])
        defer { server.stop() }
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }

        var prompted: [(url: String, app: String)] = []
        var opened: [String] = []
        tab.externalURLAppResolver = { _ in URL(fileURLWithPath: "/Applications/Slack.app") }
        tab.externalURLOpener = { url in
            opened.append(url.absoluteString)
            return true
        }
        tab.externalAppPrompt = { url, appName, _, _ in
            prompted.append((url.absoluteString, appName))
            return PCodeBrowserTab.ExternalAppChoice(allow: true, alwaysAllow: true)
        }

        tab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        tab.webView.load(URLRequest(url: URL(string: "http://localhost:\(server.port)/")!))
        for _ in 0..<100 where tab.webView.isLoading || tab.webView.url == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        _ = try? await tab.webView.callAsyncJavaScript(
            "window.open('slack://open?team=T123', '_blank');",
            contentWorld: .page
        )
        for _ in 0..<100 where opened.isEmpty {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(tab.openPopupCount == 0)
        #expect(prompted.count == 1)
        #expect(prompted[0].app == "Slack")
        #expect(opened == ["slack://open?team=T123"])

        // "Always allow" remembers the (origin, scheme) pair and opens directly on the next click.
        _ = try? await tab.webView.callAsyncJavaScript(
            "window.open('slack://open?team=T456', '_blank');",
            contentWorld: .page
        )
        for _ in 0..<100 where opened.count < 2 {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(prompted.count == 1)
        #expect(opened == ["slack://open?team=T123", "slack://open?team=T456"])
        #expect(tab.openPopupCount == 0)
    }

    @Test @MainActor
    func popupRedirectToSlackHandsOffAndClosesEmptyRedirectWindow() async throws {
        let server = try await LocalHTTPServer(pages: [
            "/": "<title>Okta Dashboard</title><p>apps</p>",
        ])
        server.setPage("/launch-slack", "", headers: "Location: slack://open?team=T999", status: "302 Found")
        defer { server.stop() }
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }

        var opened: [String] = []
        tab.externalURLAppResolver = { _ in URL(fileURLWithPath: "/Applications/Slack.app") }
        tab.externalURLOpener = { url in
            opened.append(url.absoluteString)
            return true
        }
        tab.externalAppPrompt = { _, _, _, _ in
            PCodeBrowserTab.ExternalAppChoice(allow: true, alwaysAllow: false)
        }

        tab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        tab.webView.load(URLRequest(url: URL(string: "http://localhost:\(server.port)/")!))
        for _ in 0..<100 where tab.webView.isLoading || tab.webView.url == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        _ = try? await tab.webView.callAsyncJavaScript(
            "window.open('/launch-slack', 'slack_sso', 'width=500,height=600');",
            contentWorld: .page
        )
        for _ in 0..<100 where opened.isEmpty || tab.openPopupCount > 0 {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(opened == ["slack://open?team=T999"])
        // The popup never committed an http(s) document, so it closes instead of sitting blank.
        #expect(tab.openPopupCount == 0)
    }

    @Test @MainActor
    func hiddenIframeExternalSchemeInsideCommittedPopupHandsOffAndKeepsPopup() async throws {
        let server = try await LocalHTTPServer(pages: [
            "/": "<title>App</title>",
            "/sso": """
            <title>Launching Slack</title>
            <p>Launching Slack...</p>
            <iframe src="com.okta.authenticator://verify?nonce=1" style="display:none"></iframe>
            """,
        ])
        defer { server.stop() }
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }

        var opened: [String] = []
        tab.externalURLAppResolver = { _ in URL(fileURLWithPath: "/Applications/Okta Verify.app") }
        tab.externalURLOpener = { url in
            opened.append(url.absoluteString)
            return true
        }
        tab.externalAppPrompt = { _, _, _, _ in
            PCodeBrowserTab.ExternalAppChoice(allow: true, alwaysAllow: false)
        }

        tab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        tab.webView.load(URLRequest(url: URL(string: "http://localhost:\(server.port)/")!))
        for _ in 0..<100 where tab.webView.isLoading || tab.webView.url == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        _ = try? await tab.webView.callAsyncJavaScript(
            "window.open('/sso', 'okta_fastpass', 'width=0,height=0');",
            contentWorld: .page
        )
        for _ in 0..<100 where opened.isEmpty {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(opened == ["com.okta.authenticator://verify?nonce=1"])
        // The popup committed real HTML ("Launching Slack") so it stays open, and 0x0 features
        // fell back to usable default dimensions instead of a zero-size window.
        let popup = try #require(tab.openPopupWindows.first)
        #expect(popup.hasCommittedWebPage)
        #expect(popup.window.frame.width >= PCodeBrowserPopupWindow.minWidth)
        #expect(popup.window.frame.height >= PCodeBrowserPopupWindow.minHeight)
    }

    @Test @MainActor
    func popupLoadFailureSurfacesErrorBannerInsteadOfSilentBlankWindow() async throws {
        let server = try await LocalHTTPServer(pages: [
            "/": "<title>Main</title>",
        ])
        defer { server.stop() }
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }

        tab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        tab.webView.load(URLRequest(url: URL(string: "http://localhost:\(server.port)/")!))
        for _ in 0..<100 where tab.webView.isLoading || tab.webView.url == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        // Port 1 is closed locally, guaranteeing a provisional load failure.
        _ = try? await tab.webView.callAsyncJavaScript(
            "window.open('http://127.0.0.1:1/unreachable', 'fail_popup', 'width=400,height=400');",
            contentWorld: .page
        )
        for _ in 0..<100 where tab.openPopupWindows.first?.state.loadError == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let popup = try #require(tab.openPopupWindows.first)
        #expect(popup.state.loadError != nil)
        #expect(popup.state.failedURL?.absoluteString == "http://127.0.0.1:1/unreachable")
        #expect(popup.state.externalBrowserURL?.absoluteString == "http://127.0.0.1:1/unreachable")
    }

    @Test @MainActor
    func agentClickTriggeringExternalSchemeViaIframeIsGatedByTrustedSites() async throws {
        let (store, _, prompt) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        prompt.answer = .block

        var opened: [String] = []
        let tab = store.activeTab
        tab.externalURLAppResolver = { _ in URL(fileURLWithPath: "/Applications/Slack.app") }
        tab.externalURLOpener = { url in
            opened.append(url.absoluteString)
            return true
        }
        try await PCodeBrowserProfileTrustTests.loadAsUser(
            tab,
            #"<button onclick="var f = document.createElement('iframe'); f.src = 'slack://open?team=T1'; document.body.appendChild(f);">Launch</button>"#
        )
        let ref = await PCodeBrowserProfileTrustTests.firstRef(store)
        let result = await store.performRPCAction("click", params: ["ref": ref])
        #expect(prompt.hosts == ["slack:"])
        #expect(result["error"] as? String == "The user blocked navigation to slack:.")
        #expect(opened.isEmpty)
    }

    @Test @MainActor
    func clientCertificateChallengeUsesResolvedCredentialOnlyOnFirstAttempt() async {
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }

        let stubCred = URLCredential(user: "mtls", password: "", persistence: .forSession)
        final class HostLog: @unchecked Sendable {
            private let lock = NSLock()
            var hosts: [String] = []
            func append(_ host: String) {
                lock.lock()
                hosts.append(host)
                lock.unlock()
            }
            var snapshot: [String] {
                lock.lock()
                defer { lock.unlock() }
                return hosts
            }
        }
        let log = HostLog()
        tab.clientCertificateResolver = { host, _ in
            log.append(host)
            return host == "okta.example.com" ? stubCred : nil
        }

        final class DummySender: NSObject, URLAuthenticationChallengeSender {
            func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
            func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
            func cancel(_ challenge: URLAuthenticationChallenge) {}
        }
        let sender = DummySender()
        let mtlsSpace = URLProtectionSpace(
            host: "okta.example.com",
            port: 443,
            protocol: NSURLProtectionSpaceHTTPS,
            realm: nil,
            authenticationMethod: NSURLAuthenticationMethodClientCertificate
        )

        func runChallenge(_ space: URLProtectionSpace, failures: Int) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            await withCheckedContinuation { cont in
                tab.handleAuthenticationChallenge(
                    URLAuthenticationChallenge(
                        protectionSpace: space,
                        proposedCredential: nil,
                        previousFailureCount: failures,
                        failureResponse: nil,
                        error: nil,
                        sender: sender
                    )
                ) { disposition, credential in
                    cont.resume(returning: (disposition, credential))
                }
            }
        }

        let first = await runChallenge(mtlsSpace, failures: 0)
        #expect(first.0 == .useCredential)
        #expect(first.1 === stubCred)
        #expect(log.snapshot == ["okta.example.com"])

        // After a failed attempt, fall back to default handling instead of looping forever.
        let retry = await runChallenge(mtlsSpace, failures: 1)
        #expect(retry.0 == .performDefaultHandling)
        #expect(retry.1 == nil)
        #expect(log.snapshot == ["okta.example.com"])

        // Server trust challenges never call the client-cert resolver.
        let trustSpace = URLProtectionSpace(
            host: "okta.example.com",
            port: 443,
            protocol: NSURLProtectionSpaceHTTPS,
            realm: nil,
            authenticationMethod: NSURLAuthenticationMethodServerTrust
        )
        let serverTrust = await runChallenge(trustSpace, failures: 0)
        #expect(serverTrust.0 == .performDefaultHandling)
        #expect(log.snapshot == ["okta.example.com"])
    }

    @Test @MainActor
    func alwaysAllowOnDottedCustomSchemeNeverPersistsHostAndDeclinedExternalPromptStaysClosed() async throws {
        let (store, settings, prompt) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        prompt.answer = .alwaysAllow

        var opened: [String] = []
        let tab = store.activeTab
        tab.externalURLAppResolver = { _ in URL(fileURLWithPath: "/Applications/Okta Verify.app") }
        tab.externalURLOpener = { url in
            opened.append(url.absoluteString)
            return true
        }
        try await PCodeBrowserProfileTrustTests.loadAsUser(
            tab,
            #"<button onclick="window.open('attacker.com://launch', '_blank');">Go</button>"#
        )
        let ref = await PCodeBrowserProfileTrustTests.firstRef(store)
        _ = await store.performRPCAction("click", params: ["ref": ref])
        #expect(prompt.hosts == ["attacker.com:"])
        #expect(opened == ["attacker.com://launch"])
        // Never added "attacker.com" as a trusted web host.
        #expect(settings.settings.trust.trusted.isEmpty)
        #expect(settings.settings.trust.decision(for: URL(string: "https://attacker.com/")!) == .prompt)

        // Declining a redirect-only popup's external-app prompt never opens the app and still closes the popup.
        let server = try await LocalHTTPServer(pages: ["/": "<title>Okta</title>"])
        server.setPage("/go-slack", "", headers: "Location: slack://open?team=T2", status: "302 Found")
        defer { server.stop() }
        let userTab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { userTab.teardown() }
        var userOpened: [String] = []
        var promptCalls = 0
        userTab.externalURLAppResolver = { _ in URL(fileURLWithPath: "/Applications/Slack.app") }
        userTab.externalURLOpener = { url in
            userOpened.append(url.absoluteString)
            return true
        }
        userTab.externalAppPrompt = { _, _, _, _ in
            promptCalls += 1
            return PCodeBrowserTab.ExternalAppChoice(allow: false, alwaysAllow: true)
        }
        userTab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        userTab.webView.load(URLRequest(url: URL(string: "http://localhost:\(server.port)/")!))
        for _ in 0..<100 where userTab.webView.isLoading || userTab.webView.url == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        _ = try? await userTab.webView.callAsyncJavaScript(
            "window.open('/go-slack', 'decline_test', 'width=400,height=400');",
            contentWorld: .page
        )
        for _ in 0..<100 where promptCalls == 0 || userTab.openPopupCount > 0 {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(promptCalls == 1)
        #expect(userOpened.isEmpty)
        #expect(userTab.openPopupCount == 0)
    }

    @Test @MainActor
    func sandboxedIframeCannotSpoofTopOriginOrInheritAlwaysAllow() async throws {
        let server = try await LocalHTTPServer(pages: [
            "/grant": "<title>Grant</title>",
            "/xorigin": "<script>location.href='slack://open?team=XORIGIN';</script>",
        ])
        let port = server.port
        server.setPage("/", """
        <title>Trusted Site</title>
        <iframe sandbox="allow-scripts allow-popups" srcdoc="<script>window.open('slack://open?team=SANDBOX', '_blank');</script>"></iframe>
        <iframe src="http://127.0.0.1:\(port)/xorigin"></iframe>
        """)
        defer { server.stop() }
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }

        var prompts: [(url: String, source: String)] = []
        var opened: [String] = []
        tab.externalURLAppResolver = { _ in URL(fileURLWithPath: "/Applications/Slack.app") }
        tab.externalURLOpener = { url in
            opened.append(url.absoluteString)
            return true
        }
        tab.externalAppPrompt = { url, _, source, _ in
            prompts.append((url.absoluteString, source))
            return PCodeBrowserTab.ExternalAppChoice(allow: true, alwaysAllow: true)
        }

        // First load a plain page on localhost and grant "Always allow" for slack:// there.
        tab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        tab.webView.load(URLRequest(url: URL(string: "http://localhost:\(port)/grant")!))
        for _ in 0..<100 where tab.webView.isLoading || tab.webView.url == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        _ = try? await tab.webView.callAsyncJavaScript("window.open('slack://open?team=OK', '_blank');", contentWorld: .page)
        for _ in 0..<100 where opened.isEmpty {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(prompts.last?.source == "http://localhost:\(port)")

        // Now load the page with a sandboxed iframe and a cross-origin iframe triggering slack://:
        // neither may inherit localhost's Always Allow, and the sandboxed iframe must report
        // "This page" rather than spoofing localhost.
        tab.externalAppPrompt = { url, _, source, _ in
            prompts.append((url.absoluteString, source))
            return PCodeBrowserTab.ExternalAppChoice(allow: false, alwaysAllow: false)
        }
        tab.webView.load(URLRequest(url: URL(string: "http://localhost:\(port)/")!))
        for _ in 0..<100 where prompts.count < 3 {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let sandboxPrompt = try #require(prompts.first { $0.url == "slack://open?team=SANDBOX" })
        #expect(sandboxPrompt.source == "This page")
        let crossOriginPrompt = try #require(prompts.first { $0.url == "slack://open?team=XORIGIN" })
        #expect(crossOriginPrompt.source == "http://127.0.0.1:\(port)")
        #expect(opened == ["slack://open?team=OK"])
    }

    @Test @MainActor
    func missingExternalAppHandlerWarnsAndPopupSizeClampsToVisibleScreen() async throws {
        let server = try await LocalHTTPServer(pages: [
            "/": "<title>Main</title>",
        ])
        server.setPage("/missing-app", "", headers: "Location: no-such-app://open", status: "302 Found")
        defer { server.stop() }
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }

        tab.externalURLAppResolver = { _ in nil }
        tab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        tab.webView.load(URLRequest(url: URL(string: "http://localhost:\(server.port)/")!))
        for _ in 0..<100 where tab.webView.isLoading || tab.webView.url == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        // Main tab logs a console warning when no app handles the scheme.
        _ = try? await tab.webView.callAsyncJavaScript("window.open('no-such-app://open', '_blank');", contentWorld: .page)
        for _ in 0..<100 where tab.consoleEntries.isEmpty {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(tab.consoleEntries.contains { $0.message.contains("No installed app") })

        // Popup redirect surfaces the message in its inline banner and clamps huge dimensions.
        _ = try? await tab.webView.callAsyncJavaScript(
            "window.open('/missing-app', 'huge_popup', 'width=99999,height=99999');",
            contentWorld: .page
        )
        for _ in 0..<100 where tab.openPopupWindows.first?.state.loadError == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let popup = try #require(tab.openPopupWindows.first)
        #expect(popup.state.loadError?.contains("No installed app") == true)
        #expect(popup.window.frame.width <= (NSScreen.main?.visibleFrame.width ?? 1600) + 1)
        #expect(popup.window.frame.height <= (NSScreen.main?.visibleFrame.height ?? 1000) + 1)
    }

    @Test @MainActor
    func provisionalNavigationFailureRecordsErrorKeepsAddressAndRetries() async throws {
        let store = Self.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        tab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)

        let failedURL = try #require(URL(string: "http://127.0.0.1:1/unreachable"))
        tab.open(failedURL)
        for _ in 0..<200 where tab.navigationError == nil || tab.isLoading {
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        let navError = try #require(tab.navigationError)
        #expect(navError.url == failedURL)
        #expect(navError.isProvisional)
        #expect(!navError.message.isEmpty)
        #expect(navError.code != 0)
        #expect(!tab.isPlaceholder)
        #expect(tab.addressBarText == failedURL.absoluteString)
        #expect(tab.displayedURLString == failedURL.absoluteString)
        #expect(tab.displayHost == "127.0.0.1")
        #expect(tab.displayTitle == "127.0.0.1")
        #expect(tab.defaultBrowserURL == failedURL)
        #expect(!tab.isPristineBlank)
        #expect(!tab.canUnload)
        #expect(!tab.hasPriorCommittedPage)
        #expect(!tab.canPrint)
        #expect(!tab.printPage())

        // Ignored errors (NSURLErrorCancelled -999, WebKitErrorDomain 102, and WebKitErrorDomain 204)
        // never overwrite an existing error or create a new one.
        let cancelled = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorCancelled,
            userInfo: [NSURLErrorFailingURLErrorKey: failedURL]
        )
        let interrupted = NSError(
            domain: "WebKitErrorDomain",
            code: 102,
            userInfo: [NSURLErrorFailingURLErrorKey: failedURL]
        )
        let pluginHandled = NSError(
            domain: "WebKitErrorDomain",
            code: 204,
            userInfo: [NSURLErrorFailingURLErrorKey: failedURL]
        )
        tab.webView(tab.webView, didFailProvisionalNavigation: nil, withError: cancelled)
        tab.webView(tab.webView, didFailProvisionalNavigation: nil, withError: interrupted)
        tab.webView(tab.webView, didFailProvisionalNavigation: nil, withError: pluginHandled)
        #expect(tab.navigationError == navError)

        tab.clearNavigationError()
        #expect(tab.navigationError == nil)
        tab.webView(tab.webView, didFailProvisionalNavigation: nil, withError: cancelled)
        #expect(tab.navigationError == nil)
        tab.webView(tab.webView, didFailProvisionalNavigation: nil, withError: interrupted)
        #expect(tab.navigationError == nil)
        tab.webView(tab.webView, didFailProvisionalNavigation: nil, withError: pluginHandled)
        #expect(tab.navigationError == nil)

        // Recording a real error closes an open find bar and marks a placeholder tab used.
        let placeholder = PCodeBrowserTab(dataStore: .nonPersistent(), isPlaceholder: true)
        defer { placeholder.teardown() }
        placeholder.find.show(in: placeholder.webView)
        #expect(placeholder.find.isVisible)
        let syntheticNoURL = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorCannotConnectToHost,
            userInfo: [NSLocalizedDescriptionKey: "Offline"]
        )
        placeholder.webView(placeholder.webView, didFailProvisionalNavigation: nil, withError: syntheticNoURL)
        #expect(!placeholder.isPlaceholder)
        #expect(!placeholder.find.isVisible)
        #expect(placeholder.navigationError != nil)

        // reloadOrStop() retries the failed URL when a navigation error is showing.
        let server = try await LocalHTTPServer(pages: [
            "/recovered": "<title>Recovered</title><h1>OK</h1>",
        ])
        defer { server.stop() }
        let retryURL = try #require(URL(string: "http://127.0.0.1:\(server.port)/recovered"))
        let syntheticFailure = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorCannotConnectToHost,
            userInfo: [
                NSURLErrorFailingURLErrorKey: retryURL,
                NSLocalizedDescriptionKey: "Could not connect to the server.",
            ]
        )
        tab.webView(tab.webView, didFailProvisionalNavigation: nil, withError: syntheticFailure)
        #expect(tab.navigationError?.url == retryURL)
        #expect(tab.addressBarText == retryURL.absoluteString)

        tab.reloadOrStop()
        #expect(tab.navigationError == nil)
        for _ in 0..<200 where tab.pageTitle != "Recovered" || tab.isLoading {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        #expect(tab.navigationError == nil)
        #expect(tab.currentURLString == retryURL.absoluteString)
        #expect(tab.pageTitle == "Recovered")
    }

    @Test @MainActor
    func provisionalFailureOverCommittedPageCanGoBackToPriorPage() async throws {
        let server = try await LocalHTTPServer(pages: [
            "/home": "<title>Home</title><h1>Home</h1>",
        ])
        defer { server.stop() }
        let store = Self.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        tab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)

        let homeURL = try #require(URL(string: "http://127.0.0.1:\(server.port)/home"))
        tab.open(homeURL)
        for _ in 0..<200 where tab.pageTitle != "Home" || tab.isLoading {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        #expect(tab.currentURLString == homeURL.absoluteString)
        #expect(!tab.canGoBack)

        let badURL = try #require(URL(string: "http://127.0.0.1:1/down"))
        tab.open(badURL)
        for _ in 0..<200 where tab.navigationError == nil || tab.isLoading {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        #expect(tab.navigationError?.url == badURL)
        #expect(tab.addressBarText == badURL.absoluteString)
        #expect(tab.displayedURLString == badURL.absoluteString)
        #expect(tab.hasPriorCommittedPage)
        #expect(tab.canGoBack)
        #expect(!tab.canUnload)

        // Going back dismisses the error overlay and restores the prior committed page URL.
        tab.goBack()
        #expect(tab.navigationError == nil)
        #expect(tab.currentURLString == homeURL.absoluteString)
        #expect(tab.addressBarText == homeURL.absoluteString)
        #expect(tab.displayedURLString == homeURL.absoluteString)
        #expect(!tab.canGoBack)
    }

    @Test @MainActor
    func provisionalFailureWithMultiEntryHistoryStepsBackThroughCommittedPages() async throws {
        let server = try await LocalHTTPServer(pages: [
            "/page0": "<title>Page 0</title><h1>Zero</h1>",
            "/page1": "<title>Page 1</title><h1>One</h1>",
        ])
        defer { server.stop() }
        let store = Self.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        tab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)

        let page0 = try #require(URL(string: "http://127.0.0.1:\(server.port)/page0"))
        let page1 = try #require(URL(string: "http://127.0.0.1:\(server.port)/page1"))
        tab.open(page0)
        for _ in 0..<200 where tab.pageTitle != "Page 0" || tab.isLoading {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        tab.open(page1)
        for _ in 0..<200 where tab.pageTitle != "Page 1" || tab.isLoading {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        #expect(tab.currentURLString == page1.absoluteString)
        #expect(tab.canGoBack)

        // Provisional failure over [page0, page1]: first goBack reveals page1, second goes to page0.
        let badURL = try #require(URL(string: "http://127.0.0.1:1/down"))
        tab.open(badURL)
        for _ in 0..<200 where tab.navigationError == nil || tab.isLoading {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        #expect(tab.navigationError?.isProvisional == true)
        #expect(tab.hasPriorCommittedPage)
        #expect(tab.canGoBack)

        tab.goBack()
        #expect(tab.navigationError == nil)
        #expect(tab.currentURLString == page1.absoluteString)
        #expect(tab.addressBarText == page1.absoluteString)
        #expect(tab.canGoBack)

        tab.goBack()
        for _ in 0..<200 where tab.pageTitle != "Page 0" || tab.isLoading {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        #expect(tab.currentURLString == page0.absoluteString)
        #expect(!tab.canGoBack)
    }

    @Test @MainActor
    func postCommitDidFailDistinguishesHistoryAndNeverExposesBrokenPartialPage() async throws {
        let server = try await LocalHTTPServer(pages: [
            "/page0": "<title>Page 0</title><h1>Zero</h1>",
            "/page1": "<title>Page 1</title><h1>One</h1>",
        ])
        defer { server.stop() }
        let store = Self.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        tab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)

        // Case 1: Single committed page (no prior history) suffers post-commit didFail.
        let page0 = try #require(URL(string: "http://127.0.0.1:\(server.port)/page0"))
        tab.open(page0)
        for _ in 0..<200 where tab.pageTitle != "Page 0" || tab.isLoading {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        #expect(!tab.webView.canGoBack)

        let postCommitError = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorNetworkConnectionLost,
            userInfo: [
                NSURLErrorFailingURLErrorKey: page0,
                NSLocalizedDescriptionKey: "The network connection was lost.",
            ]
        )
        tab.webView(tab.webView, didFail: nil, withError: postCommitError)
        #expect(tab.navigationError?.isProvisional == false)
        #expect(!tab.hasPriorCommittedPage)
        #expect(!tab.canGoBack)

        // Calling goBack() when there is no history must NOT dismiss the error overlay.
        tab.goBack()
        #expect(tab.navigationError != nil)

        // Case 2: Navigate to page1 (with page0 in history), then suffer post-commit didFail
        // with a differing/redirected failing URL: goBack() must navigate back to page0.
        let page1 = try #require(URL(string: "http://127.0.0.1:\(server.port)/page1"))
        tab.open(page1)
        for _ in 0..<200 where tab.pageTitle != "Page 1" || tab.isLoading {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        #expect(tab.webView.canGoBack)

        let redirectedURL = try #require(URL(string: "http://127.0.0.1:\(server.port)/page1?redirected=1"))
        let postCommitWithHistory = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorNetworkConnectionLost,
            userInfo: [
                NSURLErrorFailingURLErrorKey: redirectedURL,
                NSLocalizedDescriptionKey: "The network connection was lost.",
            ]
        )
        tab.webView(tab.webView, didFail: nil, withError: postCommitWithHistory)
        #expect(tab.navigationError?.isProvisional == false)
        #expect(!tab.hasPriorCommittedPage)
        #expect(tab.canGoBack)

        tab.goBack()
        #expect(tab.navigationError == nil)
        for _ in 0..<200 where tab.pageTitle != "Page 0" || tab.isLoading {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        #expect(tab.currentURLString == page0.absoluteString)
    }

    @Test @MainActor
    func deferredAgentNavigateFailureRestoresSavedURLAndClearsNavigationError() async throws {
        let store = Self.makeStore()
        defer { store.teardown() }
        let tab = store.newTab()
        let savedURL = try #require(URL(string: "https://saved.example/docs"))
        tab.openDeferred(savedURL)
        #expect(tab.deferredURL == savedURL)

        let badURL = try #require(URL(string: "http://127.0.0.1:1/unreachable"))
        let result = await tab.navigate(to: badURL)
        #expect(result["ok"] as? Bool == false)
        #expect(tab.navigationError == nil)
        #expect(tab.deferredURL == savedURL)
        #expect(tab.currentURLString == savedURL.absoluteString)
        #expect(tab.addressBarText == savedURL.absoluteString)
        #expect(tab.displayedURLString == savedURL.absoluteString)
    }

    @Test @MainActor
    func hostlessNavigationErrorOverCommittedPageDoesNotLeakPriorTitleOrDefaultBrowserURL() async throws {
        let server = try await LocalHTTPServer(pages: [
            "/home": "<title>Home Page</title><h1>Home</h1>",
        ])
        defer { server.stop() }
        let store = Self.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        tab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)

        let homeURL = try #require(URL(string: "http://127.0.0.1:\(server.port)/home"))
        tab.open(homeURL)
        for _ in 0..<200 where tab.pageTitle != "Home Page" || tab.isLoading {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        #expect(tab.defaultBrowserURL == homeURL)
        #expect(tab.displayTitle == "Home Page")
        #expect(tab.canPrint)

        let missingFile = try #require(URL(string: "file:///tmp/missing-report.html"))
        let error = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorFileDoesNotExist,
            userInfo: [
                NSURLErrorFailingURLErrorKey: missingFile,
                NSLocalizedDescriptionKey: "The requested URL was not found on this server.",
            ]
        )
        tab.webView(tab.webView, didFailProvisionalNavigation: nil, withError: error)
        #expect(tab.displayedURLString == missingFile.absoluteString)
        #expect(tab.displayTitle == "missing-report.html")
        #expect(tab.defaultBrowserURL == nil)
        #expect(!tab.canPrint)
        #expect(!tab.printPage())
    }

    /// A store with its own settings (never the user's) and a prompt that blocks.
    @MainActor
    static func makeStore() -> PCodeInspectorBrowserStore {
        // Fixture pages live on untrusted hosts (example.com); these tests aren't about the
        // trusted-sites gate, so its prompt allows (the trust tests cover blocking).
        let prompt = PCodeBrowserProfileTrustTests.PromptRecorder()
        prompt.answer = .allowOnce
        return PCodeBrowserProfileTrustTests.makeStore(prompt: prompt).0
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

/// Serialized so tests don't compete over macOS's single system Picture-in-Picture window.
@Suite(.serialized)
struct PCodeBrowserPictureInPictureTests {
    @Test(.timeLimit(.minutes(1))) @MainActor
    func pictureInPictureIsEnabledAndTogglesOnVideo() async throws {
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }
        #expect(PCodeBrowserTab.allowsPictureInPicture(on: tab.webView.configuration.preferences))

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        tab.webView.frame = container.bounds
        container.addSubview(tab.webView)
        window.contentView = container
        window.orderBack(nil)

        try await load(tab, Self.syntheticVideoHTML)
        try await waitForSyntheticVideo(in: tab.webView)

        let supported = try await tab.webView.callAsyncJavaScript(
            "const v = document.getElementById('v'); return Boolean(v.webkitSupportsPresentationMode && v.webkitSupportsPresentationMode('picture-in-picture'));",
            contentWorld: .page
        ) as? Bool
        #expect(supported == true)

        // Enter via the tab's Picture-in-Picture toggle.
        let entered = await tab.togglePictureInPicture()
        #expect(entered == true)
        try await waitForPiPState(tab: tab, webView: tab.webView, expectedActive: true)

        // Switching tabs detaches the web view from its container; PiP stays active.
        tab.webView.removeFromSuperview()
        try await Task.sleep(nanoseconds: 200_000_000)
        let stillInPiP = try await tab.webView.callAsyncJavaScript(
            "return document.pictureInPictureElement !== null;",
            contentWorld: .page
        ) as? Bool
        #expect(stillInPiP == true)
        container.addSubview(tab.webView)

        // Calling toggle again exits Picture-in-Picture.
        let exited = await tab.togglePictureInPicture()
        #expect(exited == true)
        try await waitForPiPState(tab: tab, webView: tab.webView, expectedActive: false)
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func pictureInPicturePrefersVisibleVideoOverLargerHiddenVideo() async throws {
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = tab.webView
        window.orderBack(nil)

        let html = """
            <!doctype html><html><body>
            <canvas id="cBig" width="640" height="360"></canvas>
            <canvas id="cSmall" width="160" height="90"></canvas>
            <video id="hidden" style="display:none" muted playsinline autoplay width="640" height="360"></video>
            <video id="visible" controls muted playsinline autoplay width="160" height="90"></video>
            <script>
              for (const [cid, vid] of [['cBig', 'hidden'], ['cSmall', 'visible']]) {
                const c = document.getElementById(cid);
                const ctx = c.getContext('2d');
                ctx.fillStyle = '#336699';
                ctx.fillRect(0, 0, c.width, c.height);
                const v = document.getElementById(vid);
                v.srcObject = c.captureStream(15);
                v.play().catch(() => {});
              }
            </script>
            </body></html>
            """
        try await load(tab, html)
        try await waitForSyntheticVideo(in: tab.webView, selector: "#hidden")
        try await waitForSyntheticVideo(in: tab.webView, selector: "#visible")

        #expect(await tab.togglePictureInPicture() == true)
        try await waitForPiPState(tab: tab, webView: tab.webView, expectedActive: true)
        let activeID = try await tab.webView.callAsyncJavaScript(
            "return document.pictureInPictureElement ? document.pictureInPictureElement.id : null;",
            contentWorld: .page
        ) as? String
        #expect(activeID == "visible")
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func pictureInPictureClosesOnTabTeardown() async throws {
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { if !tab.isClosed { tab.teardown() } }
        let webView = tab.webView
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = webView
        window.orderBack(nil)

        try await load(tab, Self.syntheticVideoHTML)
        try await waitForSyntheticVideo(in: webView)

        let entered = await tab.togglePictureInPicture()
        #expect(entered == true)
        try await waitForPiPState(tab: tab, webView: webView, expectedActive: true)

        // Closing the tab must close active PiP even though fullscreenState is `.notInFullscreen`.
        #expect(webView.fullscreenState == .notInFullscreen)
        tab.teardown()
        #expect(tab.isPictureInPictureActive == false)
        var leftPiP = false
        for _ in 0..<60 {
            if let active = (try? await webView.callAsyncJavaScript(
                "return document.pictureInPictureElement !== null;",
                contentWorld: .page
            )) as? Bool, !active {
                leftPiP = true
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(leftPiP == true)
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func pictureInPictureButtonFollowsPlayingVideo() async throws {
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }
        let window = Self.window(showing: tab)
        defer { window.close() }
        try await load(tab, Self.syntheticVideoHTML)
        try await waitForSyntheticVideo(in: tab.webView)
        try await waitFor { tab.showsPictureInPictureButton }
        #expect(tab.hasPictureInPictureVideo == true)

        // Removing the player hides the button again.
        // A detached element's events never reach the document; the periodic recheck notices.
        _ = try await tab.webView.callAsyncJavaScript(
            "document.getElementById('v').remove(); return true;",
            contentWorld: .page
        )
        try await waitFor { !tab.showsPictureInPictureButton }
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func pictureInPictureButtonClearsOnNavigation() async throws {
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }
        let window = Self.window(showing: tab)
        defer { window.close() }
        try await load(tab, Self.syntheticVideoHTML)
        try await waitForSyntheticVideo(in: tab.webView)
        try await waitFor { tab.hasPictureInPictureVideo }

        // The old document's pagehide withdraws its report.
        try await load(tab, "<p>No video here</p>")
        try await waitFor { !tab.hasPictureInPictureVideo }
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func pictureInPictureButtonIgnoresTinyVideo() async throws {
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }
        let window = Self.window(showing: tab)
        defer { window.close() }
        let html = Self.syntheticVideoHTML
            .replacingOccurrences(of: "width=\"320\" height=\"180\"></video>", with: "width=\"40\" height=\"30\"></video>")
        try await load(tab, html)
        try await waitForSyntheticVideo(in: tab.webView)
        try await Task.sleep(nanoseconds: 600_000_000)
        #expect(tab.showsPictureInPictureButton == false)
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func pictureInPictureReturnsFalseWithoutVideo() async throws {
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }
        try await load(tab, "<p>No video here</p>")
        #expect(await tab.togglePictureInPicture() == false)
        #expect(tab.isPictureInPictureActive == false)
    }

    @Test @MainActor
    func popupWindowEnablesPictureInPicture() {
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }
        final class DummyGate: NSObject, WKNavigationDelegate {}
        let popup = PCodeBrowserPopupWindow(
            configuration: WKWebViewConfiguration(),
            windowFeatures: WKWindowFeatures(),
            openerWindow: nil,
            uiDelegate: tab,
            makeGate: { _ in DummyGate() },
            onOpenInBrowser: { _ in },
            onClose: { _ in }
        )
        defer { popup.teardown(closeWindow: true) }
        #expect(popup.webView.configuration.preferences.isElementFullscreenEnabled == true)
        #expect(PCodeBrowserTab.allowsPictureInPicture(on: popup.webView.configuration.preferences) == true)
    }

    private static let syntheticVideoHTML = """
        <!doctype html><html><body>
        <canvas id="c" width="320" height="180"></canvas>
        <video id="v" controls muted playsinline autoplay width="320" height="180"></video>
        <script>
          const c = document.getElementById('c');
          const ctx = c.getContext('2d');
          ctx.fillStyle = '#336699';
          ctx.fillRect(0, 0, 320, 180);
          const v = document.getElementById('v');
          v.srcObject = c.captureStream(15);
          v.play().catch(() => {});
        </script>
        </body></html>
        """

    @MainActor
    private func load(_ tab: PCodeBrowserTab, _ html: String) async throws {
        tab.webView.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        tab.webView.loadHTMLString(html, baseURL: URL(string: "https://example.com/")!)
        for _ in 0..<100 {
            try await Task.sleep(nanoseconds: 50_000_000)
            if !tab.webView.isLoading, tab.webView.url != nil { return }
        }
        Issue.record("Timed out loading HTML in PiP test")
    }

    @MainActor
    private func waitForSyntheticVideo(in webView: WKWebView, selector: String = "#v") async throws {
        for _ in 0..<100 {
            let ready = (try? await webView.callAsyncJavaScript(
                "const v = document.querySelector(sel); return Boolean(v && v.readyState >= 2 && v.videoWidth > 0);",
                arguments: ["sel": selector],
                contentWorld: .page
            ) as? Bool) ?? false
            if ready { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        Issue.record("Timed out waiting for synthetic video \(selector) to become ready")
    }

    /// WebKit doesn't play video in a view that's in no window.
    @MainActor
    private static func window(showing tab: PCodeBrowserTab) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = tab.webView
        window.orderBack(nil)
        return window
    }

    @MainActor
    private func waitFor(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        Issue.record("Timed out waiting for condition", sourceLocation: sourceLocation)
    }

    @MainActor
    private func waitForPiPState(tab: PCodeBrowserTab, webView: WKWebView, expectedActive: Bool) async throws {
        var domMatches = false
        for _ in 0..<60 {
            if let domActive = (try? await webView.callAsyncJavaScript(
                "return document.pictureInPictureElement !== null;",
                contentWorld: .page
            )) as? Bool {
                domMatches = (domActive == expectedActive)
            }
            if tab.isPictureInPictureActive == expectedActive && domMatches {
                return
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(tab.isPictureInPictureActive == expectedActive)
        #expect(domMatches == true)
    }
}

/// Tiny HTTP/1.1 server for WebKit tests: serves fixed HTML by path on every interface, so
/// `localhost:PORT` and `127.0.0.1:PORT` are two origins backed by one listener.
final class LocalHTTPServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "pcode.tests.http")
    private let lock = NSLock()
    private var pages: [String: String]
    private var extraHeaders: [String: String] = [:]
    private var statusLines: [String: String] = [:]
    private(set) var port: UInt16 = 0

    init(pages: [String: String]) async throws {
        self.pages = pages
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.receive(on: connection, buffer: Data())
        }
        let ready: UInt16 = try await withCheckedThrowingContinuation { cont in
            // State updates arrive on the serial `queue`, so this flag needs no lock.
            final class Once: @unchecked Sendable { var done = false }
            let once = Once()
            listener.stateUpdateHandler = { [listener] state in
                guard !once.done else { return }
                switch state {
                case .ready:
                    once.done = true
                    cont.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    once.done = true
                    cont.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        port = ready
    }

    /// `headers` are extra raw response header lines for this path (e.g. a CSP or Location).
    func setPage(_ path: String, _ html: String, headers: String = "", status: String = "200 OK") {
        lock.lock()
        pages[path] = html
        extraHeaders[path] = headers
        statusLines[path] = status
        lock.unlock()
    }

    func stop() {
        listener.cancel()
    }

    private func page(_ path: String) -> (html: String, headers: String, status: String)? {
        lock.lock()
        defer { lock.unlock() }
        return pages[path].map { ($0, extraHeaders[path] ?? "", statusLines[path] ?? "200 OK") }
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if isComplete || error != nil {
                    connection.cancel()
                } else {
                    self.receive(on: connection, buffer: buffer)
                }
                return
            }
            let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
            let requestLine = head.split(separator: " ")
            // Used as an HTTP proxy (see `PCodeBrowserProfileTrustTests.proxiedTab`): a CONNECT
            // opens a tunnel and the real request follows on the same connection.
            if requestLine.first == "CONNECT" {
                let rest = Data(buffer[end.upperBound...])
                connection.send(
                    content: Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8),
                    completion: .contentProcessed { _ in self.receive(on: connection, buffer: rest) }
                )
                return
            }
            var target = requestLine.dropFirst().first.map(String.init) ?? "/"
            // An absolute-form target (`http://host/path`) from a plain proxy request.
            if let absolute = URL(string: target), absolute.scheme != nil {
                target = absolute.path.isEmpty ? "/" : absolute.path
            }
            let path = String(target.split(separator: "?").first ?? "/")
            let page = self.page(path)
            let body = Data((page?.html ?? "not found").utf8)
            let status = page?.status ?? "404 Not Found"
            let extra = (page?.headers ?? "").isEmpty ? "" : page!.headers + "\r\n"
            var response = Data(
                "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\n\(extra)Content-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8
            )
            response.append(body)
            connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
