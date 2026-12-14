import Foundation
import Testing
import WebKit
@testable import Ghostty

struct PCodeBrowserContentBlockingTests {
    // MARK: - Helpers

    private static func makeTempRuleStore() throws -> (WKContentRuleListStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-content-blocking-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = try #require(WKContentRuleListStore(url: dir))
        return (store, dir)
    }

    @MainActor
    private static func waitUntil(
        timeoutSeconds: Double = 15,
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    // MARK: - Rule List Compilation & Caching

    @Test @MainActor
    func bundledRulesAreValidJSONAndCompileInWebKit() async throws {
        let json = PCodeBrowserContentBlockingRules.json
        let data = try #require(json.data(using: .utf8))
        let parsed = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        #expect(parsed.count >= 200)

        // Spot-check key domains and loopback safeguards in the parsed rules.
        let urlFilters = parsed.compactMap { ($0["trigger"] as? [String: Any])?["url-filter"] as? String }
        for expected in [
            "doubleclick\\.net",
            "googlesyndication\\.com",
            "google-analytics\\.com",
            "googletagmanager\\.com",
            "facebook\\.com/tr",
            "scorecardresearch\\.com",
            "adnxs\\.com",
            "taboola\\.com",
            "outbrain\\.com",
            "criteo\\.com",
            "amazon-adsystem\\.com",
            "hotjar\\.com",
            "localhost",
        ] {
            #expect(urlFilters.contains { $0.contains(expected) }, "Missing rule for \(expected)")
        }
        #expect(parsed.contains { ($0["action"] as? [String: Any])?["type"] as? String == "ignore-previous-rules" })

        // Every block rule must require third-party load-type so first-party sites still work.
        for rule in parsed {
            let action = try #require(rule["action"] as? [String: Any])
            let trigger = try #require(rule["trigger"] as? [String: Any])
            let actionType = try #require(action["type"] as? String)
            if actionType == "block" {
                let loadTypes = trigger["load-type"] as? [String]
                #expect(loadTypes == ["third-party"])
            }
        }

        // Compile the full bundled JSON in an isolated WKContentRuleListStore.
        let (store, dir) = try Self.makeTempRuleStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let compiled = try await PCodeBrowserContentBlocker.compile(
            in: store,
            identifier: "test.bundled.v1",
            json: json
        )
        #expect(compiled.identifier == "test.bundled.v1")
    }

    @Test @MainActor
    func blockerCachesByIdentifierVersionAndPrunesOlderVersions() async throws {
        let (store, dir) = try Self.makeTempRuleStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let prefix = "test.pcode.blocker.v"
        let first = PCodeBrowserContentBlocker(
            store: store,
            identifier: "\(prefix)1",
            cleanupPrefix: prefix
        )
        let list1 = try #require(await first.loadRuleList())
        #expect(list1.identifier == "\(prefix)1")
        #expect(first.compileCount == 1)

        // Second instance with the same identifier+version hits WKContentRuleListStore cache without recompiling.
        let cached = PCodeBrowserContentBlocker(
            store: store,
            identifier: "\(prefix)1",
            cleanupPrefix: prefix
        )
        let listCached = try #require(await cached.loadRuleList())
        #expect(listCached.identifier == "\(prefix)1")
        #expect(cached.compileCount == 0)

        // Bumping the version compiles the new list and prunes the stale v1 entry.
        let v2 = PCodeBrowserContentBlocker(
            store: store,
            identifier: "\(prefix)2",
            cleanupPrefix: prefix
        )
        let list2 = try #require(await v2.loadRuleList())
        #expect(list2.identifier == "\(prefix)2")
        #expect(v2.compileCount == 1)

        let remainingIDs: [String] = await withCheckedContinuation { cont in
            store.getAvailableContentRuleListIdentifiers { ids in
                cont.resume(returning: ids ?? [])
            }
        }
        #expect(remainingIDs.contains("\(prefix)2"))
        #expect(!remainingIDs.contains("\(prefix)1"))
    }

    // MARK: - Allowlist & Loopback Logic

    @Test func allowlistNormalizationAndMatching() {
        #expect(PCodeBrowserContentBlocking.normalizedSiteHost("https://WWW.Example.com:8443/article?x=1") == "example.com")
        #expect(PCodeBrowserContentBlocking.normalizedSiteHost("*.sub.example.com.") == "sub.example.com")
        #expect(PCodeBrowserContentBlocking.normalizedSiteHost("www.co.uk") == "www.co.uk")
        #expect(PCodeBrowserContentBlocking.normalizedSiteHost("www.vercel.app") == "www.vercel.app")
        #expect(PCodeBrowserContentBlocking.normalizedSiteHost("co.uk") == nil)
        #expect(PCodeBrowserContentBlocking.normalizedSiteHost("com") == nil)
        #expect(PCodeBrowserContentBlocking.normalizedSiteHost("localhost") == nil)
        #expect(PCodeBrowserContentBlocking.normalizedSiteHost("127.0.0.1") == nil)
        #expect(PCodeBrowserContentBlocking.normalizedSiteHost("[::1]") == nil)
        #expect(PCodeBrowserContentBlocking.normalizedSiteHost("192.168.1.5:8080") == "192.168.1.5")

        let policy = PCodeBrowserContentBlocking(
            enabled: true,
            allowlistedHosts: ["www.Example.com", "192.168.1.5", "vercel.app"]
        )
        #expect(policy.allowlistedHosts == ["example.com", "192.168.1.5", "vercel.app"])

        // Exact and subdomain match; lookalikes do not match.
        #expect(policy.isAllowlisted(host: "example.com"))
        #expect(policy.isAllowlisted(host: "www.example.com"))
        #expect(policy.isAllowlisted(host: "news.example.com"))
        #expect(!policy.isAllowlisted(host: "evil-example.com"))
        #expect(!policy.isAllowlisted(host: "example.com.evil.net"))

        // IP literals match only exactly.
        #expect(policy.isAllowlisted(host: "192.168.1.5"))
        #expect(!policy.isAllowlisted(host: "192.168.1.50"))

        // Bare shared-hosting suffix matches only itself, not other tenants.
        #expect(policy.isAllowlisted(host: "vercel.app"))
        #expect(!policy.isAllowlisted(host: "other-tenant.vercel.app"))
    }

    @Test func loopbackPagesAreNeverBlocked() {
        let policy = PCodeBrowserContentBlocking(enabled: true, allowlistedHosts: [])

        for raw in [
            "http://localhost:3000/app",
            "http://api.localhost:8080/",
            "http://127.0.0.1:5173/",
            "http://127.0.1.1:8000/test",
            "http://[::1]:3000/",
            "http://[::ffff:127.0.0.1]:8080/",
            "http://[::ffff:7f00:1]:8080/",
            "blob:http://localhost:3000/abc-123",
        ] {
            let url = URL(string: raw)!
            #expect(PCodeBrowserContentBlocking.isLoopbackURL(url))
            #expect(!policy.shouldBlock(url: url))
            #expect(PCodeBrowserContentBlocking.siteHost(for: url) == nil)
        }

        // Non-loopback sites are blocked when enabled unless allowlisted.
        for raw in [
            "https://example.com/",
            "https://localhost.evil.com/",
            "http://192.168.1.10:3000/",
        ] {
            let url = URL(string: raw)!
            #expect(!PCodeBrowserContentBlocking.isLoopbackURL(url))
            #expect(policy.shouldBlock(url: url))
            #expect(PCodeBrowserContentBlocking.siteHost(for: url) != nil)
        }
    }

    @Test @MainActor
    func settingsDefaultEnabledAndPersistAllowlist() throws {
        let scratch = PCodeScratchDefaults("content-blocking-settings")
        defer { scratch.remove() }

        // Legacy settings JSON without `contentBlocking` defaults to enabled with empty allowlist.
        let legacyJSON = #"{"openLinksIn":"system"}"#.data(using: .utf8)!
        let decodedLegacy = try JSONDecoder().decode(PCodeBrowserSettings.self, from: legacyJSON)
        #expect(decodedLegacy.contentBlocking.enabled == true)
        #expect(decodedLegacy.contentBlocking.allowlistedHosts.isEmpty)

        let store = PCodeBrowserSettingsStore(defaults: scratch.defaults)
        #expect(store.contentBlocking.enabled == true)
        #expect(store.contentBlocking.allowlistedHosts.isEmpty)

        #expect(store.addContentBlockingAllowlist("https://www.nytimes.com/section/tech"))
        #expect(!store.addContentBlockingAllowlist("localhost"))
        store.setContentBlockingEnabled(false)

        // Reload from the same UserDefaults and confirm persistence.
        let reloaded = PCodeBrowserSettingsStore(defaults: scratch.defaults)
        #expect(reloaded.contentBlocking.enabled == false)
        #expect(reloaded.contentBlocking.allowlistedHosts == ["nytimes.com"])

        // Re-enabling a subdomain removes the parent allowlist entry covering it.
        reloaded.setContentBlockingEnabled(true)
        #expect(reloaded.setContentBlockingDisabled(false, forSite: URL(string: "https://cooking.nytimes.com/recipes")!))
        #expect(reloaded.contentBlocking.allowlistedHosts.isEmpty)
    }

    // MARK: - Tab Attachment, Async Compile & Toggle Reloads

    @Test @MainActor
    func tabCreatedBeforeCompileReceivesRuleListOnceReady() async throws {
        let scratch = PCodeScratchDefaults("content-blocking-pending-tab")
        defer { scratch.remove() }
        let (ruleStore, dir) = try Self.makeTempRuleStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let settings = PCodeBrowserSettingsStore(defaults: scratch.defaults)
        let blocker = PCodeBrowserContentBlocker(
            store: ruleStore,
            identifier: "test.pending.v1",
            cleanupPrefix: nil,
            rulesJSONProvider: {
                _ = gate.wait(timeout: .now() + 15)
                return PCodeBrowserContentBlockingRules.json
            }
        )
        let tab = PCodeBrowserTab(
            dataStore: .nonPersistent(),
            settings: settings,
            contentBlocker: blocker
        )
        defer { tab.teardown() }

        // Building the web view triggers async compilation without blocking.
        _ = tab.webView
        #expect(!tab.isContentBlockingActive)

        gate.signal()
        let compiled = await blocker.loadRuleList()
        #expect(compiled != nil)
        #expect(tab.isContentBlockingActive)
        #expect(blocker.compiledRuleList != nil)
    }

    @Test @MainActor
    func togglingSettingAndPerSiteAllowlistAttachesDetachesAndReloadsAffectedTabs() async throws {
        let scratch = PCodeScratchDefaults("content-blocking-toggle")
        defer { scratch.remove() }
        let (ruleStore, dir) = try Self.makeTempRuleStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let settings = PCodeBrowserSettingsStore(defaults: scratch.defaults)
        let blocker = PCodeBrowserContentBlocker(
            store: ruleStore,
            identifier: "test.toggle.v1",
            cleanupPrefix: nil
        )
        _ = try #require(await blocker.loadRuleList())

        let siteTab = PCodeBrowserTab(dataStore: .nonPersistent(), settings: settings, contentBlocker: blocker)
        let otherTab = PCodeBrowserTab(dataStore: .nonPersistent(), settings: settings, contentBlocker: blocker)
        let localhostTab = PCodeBrowserTab(dataStore: .nonPersistent(), settings: settings, contentBlocker: blocker)
        let blankTab = PCodeBrowserTab(dataStore: .nonPersistent(), settings: settings, contentBlocker: blocker)
        defer {
            siteTab.teardown()
            otherTab.teardown()
            localhostTab.teardown()
            blankTab.teardown()
        }

        // Load pages with base URLs so committedURL and webView.url reflect distinct sites.
        siteTab.webView.loadHTMLString("<p>example</p>", baseURL: URL(string: "https://www.example.com/page")!)
        otherTab.webView.loadHTMLString("<p>other</p>", baseURL: URL(string: "https://news.ycombinator.com/")!)
        localhostTab.webView.loadHTMLString("<p>local</p>", baseURL: URL(string: "http://localhost:3000/")!)
        _ = blankTab.webView

        let loaded = await Self.waitUntil {
            siteTab.committedURL?.host == "www.example.com"
                && otherTab.committedURL?.host == "news.ycombinator.com"
                && localhostTab.committedURL?.host == "localhost"
        }
        #expect(loaded)

        // Initially: siteTab, otherTab, and blankTab have blocking attached; localhostTab never does.
        #expect(siteTab.isContentBlockingActive)
        #expect(otherTab.isContentBlockingActive)
        #expect(blankTab.isContentBlockingActive)
        #expect(!localhostTab.isContentBlockingActive)
        #expect(siteTab.contentBlockingSiteHost == "example.com")
        #expect(localhostTab.contentBlockingSiteHost == nil)

        // 1. Disable blocking on siteTab's site: only siteTab detaches and reloads.
        #expect(siteTab.toggleContentBlockingForCurrentSite())
        #expect(siteTab.isContentBlockingDisabledForCurrentSite)
        #expect(!siteTab.isContentBlockingActive)
        #expect(siteTab.contentBlockingReloadCount == 1)
        #expect(otherTab.isContentBlockingActive)
        #expect(otherTab.contentBlockingReloadCount == 0)
        #expect(!localhostTab.isContentBlockingActive)
        #expect(localhostTab.contentBlockingReloadCount == 0)

        // 2. Turn global blocking OFF: otherTab detaches & reloads, blankTab detaches without reload,
        //    already-allowlisted siteTab and localhostTab stay untouched.
        settings.setContentBlockingEnabled(false)
        #expect(!otherTab.isContentBlockingActive)
        #expect(otherTab.contentBlockingReloadCount == 1)
        #expect(!blankTab.isContentBlockingActive)
        #expect(blankTab.contentBlockingReloadCount == 0)
        #expect(!siteTab.isContentBlockingActive)
        #expect(siteTab.contentBlockingReloadCount == 1)
        #expect(!localhostTab.isContentBlockingActive)
        #expect(localhostTab.contentBlockingReloadCount == 0)

        // 3. Turn global blocking back ON: otherTab re-attaches & reloads, blankTab re-attaches without reload,
        //    siteTab remains allowlisted (no reload), localhostTab remains unblocked (no reload).
        settings.setContentBlockingEnabled(true)
        #expect(otherTab.isContentBlockingActive)
        #expect(otherTab.contentBlockingReloadCount == 2)
        #expect(blankTab.isContentBlockingActive)
        #expect(blankTab.contentBlockingReloadCount == 0)
        #expect(!siteTab.isContentBlockingActive)
        #expect(siteTab.contentBlockingReloadCount == 1)
        #expect(!localhostTab.isContentBlockingActive)
        #expect(localhostTab.contentBlockingReloadCount == 0)

        // 4. Re-enable blocking on siteTab's site: siteTab re-attaches & reloads, otherTab unaffected.
        #expect(siteTab.toggleContentBlockingForCurrentSite())
        #expect(!siteTab.isContentBlockingDisabledForCurrentSite)
        #expect(siteTab.isContentBlockingActive)
        #expect(siteTab.contentBlockingReloadCount == 2)
        #expect(otherTab.contentBlockingReloadCount == 2)
    }

    @Test @MainActor
    func enablingFromDisabledStateCompilesAttachesAndReloads() async throws {
        let scratch = PCodeScratchDefaults("content-blocking-late-enable")
        defer { scratch.remove() }
        let (ruleStore, dir) = try Self.makeTempRuleStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let settings = PCodeBrowserSettingsStore(defaults: scratch.defaults)
        settings.setContentBlockingEnabled(false)

        let blocker = PCodeBrowserContentBlocker(
            store: ruleStore,
            identifier: "test.late-enable.v1",
            cleanupPrefix: nil,
            rulesJSONProvider: {
                _ = gate.wait(timeout: .now() + 15)
                return PCodeBrowserContentBlockingRules.json
            }
        )
        let tab = PCodeBrowserTab(dataStore: .nonPersistent(), settings: settings, contentBlocker: blocker)
        defer { tab.teardown() }

        tab.webView.loadHTMLString("<p>page</p>", baseURL: URL(string: "https://example.org/")!)
        let loaded = await Self.waitUntil { tab.committedURL?.host == "example.org" }
        #expect(loaded)
        #expect(!tab.isContentBlockingActive)
        #expect(blocker.compiledRuleList == nil)

        // Turning blocking on starts async compilation, attaches once ready, and reloads the tab.
        settings.setContentBlockingEnabled(true)
        #expect(!tab.isContentBlockingActive)
        gate.signal()
        _ = try #require(await blocker.loadRuleList())
        #expect(tab.isContentBlockingActive)
        #expect(tab.contentBlockingReloadCount == 1)
    }

    @Test @MainActor
    func navigationBetweenAllowlistedLoopbackAndNormalSitesUpdatesAttachment() async throws {
        let scratch = PCodeScratchDefaults("content-blocking-nav")
        defer { scratch.remove() }
        let (ruleStore, dir) = try Self.makeTempRuleStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let settings = PCodeBrowserSettingsStore(defaults: scratch.defaults)
        settings.addContentBlockingAllowlist("allowlisted.example")
        let blocker = PCodeBrowserContentBlocker(
            store: ruleStore,
            identifier: "test.nav.v1",
            cleanupPrefix: nil
        )
        _ = try #require(await blocker.loadRuleList())

        let tab = PCodeBrowserTab(dataStore: .nonPersistent(), settings: settings, contentBlocker: blocker)
        defer { tab.teardown() }

        tab.webView.loadHTMLString("<p>normal</p>", baseURL: URL(string: "https://blocked.example/")!)
        #expect(await Self.waitUntil { tab.committedURL?.host == "blocked.example" })
        #expect(tab.isContentBlockingActive)

        tab.webView.loadHTMLString("<p>allowed</p>", baseURL: URL(string: "https://www.allowlisted.example/")!)
        #expect(await Self.waitUntil { tab.committedURL?.host == "www.allowlisted.example" })
        #expect(!tab.isContentBlockingActive)

        tab.webView.loadHTMLString("<p>local</p>", baseURL: URL(string: "http://127.0.0.1:8080/")!)
        #expect(await Self.waitUntil { tab.committedURL?.host == "127.0.0.1" })
        #expect(!tab.isContentBlockingActive)

        tab.webView.loadHTMLString("<p>back</p>", baseURL: URL(string: "https://blocked.example/2")!)
        #expect(await Self.waitUntil { tab.committedURL?.path == "/2" })
        #expect(tab.isContentBlockingActive)
        // Navigations alone must not trigger spurious settings-toggle reloads.
        #expect(tab.contentBlockingReloadCount == 0)
    }

    @Test @MainActor
    func closedTabDoesNotAttachAfterTeardown() async throws {
        let scratch = PCodeScratchDefaults("content-blocking-teardown")
        defer { scratch.remove() }
        let (ruleStore, dir) = try Self.makeTempRuleStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let settings = PCodeBrowserSettingsStore(defaults: scratch.defaults)
        let blocker = PCodeBrowserContentBlocker(
            store: ruleStore,
            identifier: "test.teardown.v1",
            cleanupPrefix: nil
        )
        let tab = PCodeBrowserTab(dataStore: .nonPersistent(), settings: settings, contentBlocker: blocker)
        _ = tab.webView
        tab.teardown()

        _ = try #require(await blocker.loadRuleList())
        #expect(!tab.isContentBlockingActive)
        settings.setContentBlockingEnabled(false)
        settings.setContentBlockingEnabled(true)
        #expect(!tab.isContentBlockingActive)
        #expect(tab.contentBlockingReloadCount == 0)
    }

    @Test @MainActor
    func wwwSharedHostingSiteDisableMatchesAndDetaches() async throws {
        let scratch = PCodeScratchDefaults("content-blocking-www-shared")
        defer { scratch.remove() }
        let (ruleStore, dir) = try Self.makeTempRuleStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let settings = PCodeBrowserSettingsStore(defaults: scratch.defaults)
        let blocker = PCodeBrowserContentBlocker(
            store: ruleStore,
            identifier: "test.www-shared.v1",
            cleanupPrefix: nil
        )
        _ = try #require(await blocker.loadRuleList())

        let tab = PCodeBrowserTab(dataStore: .nonPersistent(), settings: settings, contentBlocker: blocker)
        defer { tab.teardown() }

        tab.webView.loadHTMLString("<p>vercel</p>", baseURL: URL(string: "https://www.vercel.app/")!)
        #expect(await Self.waitUntil { tab.committedURL?.host == "www.vercel.app" })
        #expect(tab.isContentBlockingActive)
        #expect(tab.contentBlockingSiteHost == "www.vercel.app")
        #expect(!tab.isContentBlockingDisabledForCurrentSite)

        #expect(tab.toggleContentBlockingForCurrentSite())
        #expect(tab.isContentBlockingDisabledForCurrentSite)
        #expect(!tab.isContentBlockingActive)
        #expect(tab.contentBlockingReloadCount == 1)
        // Other tenants on the same shared host must stay blocked.
        #expect(settings.contentBlocking.shouldBlock(url: URL(string: "https://tenant.vercel.app/")!))
    }

    @Test @MainActor
    func targetBlankLinkDoesNotCorruptOpenerBlockingState() async throws {
        let scratch = PCodeScratchDefaults("content-blocking-target-blank")
        defer { scratch.remove() }
        let (ruleStore, dir) = try Self.makeTempRuleStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let settings = PCodeBrowserSettingsStore(defaults: scratch.defaults)
        settings.addContentBlockingAllowlist("allowlisted.example")
        let blocker = PCodeBrowserContentBlocker(
            store: ruleStore,
            identifier: "test.target-blank.v1",
            cleanupPrefix: nil
        )
        _ = try #require(await blocker.loadRuleList())

        let tab = PCodeBrowserTab(dataStore: .nonPersistent(), settings: settings, contentBlocker: blocker)
        defer { tab.teardown() }

        // Open an allowlisted page containing a target="_blank" link to a non-allowlisted site.
        tab.webView.loadHTMLString(
            #"<a id="lnk" target="_blank" href="https://other.example/">open</a>"#,
            baseURL: URL(string: "https://allowlisted.example/")!
        )
        #expect(await Self.waitUntil { tab.committedURL?.host == "allowlisted.example" })
        #expect(!tab.isContentBlockingActive)

        let childTab = PCodeBrowserTab(dataStore: .nonPersistent(), settings: settings, contentBlocker: blocker)
        defer { childTab.teardown() }
        var openedInNewTab = false
        tab.openInNewTab = { config in
            openedInNewTab = true
            return childTab.makeOpenedWebView(config)
        }
        _ = try? await tab.webView.callAsyncJavaScript(
            "document.getElementById('lnk').click(); return true;",
            contentWorld: .page
        )
        #expect(await Self.waitUntil(timeoutSeconds: 2) { openedInNewTab })

        // Opener stayed on allowlisted.example and must remain detached, while the new tab gets blocking.
        #expect(tab.committedURL?.host == "allowlisted.example")
        #expect(!tab.isContentBlockingActive)
        #expect(childTab.isContentBlockingActive)
    }

    @Test @MainActor
    func failedProvisionalNavigationRestoresCommittedBlockingState() async throws {
        let scratch = PCodeScratchDefaults("content-blocking-failed-nav")
        defer { scratch.remove() }
        let (ruleStore, dir) = try Self.makeTempRuleStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let settings = PCodeBrowserSettingsStore(defaults: scratch.defaults)
        let blocker = PCodeBrowserContentBlocker(
            store: ruleStore,
            identifier: "test.failed-nav.v1",
            cleanupPrefix: nil
        )
        _ = try #require(await blocker.loadRuleList())

        let tab = PCodeBrowserTab(dataStore: .nonPersistent(), settings: settings, contentBlocker: blocker)
        defer { tab.teardown() }

        tab.webView.loadHTMLString("<p>normal</p>", baseURL: URL(string: "https://blocked.example/")!)
        #expect(await Self.waitUntil { tab.committedURL?.host == "blocked.example" })
        #expect(tab.isContentBlockingActive)

        // Start a navigation to an unreachable loopback port that will fail provisionally.
        tab.webView.load(URLRequest(url: URL(string: "http://127.0.0.1:1/")!))
        let settled = await Self.waitUntil { !tab.webView.isLoading && tab.isContentBlockingActive }
        #expect(settled)
        #expect(tab.committedURL?.host == "blocked.example")
        #expect(tab.isContentBlockingActive)
    }

    @Test @MainActor
    func disablingBeforeInitialCompileDoesNotReload() async throws {
        let scratch = PCodeScratchDefaults("content-blocking-disable-early")
        defer { scratch.remove() }
        let (ruleStore, dir) = try Self.makeTempRuleStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let settings = PCodeBrowserSettingsStore(defaults: scratch.defaults)
        // Gated provider so compile is guaranteed unfinished when we toggle off.
        let blocker = PCodeBrowserContentBlocker(
            store: ruleStore,
            identifier: "test.disable-early.v1",
            cleanupPrefix: nil,
            rulesJSONProvider: {
                _ = gate.wait(timeout: .now() + 15)
                return PCodeBrowserContentBlockingRules.json
            }
        )
        let tab = PCodeBrowserTab(dataStore: .nonPersistent(), settings: settings, contentBlocker: blocker)
        defer { tab.teardown() }

        tab.webView.loadHTMLString("<p>page</p>", baseURL: URL(string: "https://example.com/")!)
        #expect(await Self.waitUntil { tab.committedURL?.host == "example.com" })
        // Toggle off before rule list has finished compiling and attaching.
        try #require(!tab.isContentBlockingActive)
        settings.setContentBlockingEnabled(false)
        #expect(tab.contentBlockingReloadCount == 0)
        #expect(!tab.isContentBlockingActive)

        // Even after the in-flight compile completes, the disabled tab stays detached without reload.
        gate.signal()
        _ = await blocker.loadRuleList()
        #expect(tab.contentBlockingReloadCount == 0)
        #expect(!tab.isContentBlockingActive)
    }

    @Test @MainActor
    func hydrateHoldsDeferredWebPageForRuleListUpToCap() async throws {
        let scratch = PCodeScratchDefaults("content-blocking-hydrate-hold")
        defer { scratch.remove() }
        let (ruleStore, dir) = try Self.makeTempRuleStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let settings = PCodeBrowserSettingsStore(defaults: scratch.defaults)
        let blocker = PCodeBrowserContentBlocker(
            store: ruleStore,
            identifier: "test.hydrate-hold.v1",
            cleanupPrefix: nil,
            rulesJSONProvider: {
                _ = gate.wait(timeout: .now() + 15)
                return PCodeBrowserContentBlockingRules.json
            }
        )
        let tab = PCodeBrowserTab(dataStore: .nonPersistent(), settings: settings, contentBlocker: blocker)
        tab.contentBlockingHoldTimeout = 5.0
        defer { tab.teardown() }

        let restoredURL = try #require(URL(string: "https://example.com/restored"))
        tab.openDeferred(restoredURL)
        tab.hydrate()
        // The restored page waits for the rule list rather than loading unblocked.
        #expect(tab.deferredURL == restoredURL)
        #expect(tab.extensionWait != nil)
        #expect(!tab.isContentBlockingActive)

        // Once compilation finishes, the rule list attaches and the deferred page loads.
        gate.signal()
        if let wait = tab.extensionWait { await wait.value }
        #expect(tab.isContentBlockingActive)
        #expect(tab.deferredURL == nil)
        #expect(tab.extensionWait == nil)
    }

    @Test @MainActor
    func popupRegistrationSurvivesTabUnregisteringBeforeCompile() async throws {
        let scratch = PCodeScratchDefaults("content-blocking-popup-owner")
        defer { scratch.remove() }
        let (ruleStore, dir) = try Self.makeTempRuleStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let settings = PCodeBrowserSettingsStore(defaults: scratch.defaults)
        settings.addContentBlockingAllowlist("allowlisted.example")
        let blocker = PCodeBrowserContentBlocker(
            store: ruleStore,
            identifier: "test.popup-owner.v1",
            cleanupPrefix: nil,
            rulesJSONProvider: {
                _ = gate.wait(timeout: .now() + 15)
                return PCodeBrowserContentBlockingRules.json
            }
        )
        let tab = PCodeBrowserTab(dataStore: .nonPersistent(), settings: settings, contentBlocker: blocker)
        defer { tab.teardown() }

        // Put the tab on an allowlisted page (unregisters tab) while a popup targets a blocked site.
        tab.webView.loadHTMLString("<p>allowlisted</p>", baseURL: URL(string: "https://allowlisted.example/")!)
        #expect(await Self.waitUntil { tab.committedURL?.host == "allowlisted.example" })

        let popup = PCodeBrowserPopupWindow(
            configuration: WKWebViewConfiguration(),
            windowFeatures: WKWindowFeatures(),
            openerWindow: nil,
            uiDelegate: tab,
            makeGate: { _ in tab },
            onOpenInBrowser: { _ in },
            onClose: { _ in }
        )
        tab.popups.append(popup)
        tab.syncPopupContentBlocking(popup, for: URL(string: "https://blocked.example/"), reloadIfChanged: false)
        // Re-syncing the allowlisted tab unregisters `tab` only, leaving `popup` registered (L1).
        tab.syncContentBlocking(for: URL(string: "https://allowlisted.example/"), reloadIfChanged: false)

        gate.signal()
        _ = try #require(await blocker.loadRuleList())
        #expect(!tab.isContentBlockingActive)
        #expect(tab.popupAttachedRuleLists[ObjectIdentifier(popup.webView)] != nil)
    }

    @Test @MainActor
    func waitUntilReadyEnforcesTimeoutWhileCompileRemainsBlocked() async throws {
        let scratch = PCodeScratchDefaults("content-blocking-timeout")
        defer { scratch.remove() }
        let (ruleStore, dir) = try Self.makeTempRuleStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let settings = PCodeBrowserSettingsStore(defaults: scratch.defaults)
        let blocker = PCodeBrowserContentBlocker(
            store: ruleStore,
            identifier: "test.wait-timeout.v1",
            cleanupPrefix: nil,
            rulesJSONProvider: {
                _ = gate.wait(timeout: .now() + 15)
                return PCodeBrowserContentBlockingRules.json
            }
        )
        let tab = PCodeBrowserTab(dataStore: .nonPersistent(), settings: settings, contentBlocker: blocker)
        tab.contentBlockingHoldTimeout = 0.15
        defer { tab.teardown() }

        let restoredURL = try #require(URL(string: "https://example.com/timeout"))
        let started = Date()
        tab.openDeferred(restoredURL)
        tab.hydrate()
        if let wait = tab.extensionWait { await wait.value }
        let elapsed = Date().timeIntervalSince(started)

        // Timeout must fire while the compile gate (15s) is still blocked.
        #expect(elapsed < 10.0, "waitUntilReady took \(elapsed)s instead of timing out before the 15s gate")
        #expect(tab.deferredURL == nil)
        #expect(tab.extensionWait == nil)
        #expect(blocker.compiledRuleList == nil)
        #expect(blocker.isLoading)

        // Underlying compile stays alive and attaches once unblocked.
        gate.signal()
        let compiled = await blocker.loadRuleList()
        #expect(compiled != nil)
        #expect(tab.isContentBlockingActive)
    }
}
