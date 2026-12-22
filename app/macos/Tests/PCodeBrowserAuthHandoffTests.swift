import Foundation
import Testing
import WebKit
@testable import Pcode

@MainActor
struct PCodeBrowserAuthHandoffTests {
    /// What the banner does: show the preview, then Allow that preview if the person agrees.
    private func review(_ boundary: PCodeBrowserAuthHandoff, _ page: PCodeBrowserTab, confirm: (String) -> Bool) async {
        await boundary.prepare(page)
        guard let preview = boundary.preview, confirm(preview.text) else { return }
        await boundary.allow(preview.id)
    }

    private func waitForReview(_ page: PCodeBrowserTab) async throws {
        for _ in 0..<100 {
            if await page.isSafeForSignedInRead() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        Issue.record("Fixture did not reach a stable document")
    }

    @Test func sharedProfileRequiresApprovalEvenAfterReopening() async throws {
        guard #available(macOS 15.4, *) else { return }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = PCodeBrowserExtensionTests.makeDefaults()
        let settings = PCodeBrowserSettingsStore(defaults: defaults, approvalDirectory: root)
        let profile = try #require(settings.addProfile(name: "Fixture"))
        defer { settings.deleteProfile(profile.id) }
        let history = PCodeBrowserProfileTrustTests.makeHistory()
        let store = PCodeInspectorBrowserStore(settings: settings, history: history)
        let sibling = PCodeInspectorBrowserStore(settings: settings, history: history)
        defer { store.teardown(); sibling.teardown() }
        let tab = store.newTab(profileID: profile.id)
        let other = sibling.newTab(profileID: profile.id)
        #expect(!settings.requiresPageApproval(profile.id))
        await other.withAgentActionLock {
            #expect(PCodeBitwardenSession.Sites(sharing: tab) == nil)
        }
        #expect(!settings.requiresPageApproval(profile.id))
        let sites = try #require(PCodeBitwardenSession.Sites(sharing: tab))
        #expect(settings.profile(id: profile.id)?.allowAgent == true)
        #expect(sites.valid && sites.scoped)
        #expect(PCodeBrowserSettingsStore(defaults: defaults, approvalDirectory: root).requiresPageApproval(profile.id))
        #expect(!settings.requiresPageApproval(PCodeBrowserProfile.defaultID))
        let base = "https://fixture.invalid"
        let request = Task { @MainActor in
            let result = await store.performRPCAction("navigate", params: ["tab_id": tab.id.uuidString, "url": base + "/login?callback=private"])
            return result["elements"] as? String
        }
        defer { request.cancel(); settings.loginBoundary?.stop() }
        for _ in 0..<100 where settings.loginBoundary == nil { try await Task.sleep(for: .milliseconds(10)) }
        let boundary = try #require(settings.loginBoundary)
        #expect(boundary.origin.absoluteString == base + "/")
        // A precautionary pause leads with review, not sign-in: the user is usually signed in.
        #expect(!boundary.loginDetected)
        #expect(!tab.hasWebView)
        let vaultID = UUID()
        let protected = try PCodeBitwardenSession(profile: vaultID, sites: sites, prompter: { _ in false })
        defer { protected.close() }
        #expect(protected.store.activeTab.dataStore === tab.dataStore)
        #expect(protected.store.settings.bitwardenStore !== tab.dataStore)
        boundary.destination = protected.store
        await review(boundary, protected.store.activeTab) { _ in Issue.record("Offered extension view"); return true }
        let url = try #require(URL(string: base + "/home"))
        #expect(!boundary.allowsReviewLoad(URLRequest(url: URL(string: "https://other.invalid/")!)))
        #expect(!boundary.allowsReviewLoad(URLRequest(url: URL(string: base + "/callback?code=private")!)))
        var post = URLRequest(url: url)
        post.httpMethod = "POST"
        #expect(!boundary.allowsReviewLoad(post))
        #expect(boundary.allowsReviewLoad(URLRequest(url: url)))
        let clean = try #require(boundary.makeReviewBrowser(at: url))
        defer { clean.teardown() }
        protected.close()
        await PCodeBitwardenBrowser.clearStorage(vaultID)
        boundary.destination = clean
        let page = clean.activeTab
        #expect(page.dataStore === other.dataStore)
        #expect(page.webView.configuration.webExtensionController == nil)
        #expect(!page.webView.isInspectable)
        let html = "<button type=button onclick='window.count++'>Expand</button><script>window.count=0</script>"
        try await PCodeBrowserProfileTrustTests.loadAsUser(page, html, base: url.absoluteString)
        try await waitForReview(page)
        await review(boundary, page) { $0.contains("Expand") }
        try #require(boundary.sharing)
        let text = try #require(await request.value)
        let ref = String(try #require(text.split(separator: " ").first))
        #expect(ref.hasPrefix("@e"))
        let click = ["ref": ref, "tab_id": tab.id.uuidString]
        _ = try await page.webView.evaluateJavaScript("document.body.insertAdjacentHTML('beforeend','<p>Unreviewed change</p>')")
        for direction in ["down", "up"] {
            let scroll = await store.performRPCAction("scroll", params: ["direction": direction])
            #expect(scroll["ok"] as? Bool == true && boundary.sharing)
        }
        let fixed = await store.performRPCAction("snapshot", params: [:])
        #expect(fixed["elements"] as? String == text)
        boundary.confirmAction = { _ in Issue.record("Unexpected click prompt"); return false }
        let grant = PCodeBrowserAssistantGrant(tabIDs: [tab.id])
        let unauthorized = await store.performAssistantAction("click", params: click, grant: grant)
        #expect(unauthorized["blocked"] as? Bool == true)
        for action in ["snapshot", "screenshot", "press", "fill_form", "click", "network", "tabs", "new_tab"] {
            let result = await sibling.performRPCAction(action, params: click)
            #expect(result["blocked"] as? Bool == true)
        }
        for action in ["screenshot", "press", "type", "click_at", "fill_form", "navigate", "console_logs"] {
            let result = await store.performRPCAction(action, params: click)
            #expect(result["blocked"] as? Bool == true)
        }
        boundary.confirmAction = { $0.contains("Expand") }
        let clicked = await store.performRPCAction("click", params: click)
        #expect(clicked["ok"] as? Bool == true)
        #expect(!boundary.sharing)
        let replay = await store.performRPCAction("click", params: click)
        #expect(replay["blocked"] as? Bool == true)
        let count = try await page.webView.evaluateJavaScript("window.count") as? Int
        #expect(count == 1)
        // A signed-in SPA adds an editor, then expires without navigating.
        _ = try await page.webView.evaluateJavaScript("document.body.innerHTML = '<textarea aria-label=Comment></textarea>'")
        await review(boundary, page) { $0.contains("[text] Comment") }
        let snapshot = await store.performRPCAction("snapshot", params: [:])
        let fields = try #require(snapshot["elements"] as? String)
        let editor = String(try #require(fields.split(separator: " ").first))
        boundary.confirmAction = { $0.contains("Comment") && $0.contains("Review draft") }
        let edit = await store.performRPCAction("type", params: ["ref": editor, "text": "Review draft", "submit": false])
        #expect(edit["ok"] as? Bool == true && !boundary.sharing)
        _ = try await page.webView.evaluateJavaScript("document.body.innerHTML = '<p>Agenda</p>'")
        await review(boundary, page) { $0.contains("Agenda") }
        try #require(boundary.sharing)
        _ = try await page.webView.evaluateJavaScript("document.body.insertAdjacentHTML('afterbegin','<input autocomplete=one-time-code>')")
        let expired = await store.performRPCAction("snapshot", params: [:])
        #expect(expired["blocked"] as? Bool == true && !boundary.sharing)
        _ = try await page.webView.evaluateJavaScript("document.querySelector('input').remove()")
        await review(boundary, page) { _ in true }
        try #require(boundary.sharing)
        // A manual sign-in in a sibling pane invalidates the fixed preview.
        // Finishing that sign-in must not resume a grant or stop this handoff.
        try #require(PCodeBitwardenBrowser.shared.beginSignIn(from: other))
        #expect(!boundary.sharing && boundary.current && settings.manualSignIn)
        await review(boundary, page) { _ in Issue.record("Offered review during sibling authentication"); return true }
        PCodeBitwardenBrowser.shared.end(sourceID: other.id)
        #expect(!settings.manualSignIn && settings.loginPaused && boundary.current && !boundary.sharing)
        let stale = await store.performRPCAction("snapshot", params: [:])
        #expect(stale["blocked"] as? Bool == true)
        await review(boundary, page) { _ in true }
        try #require(boundary.sharing)
        let alternate = store.newTab()
        #expect(!boundary.sharing && boundary.current)
        let hidden = await store.performRPCAction("snapshot", params: [:])
        #expect(hidden["blocked"] as? Bool == true)
        store.selectTab(tab.id)
        await review(boundary, page) { _ in
            store.selectTab(alternate.id)
            store.selectTab(tab.id)
            return true
        }
        #expect(!boundary.sharing)
        await review(boundary, page) { _ in true }
        try #require(boundary.sharing)
        settings.setAllowAgent(false, forProfile: profile.id)
        let revoked = await store.performRPCAction("snapshot", params: [:])
        #expect(revoked["ok"] as? Bool == false)
        #expect(settings.loginBoundary == nil)
        settings.setAllowAgent(true, forProfile: profile.id)
        let direct = await other.performAgentAction("snapshot", params: [:])
        #expect(direct["blocked"] as? Bool == true)
        let shot = await sibling.performRPCAction("screenshot", params: ["tab_id": other.id.uuidString])
        #expect(shot["blocked"] as? Bool == true)
    }

    @Test func failedProtectionWriteCannotEnableSharing() throws {
        guard #available(macOS 15.4, *) else { return }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let settings = PCodeBrowserSettingsStore(defaults: PCodeBrowserExtensionTests.makeDefaults(), approvalDirectory: file)
        let store = PCodeInspectorBrowserStore(settings: settings, history: PCodeBrowserProfileTrustTests.makeHistory())
        defer { store.teardown() }
        #expect(PCodeBitwardenSession.Sites(sharing: store.activeTab) == nil)
        #expect(store.profile(for: store.activeTab).allowAgent)
    }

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
            await review(boundary, page) { _ in Issue.record("Off-origin or intermediate page offered"); return true }
            #expect(!boundary.sharing)
        }
        try await PCodeBrowserProfileTrustTests.loadAsUser(page, "<p>Account overview</p><form>Excluded</form>", base: base + "/home")
        try await waitForReview(page)
        await review(boundary, page) { _ in false }
        #expect(!boundary.sharing)
        await review(boundary, page) { $0 == "Account overview" }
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

    @Test func anotherOwnersLoginDoesNotMaskOrCreatePaneConsent() {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let history = PCodeBrowserProfileTrustTests.makeHistory()
        let store = PCodeInspectorBrowserStore(settings: settings, history: history)
        let pane = PCodeInspectorBrowserStore(requiresTabConsent: true, settings: settings, history: history)
        defer { store.teardown(); pane.teardown() }
        let shared = pane.activeTab
        let refused = pane.newTab()
        pane.setAgentAllowed(true, for: shared)
        #expect(pane.isAgentAllowed(shared))
        let boundary = PCodeBrowserAuthHandoff(store: store, source: store.activeTab,
                                               origin: URL(string: "https://fixture.invalid/")!, request: UUID())
        boundary.start()
        pane.stopPaneSharing()
        pane.setAgentAllowed(true, for: refused)
        #expect(settings.loginBoundary === boundary)
        boundary.stop()
        #expect(!pane.isAgentAllowed(shared))
        #expect(!pane.isAgentAllowed(refused))
    }

    /// Regression: choosing Done (or Cancel) on a page-approval request answered the waiting
    /// agent with "Tab unavailable for agent control.", which read as agent control being off.
    @Test func endingPageApprovalUnsharedDoesNotBlameAgentControl() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = PCodeBrowserSettingsStore(defaults: PCodeBrowserExtensionTests.makeDefaults(), approvalDirectory: root)
        let profile = try #require(settings.addProfile(name: "Fixture"))
        defer { settings.deleteProfile(profile.id) }
        let store = PCodeInspectorBrowserStore(settings: settings, history: PCodeBrowserProfileTrustTests.makeHistory())
        defer { store.teardown() }
        let tab = store.newTab(profileID: profile.id)
        #expect(settings.requirePageApproval(for: tab))
        let request = Task { @MainActor in
            await store.performRPCAction("navigate", params: ["tab_id": tab.id.uuidString, "url": "https://fixture.invalid/benefits"])
        }
        defer { request.cancel(); settings.loginBoundary?.stop() }
        for _ in 0..<100 where settings.loginBoundary == nil { try await Task.sleep(for: .milliseconds(10)) }
        let boundary = try #require(settings.loginBoundary)
        // The person sees the page that was asked for, not only the site it's on.
        #expect(boundary.requestedAddress == "https://fixture.invalid/benefits")
        store.cancelHumanHandoff(tabID: tab.id)
        let result = await request.value
        #expect(result["ok"] as? Bool == false)
        let error = result["error"] as? String ?? ""
        #expect(error.contains("without allowing it"), "\(error)")
        #expect(!error.contains("Tab unavailable"), "\(error)")
        #expect(error.contains("Agent control is still on"), "\(error)")
        #expect(store.agentBlockedError(for: tab) == nil)
        #expect(store.isAgentAllowed(tab))

        // A stop that does revoke access (profile switched off) must still say so.
        let revoked = Task { @MainActor in
            await store.performRPCAction("navigate", params: ["tab_id": tab.id.uuidString, "url": "https://fixture.invalid/benefits"])
        }
        defer { revoked.cancel() }
        for _ in 0..<100 where settings.loginBoundary == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(settings.loginBoundary != nil)
        settings.setAllowAgent(false, forProfile: profile.id)
        let denied = await revoked.value
        #expect(denied["error"] as? String == "Tab unavailable for agent control.")
    }

    /// Regression: every unshared ending claimed the user "chose Done or Cancel", even when a
    /// settings or tab change had closed the request.
    @Test func onlyARefusalIsReportedAsOne() {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let store = PCodeInspectorBrowserStore(settings: settings, history: PCodeBrowserProfileTrustTests.makeHistory())
        defer { store.teardown() }
        func request() -> PCodeBrowserAuthHandoff {
            let boundary = PCodeBrowserAuthHandoff(
                store: store, source: store.activeTab, origin: URL(string: "https://fixture.invalid/")!, request: UUID(),
                requested: URL(string: "https://fixture.invalid/project/overview?code=private#token")!)
            boundary.start()
            return boundary
        }
        let closed = request()
        #expect(closed.requestedAddress == "https://fixture.invalid/project/overview")
        closed.stop()
        #expect(!closed.declined)
        let refused = request()
        store.cancelHumanHandoff(tabID: store.activeTab.id)
        #expect(refused.declined)
        let error = PCodeBrowserAuthHandoff.ended(declined: false)["error"] as? String ?? ""
        #expect(error.contains("before the user answered") && !error.contains("without allowing"))
    }

    /// Regression: approving took a button, a modal and a second button. The preview is now ready
    /// beside a single Allow, which shares exactly what was on show.
    @Test func previewSettlesByItselfAndAllowSharesExactlyThat() async throws {
        let defaults = PCodeBrowserExtensionTests.makeDefaults()
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let history = PCodeBrowserProfileTrustTests.makeHistory()
        let store = PCodeInspectorBrowserStore(settings: settings, history: history)
        let destination = PCodeInspectorBrowserStore(
            supportsAgent: false, settings: PCodeBrowserSettingsStore(defaults: defaults, isolatedBitwarden: true), history: history)
        defer { store.teardown(); destination.teardown() }
        let base = "https://fixture.invalid"
        let boundary = PCodeBrowserAuthHandoff(
            store: store, source: store.activeTab, origin: URL(string: base + "/")!, request: UUID())
        boundary.start()
        defer { boundary.stop() }
        boundary.destination = destination
        let page = destination.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(page, "<p id=t>Billing overview</p>", base: base + "/home")
        try await waitForReview(page)
        let watching = Task { @MainActor in await boundary.watch(page, includeOffscreen: false) }
        defer { watching.cancel() }
        func settled() async throws -> PCodeBrowserAuthHandoff.Preview {
            for _ in 0..<200 {
                if let preview = boundary.preview, preview.settled { return preview }
                try await Task.sleep(for: .milliseconds(25))
            }
            return try #require(nil as PCodeBrowserAuthHandoff.Preview?)
        }
        let first = try await settled()
        #expect(first.text == "Billing overview")
        #expect(!boundary.sharing, "Showing a preview must never share it")

        // A refreshed preview replaces the old one, which can no longer be allowed.
        _ = try await page.webView.evaluateJavaScript("document.getElementById('t').textContent = 'Total due'")
        boundary.refreshPreview()
        let second = try await settled()
        #expect(second.text == "Total due")
        await boundary.allow(first.id)
        #expect(!boundary.sharing)

        // Later changes aren't shared: only the text beside the button is.
        _ = try await page.webView.evaluateJavaScript("document.getElementById('t').textContent = 'Card 4242'")
        await boundary.allow(second.id)
        try #require(boundary.sharing)
        let shared = await boundary.result(for: store, action: "snapshot", params: [:])
        #expect(shared["elements"] as? String == "Total due")
        // Access lasts for the agent's next call too.
        let again = await store.performRPCAction("snapshot", params: [:])
        #expect(again["elements"] as? String == "Total due")
    }

    /// One Allow on the request covers the address it named, once, and only if it passes the
    /// same check. Anything else falls back to asking with the text in view.
    @Test func allowOnTheRequestSharesOnlyThatPage() async throws {
        let base = "https://fixture.invalid"
        let billing = URL(string: base + "/project/example/services/billing/overview")!
        func arrive(_ html: String, at address: String, expectShared: Bool) async throws {
            let settings = PCodeBrowserProfileTrustTests.makeSettings()
            let history = PCodeBrowserProfileTrustTests.makeHistory()
            let store = PCodeInspectorBrowserStore(settings: settings, history: history)
            let destination = PCodeInspectorBrowserStore(
                supportsAgent: false,
                settings: PCodeBrowserSettingsStore(defaults: PCodeBrowserExtensionTests.makeDefaults(), isolatedBitwarden: true),
                history: history)
            defer { store.teardown(); destination.teardown() }
            let boundary = PCodeBrowserAuthHandoff(
                store: store, source: store.activeTab, origin: URL(string: base + "/")!, request: UUID(),
                requested: billing, loginDetected: false)
            #expect(boundary.suggestedPage == billing)
            boundary.start()
            defer { boundary.stop() }
            boundary.show(destination, allowing: billing)
            #expect(boundary.arriving)
            let page = destination.activeTab
            let watching = Task { @MainActor in await boundary.watch(page, includeOffscreen: false) }
            defer { watching.cancel() }
            try await PCodeBrowserProfileTrustTests.loadAsUser(page, html, base: address)
            for _ in 0..<240 where !boundary.sharing { try await Task.sleep(for: .milliseconds(25)) }
            #expect(boundary.sharing == expectShared, "\(address) \(html)")
            #expect(!boundary.arriving)
            if address.hasSuffix("/home") { #expect(boundary.problem?.contains("different page") == true) }
            guard !expectShared else {
                let shared = await boundary.result(for: store, action: "snapshot", params: [:])
                #expect(shared["elements"] as? String == "Total due")
                return
            }
            // Reaching the page later doesn't revive the earlier click.
            try await PCodeBrowserProfileTrustTests.loadAsUser(page, "<p>Total due</p>", base: billing.absoluteString)
            for _ in 0..<160 where boundary.preview?.settled != true { try await Task.sleep(for: .milliseconds(25)) }
            try await Task.sleep(for: .seconds(3))
            #expect(boundary.preview?.text == "Total due" && !boundary.sharing)
        }
        try await arrive("<p>Total due</p>", at: billing.absoluteString, expectShared: true)
        try await arrive("<p>Home</p>", at: base + "/home", expectShared: false)
        try await arrive("<input type=password>", at: billing.absoluteString, expectShared: false)
    }

    /// The same one click through the real review browser, whose page also carries controls.
    @Test func allowOnTheRequestWorksInTheReviewBrowser() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = PCodeBrowserSettingsStore(defaults: PCodeBrowserExtensionTests.makeDefaults(), approvalDirectory: root)
        let profile = try #require(settings.addProfile(name: "Fixture"))
        defer { settings.deleteProfile(profile.id) }
        let store = PCodeInspectorBrowserStore(settings: settings, history: PCodeBrowserProfileTrustTests.makeHistory())
        defer { store.teardown() }
        let tab = store.newTab(profileID: profile.id)
        #expect(settings.requirePageApproval(for: tab))
        let address = "https://fixture.invalid/project/example/services/billing/overview"
        let request = Task { @MainActor in
            let result = await store.performRPCAction("navigate", params: ["tab_id": tab.id.uuidString, "url": address])
            return result["elements"] as? String
        }
        defer { request.cancel(); settings.loginBoundary?.stop() }
        for _ in 0..<100 where settings.loginBoundary == nil { try await Task.sleep(for: .milliseconds(10)) }
        let boundary = try #require(settings.loginBoundary)
        let billing = try #require(boundary.suggestedPage)
        let clean = try #require(boundary.makeReviewBrowser(at: billing))
        defer { clean.teardown() }
        boundary.show(clean, allowing: billing)
        let page = clean.activeTab
        let watching = Task { @MainActor in await boundary.watch(page, includeOffscreen: false) }
        defer { watching.cancel() }
        try await PCodeBrowserProfileTrustTests.loadAsUser(
            page, "<h1>Billing overview</h1><button type=button>Expand</button>", base: address)
        for _ in 0..<320 where !boundary.sharing { try await Task.sleep(for: .milliseconds(25)) }
        try #require(boundary.sharing, "\(boundary.problem ?? "no problem") \(String(describing: boundary.preview))")
        let text = try #require(await request.value)
        #expect(text.contains("Billing overview") && text.contains("Expand"))
        let again = await store.performRPCAction("snapshot", params: [:])
        #expect(again["elements"] as? String == text)
    }

    /// Regression: signed out, the site redirects to sign-in, which the review doesn't follow.
    /// Nothing loads and WebKit reports no error, so the banner said "Reading the page…" forever.
    @Test func aBlockedRedirectSaysSoAndDropsTheAllow() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = PCodeBrowserSettingsStore(defaults: PCodeBrowserExtensionTests.makeDefaults(), approvalDirectory: root)
        let profile = try #require(settings.addProfile(name: "Fixture"))
        defer { settings.deleteProfile(profile.id) }
        let store = PCodeInspectorBrowserStore(settings: settings, history: PCodeBrowserProfileTrustTests.makeHistory())
        defer { store.teardown() }
        let tab = store.newTab(profileID: profile.id)
        #expect(settings.requirePageApproval(for: tab))
        let billing = URL(string: "https://fixture.invalid/billing")!
        let boundary = PCodeBrowserAuthHandoff(
            store: store, source: tab, origin: URL(string: "https://fixture.invalid/")!, request: UUID(),
            requested: billing, loginDetected: false)
        boundary.start()
        defer { boundary.stop() }
        let clean = try #require(boundary.makeReviewBrowser(at: billing))
        defer { clean.teardown() }
        boundary.show(clean, allowing: billing)
        let page = clean.activeTab
        page.open(URL(string: "https://fixture.invalid/login?next=/billing")!)
        let watching = Task { @MainActor in await boundary.watch(page, includeOffscreen: false) }
        defer { watching.cancel() }
        for _ in 0..<200 where boundary.problem == nil { try await Task.sleep(for: .milliseconds(25)) }
        #expect(boundary.problem?.contains("Sign in again") == true)
        #expect(!boundary.sharing)
        // Starting over clears the old message, or it would replace the sign-in instruction.
        boundary.discardReview()
        #expect(boundary.problem == nil && boundary.destination == nil)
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

    @Test func globalLoginPauseDoesNotMarkUnrelatedSessionsPaused() {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let history = PCodeBrowserProfileTrustTests.makeHistory()
        let signInStore = PCodeInspectorBrowserStore(settings: settings, history: history)
        let unrelatedSession = PCodeInspectorBrowserStore(settings: settings, history: history)
        defer { signInStore.teardown(); unrelatedSession.teardown() }

        let signInTab = signInStore.activeTab
        let blankTab = unrelatedSession.activeTab
        #expect(blankTab.isPristineBlank)
        #expect(!unrelatedSession.hasAnyTabPaused)

        // Manual Bitwarden sign-in on one tab blocks agent access everywhere,
        // but must not mark unrelated sessions paused or non-pristine.
        settings.setManualSignIn(true, source: signInTab.id)
        #expect(settings.loginPaused)
        #expect(blankTab.isAgentBlocked)
        #expect(signInTab.isLocallyPausedOrWaiting)
        #expect(signInStore.hasAnyTabPaused)
        #expect(!blankTab.isLocallyPausedOrWaiting)
        #expect(!unrelatedSession.hasAnyTabPaused)
        #expect(blankTab.isPristineBlank)
        #expect(unrelatedSession.isPristineBlank)

        settings.setManualSignIn(false, source: signInTab.id)
        #expect(!settings.loginPaused)
        #expect(!signInStore.hasAnyTabPaused)

        // A login boundary marks only its owning tab/store paused while still blocking
        // agent access on unrelated stores.
        let boundary = PCodeBrowserAuthHandoff(
            store: signInStore, source: signInTab,
            origin: URL(string: "https://fixture.invalid/")!, request: UUID()
        )
        boundary.start()
        #expect(settings.loginPaused)
        #expect(blankTab.isAgentBlocked)
        #expect(signInTab.isLocallyPausedOrWaiting)
        #expect(signInStore.hasAnyTabPaused)
        #expect(!blankTab.isLocallyPausedOrWaiting)
        #expect(!unrelatedSession.hasAnyTabPaused)
        #expect(blankTab.isPristineBlank)

        // Cancelling handoff through the store stops the login boundary cleanly.
        signInStore.cancelHumanHandoff(tabID: signInTab.id)
        #expect(settings.loginBoundary == nil)
        #expect(!settings.loginPaused)
        #expect(!signInStore.hasAnyTabPaused)
        #expect(!blankTab.isAgentBlocked)
    }

    @Test func loginBoundaryAndManualSignInClearWhenTabDeallocates() {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let history = PCodeBrowserProfileTrustTests.makeHistory()

        weak var weakTab: PCodeBrowserTab?
        var leakedBoundary: PCodeBrowserAuthHandoff?
        autoreleasepool {
            let store = PCodeInspectorBrowserStore(settings: settings, history: history)
            let tab = store.activeTab
            weakTab = tab
            let boundary = PCodeBrowserAuthHandoff(
                store: store, source: tab,
                origin: URL(string: "https://fixture.invalid/")!, request: UUID()
            )
            boundary.start()
            leakedBoundary = boundary
            #expect(settings.loginBoundary === boundary)
        }
        // Tab deinit stops the boundary it owned even if teardown() was skipped.
        #expect(weakTab == nil)
        #expect(settings.loginBoundary == nil)
        #expect(!settings.loginPaused)
        _ = leakedBoundary

        weak var weakManualTab: PCodeBrowserTab?
        autoreleasepool {
            let tab = PCodeBrowserTab(history: history, settings: settings)
            weakManualTab = tab
            settings.setManualSignIn(true, source: tab.id)
            #expect(settings.manualSignIn)
        }
        #expect(weakManualTab == nil)
        #expect(!settings.manualSignIn)
        #expect(!settings.loginPaused)

        // clearPauseState() and teardown() also release manualSignIn even without a live Bitwarden slot.
        let clearedTab = PCodeBrowserTab(history: history, settings: settings)
        settings.setManualSignIn(true, source: clearedTab.id)
        #expect(settings.manualSignIn)
        clearedTab.clearPauseState()
        #expect(!settings.manualSignIn)
        #expect(!clearedTab.isLocallyPausedOrWaiting)

        let tornDownTab = PCodeBrowserTab(history: history, settings: settings)
        settings.setManualSignIn(true, source: tornDownTab.id)
        #expect(settings.manualSignIn)
        tornDownTab.teardown()
        #expect(!settings.manualSignIn)
        #expect(!tornDownTab.isLocallyPausedOrWaiting)
    }
}
