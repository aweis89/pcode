import Foundation
import Testing
import WebKit
@testable import Pcode

/// The side-pane browser's settings model and history (dev/agentic-browser-plan.md, v2.5).
struct BrowserSettingsTests {
    @Test func automaticAddressReplacesOldDefaultAndExplicitChoicesPersist() throws {
        var settings = BrowserSettings()
        #expect(settings.addressPlacement == .automatic)
        for json in ["{}", #"{"addressPlacement":"sidebar"}"#] {
            let legacy = try JSONDecoder().decode(BrowserSettings.self, from: Data(json.utf8))
            #expect(legacy.addressPlacement == .automatic)
        }
        for placement in [BrowserAddressPlacement.toolbar, .alwaysSidebar, .automatic] {
            settings.addressPlacement = placement
            let saved = try JSONEncoder().encode(settings)
            let restored = try JSONDecoder().decode(BrowserSettings.self, from: saved)
            #expect(restored.addressPlacement == placement)
        }
    }

    @Test func sidebarAddressRequiresVisibleSidebarAndUnsplitBrowser() {
        let placement = BrowserAddressPlacement.automatic
        #expect(placement.usesSidebar(sidebarVisible: true, workspaceSplit: false, browserSplit: false, toolbarFits: false))
        #expect(!placement.usesSidebar(sidebarVisible: true, workspaceSplit: false, browserSplit: false, toolbarFits: true))
        #expect(!placement.usesSidebar(sidebarVisible: false, workspaceSplit: false, browserSplit: false, toolbarFits: false))
        #expect(!placement.usesSidebar(sidebarVisible: true, workspaceSplit: true, browserSplit: false, toolbarFits: false))
        #expect(!placement.usesSidebar(sidebarVisible: true, workspaceSplit: false, browserSplit: true, toolbarFits: false))
        #expect(!BrowserAddressPlacement.toolbar.usesSidebar(
            sidebarVisible: true, workspaceSplit: false, browserSplit: false, toolbarFits: false))
        #expect(BrowserAddressPlacement.alwaysSidebar.usesSidebar(
            sidebarVisible: true, workspaceSplit: false, browserSplit: false, toolbarFits: true))
    }

    // MARK: Trust

    @Test func untrustedModeAllowsTrustedHostsAndSubdomains() {
        let trust = BrowserTrust(mode: .defaultUntrusted, trusted: ["example.com"])
        #expect(trust.decision(forHost: "example.com") == .allowed)
        #expect(trust.decision(forHost: "www.example.com") == .allowed)
        #expect(trust.decision(forHost: "a.b.EXAMPLE.com.") == .allowed)
        #expect(trust.decision(forHost: "other.org") == .prompt)
    }

    @Test func lookalikesDoNotMatch() {
        let trust = BrowserTrust(mode: .defaultUntrusted, trusted: ["example.com"])
        #expect(trust.decision(forHost: "evil-example.com") == .prompt)
        #expect(trust.decision(forHost: "notexample.com") == .prompt)
        #expect(trust.decision(forHost: "example.com.evil.net") == .prompt)
        #expect(trust.decision(forHost: "example.co") == .prompt)
    }

    @Test func trustedModeOnlyPromptsForBlocked() {
        let trust = BrowserTrust(mode: .defaultTrusted, trusted: [], blocked: ["bad.com"])
        #expect(trust.decision(forHost: "anything.org") == .allowed)
        #expect(trust.decision(forHost: "bad.com") == .prompt)
        #expect(trust.decision(forHost: "login.bad.com") == .prompt)
        #expect(trust.decision(forHost: "notbad.com") == .allowed)
    }

    @Test func blockedBeatsTrusted() {
        let trust = BrowserTrust(mode: .defaultUntrusted, trusted: ["example.com"], blocked: ["ads.example.com"])
        #expect(trust.decision(forHost: "example.com") == .allowed)
        #expect(trust.decision(forHost: "x.ads.example.com") == .prompt)
    }

    @Test(arguments: [BrowserTrust.Mode.defaultUntrusted, .defaultTrusted])
    func localhostIsAlwaysAllowed(mode: BrowserTrust.Mode) {
        let trust = BrowserTrust(mode: mode, blocked: ["localhost", "127.0.0.1"])
        #expect(trust.decision(forHost: "localhost") == .allowed)
        #expect(trust.decision(forHost: "127.0.0.1") == .allowed)
        #expect(trust.decision(forHost: "::1") == .allowed)
        #expect(trust.decision(forHost: "[::1]") == .allowed)
        #expect(trust.decision(forHost: nil) == .prompt)
        #expect(trust.decision(forHost: "") == .prompt)
    }

    @Test func blobAndAboutDocumentsAreJudgedByTheirOrigin() {
        let trust = BrowserTrust(trusted: ["good.example"])
        #expect(trust.decision(for: URL(string: "blob:https://evil.example/1234")!) == .prompt)
        #expect(trust.decision(for: URL(string: "blob:https://good.example/1234")!) == .allowed)
        #expect(trust.decision(for: URL(string: "blob:http://localhost:3000/1234")!) == .allowed)
        // An opaque origin (`blob:null/...`) or a fresh `about:blank` has no site to ask about.
        #expect(trust.decision(for: URL(string: "blob:null/1234")!) == .allowed)
        #expect(trust.decision(for: URL(string: "about:blank")!) == .allowed)
        let evil = URL(string: "https://evil.example")!
        let inherited = BrowserTrust.trustURL(for: URL(string: "about:blank")!, origin: evil)
        #expect(trust.decision(for: inherited) == .prompt)
        #expect(BrowserTrust.trustURL(for: URL(string: "https://a.example/")!, origin: evil).host == "a.example")

        typealias Store = InspectorBrowserStore
        #expect(Store.trustKey(for: URL(string: "blob:https://Evil.example/1")!) == "evil.example")
        #expect(Store.trustKey(for: URL(string: "about:srcdoc")!, origin: evil) == "evil.example")
        #expect(Store.trustKey(for: URL(string: "about:blank")!) == "about:")
        #expect(Store.trustKey(for: URL(string: "slack://open?team=T1")!) == "slack:")
        #expect(Store.trustKey(for: URL(string: "com.okta.authenticator://verify")!) == "com.okta.authenticator:")
        // Trailing-colon scheme keys (even dotted ones) must never normalize into web host entries.
        #expect(BrowserTrust.normalizedEntry("com.okta.authenticator:") == nil)
        #expect(BrowserTrust.exactEntry(forHost: "attacker.com:") == nil)
        #expect(BrowserTrust.normalizedEntry("example.com:8443") == "example.com")
    }

    @Test func urlDecisionsAllowNonHTTP() {
        let trust = BrowserTrust()
        #expect(trust.decision(for: URL(string: "about:blank")!) == .allowed)
        // Main-frame `data:` navigations prompt; subframe/subresource `data:` loads are allowed.
        #expect(trust.decision(for: URL(string: "data:text/html,hi")!) == .prompt)
        #expect(trust.decision(for: URL(string: "data:text/html,hi")!, isMainFrame: true) == .prompt)
        #expect(trust.decision(for: URL(string: "data:text/html,hi")!, isMainFrame: false) == .allowed)
        #expect(BrowserTrust(mode: .defaultTrusted).decision(for: URL(string: "data:text/html,hi")!) == .prompt)
        #expect(trust.decision(for: URL(string: "file:///etc/hosts")!) == .prompt)
        #expect(trust.decision(for: URL(string: "vscode://file/x")!) == .prompt)
        #expect(BrowserTrust(mode: .defaultTrusted).decision(for: URL(string: "file:///x")!) == .prompt)
        #expect(trust.decision(for: URL(string: "http://example.com@evil.com/")!) == .prompt)
        #expect(trust.decision(for: URL(string: "https://example.com/x")!) == .prompt)
        #expect(trust.decision(for: URL(string: "http://localhost:3000/")!) == .allowed)
    }

    @Test func domainSuffixValidationForTrustedDomains() {
        // Registry public suffixes are rejected unconditionally, even with wildcards.
        for suffix in ["co.uk", "org.uk", "com.au", "co.nz", "co.jp", "com.br", "com.sg"] {
            #expect(DomainSuffix.isRegistryPublicSuffix(suffix))
            #expect(!DomainSuffix.isSharedHostingSuffix(suffix))
            #expect(BrowserTrust.normalizedEntry(suffix) == nil)
            #expect(BrowserTrust.normalizedEntry("*.\(suffix)") == nil)
            #expect(BrowserTrust.normalizedEntry("https://\(suffix)/path") == nil)
            #expect(BrowserTrust.exactEntry(forHost: suffix) == nil)
        }
        // Registrable domains under multi-label ccTLDs work normally.
        #expect(BrowserTrust.normalizedEntry("example.co.uk") == "example.co.uk")
        #expect(BrowserTrust.normalizedEntry("https://www.example.co.uk/login") == "example.co.uk")
        #expect(BrowserTrust.normalizedEntry("www.co.uk") == "www.co.uk")

        // Bare shared-hosting suffixes are rejected unless opted in with an explicit `*.` wildcard.
        for host in ["vercel.app", "github.io", "pages.dev", "netlify.app", "ts.net", "ngrok-free.app", "amazonaws.com"] {
            #expect(DomainSuffix.isSharedHostingSuffix(host))
            #expect(!DomainSuffix.isRegistryPublicSuffix(host))
            #expect(BrowserTrust.normalizedEntry(host) == nil)
            #expect(BrowserTrust.normalizedEntry("https://\(host)/") == nil)
            #expect(BrowserTrust.exactEntry(forHost: host) == nil)
            #expect(BrowserTrust.exactEntry(forHost: "*.\(host)") == nil)
            #expect(BrowserTrust.normalizedEntry("*.\(host)") == "*.\(host)")
            #expect(DomainSuffix.isWildcardSharedHostingEntry("*.\(host)"))
            #expect(!DomainSuffix.isWildcardSharedHostingEntry(host))
        }
        // Specific tenant entries on shared hosts work without wildcard opt-in.
        #expect(BrowserTrust.normalizedEntry("myapp.vercel.app") == "myapp.vercel.app")
        #expect(BrowserTrust.normalizedEntry("my-tailnet.ts.net") == "my-tailnet.ts.net")
        #expect(BrowserTrust.normalizedEntry("www.vercel.app") == "www.vercel.app")
        #expect(BrowserTrust.exactEntry(forHost: "myapp.vercel.app") == "myapp.vercel.app")
        #expect(!DomainSuffix.isWildcardSharedHostingEntry("myapp.vercel.app"))
        #expect(!DomainSuffix.isWildcardSharedHostingEntry("*.example.com"))

        // Legacy persisted bare registry/shared-hosting entries never match tenants.
        let legacy = BrowserTrust(mode: .defaultUntrusted, trusted: ["co.uk", "vercel.app", "github.io"])
        #expect(legacy.decision(forHost: "bank.co.uk") == .prompt)
        #expect(legacy.decision(forHost: "myapp.vercel.app") == .prompt)
        #expect(legacy.decision(forHost: "alice.github.io") == .prompt)

        // Explicit wildcard opt-in covers subdomains on that shared host, never lookalikes.
        let wildcard = BrowserTrust(mode: .defaultUntrusted, trusted: ["*.vercel.app"])
        #expect(wildcard.decision(forHost: "myapp.vercel.app") == .allowed)
        #expect(wildcard.decision(forHost: "pr-123.myapp.vercel.app") == .allowed)
        #expect(wildcard.decision(forHost: "evil-vercel.app") == .prompt)
        #expect(wildcard.decision(forHost: "vercel.app.evil.com") == .prompt)

        // Specific tenant entry matches only that tenant and its subdomains.
        let tenant = BrowserTrust(mode: .defaultUntrusted, trusted: ["myapp.vercel.app"])
        #expect(tenant.decision(forHost: "myapp.vercel.app") == .allowed)
        #expect(tenant.decision(forHost: "api.myapp.vercel.app") == .allowed)
        #expect(tenant.decision(forHost: "other.vercel.app") == .prompt)
    }

    @Test @MainActor func storeRejectsBarePublicAndSharedHostSuffixes() {
        let (store, _) = makeStore()
        #expect(!store.addTrusted("co.uk"))
        #expect(!store.addTrusted("*.co.uk"))
        #expect(!store.addTrusted("vercel.app"))
        #expect(store.trust.trusted.isEmpty)

        #expect(store.addTrusted("*.vercel.app"))
        #expect(store.trust.trusted == ["*.vercel.app"])
        #expect(store.addBlocked("*.vercel.app"))
        #expect(store.trust.trusted.isEmpty)
        #expect(store.trust.blocked == ["*.vercel.app"])
    }

    @Test func entriesNormalize() {
        #expect(BrowserTrust.normalizedEntry("example.com") == "example.com")
        #expect(BrowserTrust.normalizedEntry("  Example.COM  ") == "example.com")
        #expect(BrowserTrust.normalizedEntry("https://www.example.com:8443/path?q#f") == "example.com")
        #expect(BrowserTrust.normalizedEntry("*.example.com") == "example.com")
        #expect(BrowserTrust.normalizedEntry("user:pw@example.com") == "example.com")
        #expect(BrowserTrust.normalizedEntry("example.com.") == "example.com")
        #expect(BrowserTrust.normalizedEntry("docs.example.com") == "docs.example.com")
        #expect(BrowserTrust.normalizedEntry("www.com") == "www.com")
        #expect(BrowserTrust.normalizedEntry("[::1]:8080") == "::1")
        #expect(BrowserTrust.normalizedEntry("localhost:3000") == "localhost")
        #expect(BrowserTrust.normalizedEntry("") == nil)
        #expect(BrowserTrust.normalizedEntry("   ") == nil)
        #expect(BrowserTrust.normalizedEntry("foo bar.com") == nil)
        #expect(BrowserTrust.normalizedEntry("https://") == nil)
        #expect(BrowserTrust.normalizedEntry("a..b") == nil)
        #expect(BrowserTrust.normalizedEntry("*.com") == nil)
        #expect(BrowserTrust.normalizedEntry("intranet") == nil)
        #expect(BrowserTrust.normalizedEntry("localhost") == "localhost")
        #expect(BrowserTrust.normalizedEntry("bücher.de") == nil)
        #expect(BrowserTrust.normalizedEntry("xn--bcher-kva.de") == "xn--bcher-kva.de")
        #expect(BrowserTrust.exactEntry(forHost: "www.Example.com") == "www.example.com")
    }

    @Test func ipEntriesMatchExactly() {
        let trust = BrowserTrust(trusted: ["0.1", "10.0.0.5"])
        #expect(trust.decision(forHost: "10.0.0.1") == .prompt)
        #expect(trust.decision(forHost: "10.0.0.5") == .allowed)
        #expect(trust.decision(forHost: "110.0.0.5") == .prompt)
    }

    @Test func messyEntriesStillMatch() {
        let trust = BrowserTrust(trusted: ["https://www.GitHub.com/login"])
        #expect(trust.decision(forHost: "github.com") == .allowed)
        #expect(trust.decision(forHost: "gist.github.com") == .allowed)
    }

    // MARK: Search

    @Test func presetsBuildEncodedSearchURLs() {
        let google = BrowserSearchEngine()
        #expect(google.searchURL(for: "what is 2+2")?.absoluteString
            == "https://www.google.com/search?q=what%20is%202%2B2")
        #expect(google.searchURL(for: "a&b=c#d")?.absoluteString
            == "https://www.google.com/search?q=a%26b%3Dc%23d")
        #expect(google.searchURL(for: "   ") == nil)
        #expect(BrowserSearchEngine(preset: .duckDuckGo).searchURL(for: "x")?.absoluteString
            == "https://duckduckgo.com/?q=x")
        #expect(BrowserSearchEngine(preset: .bing).searchURL(for: "x")?.host == "www.bing.com")
        #expect(BrowserSearchEngine(preset: .kagi).searchURL(for: "x")?.absoluteString
            == "https://kagi.com/search?q=x")
    }

    @Test func customTemplates() {
        let custom = BrowserSearchEngine(preset: .custom, customTemplate: "https://search.example/find?term=%s&lang=en")
        #expect(custom.searchURL(for: "café au lait")?.absoluteString
            == "https://search.example/find?term=caf%C3%A9%20au%20lait&lang=en")
        // Invalid custom templates fall back to Google.
        let broken = BrowserSearchEngine(preset: .custom, customTemplate: "https://search.example/")
        #expect(broken.searchURL(for: "x")?.host == "www.google.com")
        // A template that can't hold the query falls back to Google too.
        let inHost = BrowserSearchEngine(preset: .custom, customTemplate: "https://%s.example.com/")
        #expect(inHost.searchURL(for: "a b") != nil)
    }

    @Test func templateValidation() {
        #expect(BrowserSearchEngine.validationError(forTemplate: "https://x.example/?q=%s") == nil)
        #expect(BrowserSearchEngine.validationError(forTemplate: "http://x.example/s/%s") == nil)
        #expect(BrowserSearchEngine.validationError(forTemplate: "") != nil)
        #expect(BrowserSearchEngine.validationError(forTemplate: "https://x.example/?q=") != nil)
        #expect(BrowserSearchEngine.validationError(forTemplate: "ftp://x.example/?q=%s") != nil)
        #expect(BrowserSearchEngine.validationError(forTemplate: "javascript:alert(%s)") != nil)
        #expect(BrowserSearchEngine.validationError(forTemplate: "x.example/?q=%s") != nil)
    }

    // MARK: Address bar

    @Test(arguments: [
        ("localhost:3000", "http://localhost:3000"),
        ("localhost", "http://localhost"),
        ("app.localhost:5173/x", "http://app.localhost:5173/x"),
        ("127.0.0.1:8080/x", "http://127.0.0.1:8080/x"),
        ("192.168.1.10", "http://192.168.1.10"),
        ("[::1]:8080/path", "http://[::1]:8080/path"),
        ("example.com", "https://example.com"),
        ("docs.example.com/a?b=c", "https://docs.example.com/a?b=c"),
        ("https://x", "https://x"),
        ("HTTP://Example.com", "HTTP://Example.com"),
        ("about:blank", "about:blank"),
        ("  example.com  ", "https://example.com"),
    ])
    func addressBarLoadsURLs(input: String, expected: String) {
        let url = BrowserAddressBar.destination(for: input, engine: BrowserSearchEngine())
        #expect(url?.absoluteString == expected)
    }

    @Test(arguments: [
        "foo bar", "what is 2+2", "my.file name", "hello", "3.14", "javascript:alert(1)",
        "localhost:abc", "999.1.1.1 x", "1.2.3", "me@example.com", "user@evil.com/x",
    ])
    func addressBarSearchesEverythingElse(input: String) {
        let url = BrowserAddressBar.destination(for: input, engine: BrowserSearchEngine())
        #expect(url?.host == "www.google.com", "\(input) -> \(url?.absoluteString ?? "nil")")
    }

    @Test func addressBarIgnoresBlankInput() {
        #expect(BrowserAddressBar.destination(for: "  ", engine: BrowserSearchEngine()) == nil)
    }

    // MARK: Settings

    @Test func settingsRoundTripThroughJSON() throws {
        let work = BrowserProfile(name: "Work", allowAgent: false)
        let settings = BrowserSettings(
            profiles: [.defaultProfile, work],
            projectDefaults: ["/p/app": work.id],
            trust: BrowserTrust(mode: .defaultTrusted, trusted: ["a.com"], blocked: ["b.com"]),
            searchEngine: BrowserSearchEngine(preset: .custom, customTemplate: "https://s.example/?q=%s"))
        let data = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(BrowserSettings.self, from: data) == settings)
    }

    @Test func decodingFillsGapsAndKeepsDefaultFirst() throws {
        let other = UUID()
        let json = #"{"profiles":[{"id":"\#(other.uuidString)","name":"Other"}],"projectDefaults":{"/gone":"\#(UUID().uuidString)"}}"#
        let settings = try JSONDecoder().decode(BrowserSettings.self, from: Data(json.utf8))
        #expect(settings.profiles.map(\.id) == [BrowserProfile.defaultID, other])
        #expect(settings.profiles[1].allowAgent)
        #expect(settings.projectDefaults.isEmpty)
        #expect(settings.trust == BrowserTrust())
        #expect(settings.searchEngine.preset == .google)
        #expect(settings.openLinksIn == .system)
    }

    // MARK: Open links in

    @Test func openLinksInRoundTripsAndToleratesUnknownValues() throws {
        let settings = BrowserSettings(openLinksIn: .pcode)
        let data = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(BrowserSettings.self, from: data).openLinksIn == .pcode)
        let unknown = #"{"openLinksIn":"somewhereElse","searchEngine":{"preset":"kagi"}}"#
        let decoded = try JSONDecoder().decode(BrowserSettings.self, from: Data(unknown.utf8))
        #expect(decoded.openLinksIn == .system)
        #expect(decoded.searchEngine.preset == .kagi)
    }

    @Test(arguments: [
        ("https://example.com/a?b=c", true),
        ("HTTP://localhost:3000", true),
        ("https:relative", false),
        ("mailto:a@example.com", false),
        ("file:///tmp/x.html", false),
        ("vscode://file/x", false),
    ])
    func onlyWebPagesStayInApp(url: String, isWeb: Bool) throws {
        #expect(BrowserLinkTarget.isWebLink(try #require(URL(string: url))) == isWeb)
    }

    @Test func cliFillMigratesOnlyNamedProviders() throws {
        let decoder = JSONDecoder()
        for choice in BrowserLoginChoice.allCases {
            let data = try JSONEncoder().encode(["loginChoice": choice])
            let legacy = try decoder.decode(BrowserSettings.self, from: data)
            #expect(legacy.loginChoice == choice)
            #expect(legacy.cliFillEnabled == (choice == .bitwarden || choice == .onePassword))
        }
        let empty = try decoder.decode(BrowserSettings.self, from: Data("{}".utf8))
        #expect(!empty.cliFillEnabled)
    }

    @Test @MainActor func loginChoicePersistsAndNeverSubstitutesTheOtherVault() {
        let (settings, defaults) = makeStore()
        let browser = InspectorBrowserStore(settings: settings)
        defer { browser.teardown() }
        browser.installedCredentialProviders = [.onePassword, .bitwarden]
        #expect(!settings.settings.cliFillEnabled)
        #expect(browser.credentialProviders.isEmpty)
        settings.setCLIFillEnabled(true)
        #expect(browser.credentialProviders == [.onePassword, .bitwarden])
        settings.setLoginChoice(.bitwarden)
        #expect(browser.credentialProviders == [.bitwarden])
        let reloaded = BrowserSettingsStore(defaults: defaults, profileDeleted: { _ in })
        #expect(reloaded.settings.loginChoice == .bitwarden)
        #expect(reloaded.settings.cliFillEnabled)
        settings.setCLIFillEnabled(false)
        #expect(browser.credentialProviders.isEmpty)
        let disabled = BrowserSettingsStore(defaults: defaults, profileDeleted: { _ in })
        #expect(!disabled.settings.cliFillEnabled)
        #expect(disabled.settings.loginChoice == .bitwarden)
        settings.setCLIFillEnabled(true)
        #expect(browser.credentialProviders == [.bitwarden])
        browser.installedCredentialProviders = [.onePassword]
        #expect(browser.credentialProviders.isEmpty)
        settings.setLoginChoice(.onePassword)
        #expect(browser.credentialProviders == [.onePassword])
        settings.setLoginChoice(.manual)
        #expect(browser.credentialProviders.isEmpty)
    }

    @Test @MainActor func openLinksInPersists() {
        let (store, defaults) = makeStore()
        #expect(store.openLinksIn == .system)
        #expect(!store.routeTerminalOpen)
        #expect(!store.isTerminalOpenRoutingEnabled)
        store.setOpenLinksIn(.pcode)
        store.setRouteTerminalOpen(true)
        #expect(store.isTerminalOpenRoutingEnabled)
        let reloaded = BrowserSettingsStore(defaults: defaults, profileDeleted: { _ in })
        #expect(reloaded.openLinksIn == .pcode)
        #expect(reloaded.routeTerminalOpen)
        #expect(reloaded.isTerminalOpenRoutingEnabled)
        // Switching back to Default Browser turns off active terminal routing immediately.
        reloaded.setOpenLinksIn(.system)
        #expect(!reloaded.isTerminalOpenRoutingEnabled)
    }

    @Test @MainActor func savedPeekLinksPreferTheProjectOverTheSpace() throws {
        guard BrowserSettingsStore.canCreateProfiles else { return }
        let (settings, _) = makeStore()
        let project = try #require(settings.addProfile(name: "Project"))
        let space = try #require(settings.addProfile(name: "Space"))
        settings.setDefaultProfile(project.id, forProject: "/proj")
        #expect(settings.profileForLink(projectPath: "/proj", spaceProfileID: space.id).id == project.id)
        #expect(settings.profileForLink(projectPath: nil, spaceProfileID: space.id).id == space.id)
        #expect(settings.profileForLink(projectPath: nil, spaceProfileID: UUID()).isDefault)
    }

    @Test @MainActor func userLinksReuseTheBlankTabThenOpenNewOnesInTheProjectProfile() throws {
        let (store, settings, _) = BrowserProfileTrustTests.makeStore(project: "/proj")
        defer { store.teardown() }
        let blank = try #require(store.tabs.first)
        var opened: [URL] = []
        blank.externalURLOpener = { opened.append($0); return true }
        #expect(!blank.openInDefaultBrowser())
        let first = store.openUserLink(URL(string: "https://example.com/one")!)
        #expect(first.openInDefaultBrowser())
        #expect(opened == [URL(string: "https://example.com/one")!])
        #expect(first === blank)
        #expect(store.tabs.count == 1)
        #expect(first.addressBarText == "https://example.com/one")

        if BrowserSettingsStore.canCreateProfiles {
            let work = try #require(settings.addProfile(name: "Work"))
            settings.setDefaultProfile(work.id, forProject: "/proj")
            let second = store.openUserLink(URL(string: "https://example.com/two")!)
            #expect(store.tabs.count == 2)
            #expect(store.activeTabID == second.id)
            #expect(second.profileID == work.id)

            // While the agent works, a clicked link opens beside its tab, not over it.
            store.isAgentDriving = true
            let third = store.openUserLink(URL(string: "https://example.com/three")!)
            #expect(store.activeTabID == second.id)
            #expect(third.profileID == work.id)
            store.isAgentDriving = false
        }
    }

    @Test @MainActor func backgroundUserLinksLeaveTheActiveTabAlone() throws {
        let (store, _, _) = BrowserProfileTrustTests.makeStore(project: "/proj")
        defer { store.teardown() }
        let first = store.openUserLink(URL(string: "https://example.com/one")!)
        #expect(store.canActivateUserLink)
        let background = store.openUserLink(URL(string: "https://example.com/two")!, activate: false)
        #expect(background !== first)
        #expect(store.activeTabID == first.id)
        #expect(store.tabs.count == 2)
        store.isAgentDriving = true
        #expect(!store.canActivateUserLink)
        store.isAgentDriving = false
    }

    @Test @MainActor func aBlankTabInAnOldProfileIsNotReused() throws {
        guard BrowserSettingsStore.canCreateProfiles else { return }
        let (store, settings, _) = BrowserProfileTrustTests.makeStore(project: "/proj")
        defer { store.teardown() }
        let blank = try #require(store.tabs.first)
        let work = try #require(settings.addProfile(name: "Work"))
        settings.setDefaultProfile(work.id, forProject: "/proj")
        let tab = store.openUserLink(URL(string: "https://example.com/")!)
        #expect(tab !== blank)
        #expect(tab.profileID == work.id)
        #expect(store.activeTabID == tab.id)
    }

    @Test func oneBadProfileDoesNotLoseTheRest() throws {
        let good = UUID()
        let json = #"{"profiles":[{"name":"No id"},{"id":"\#(good.uuidString)","name":"Good"}],"trust":{"trusted":["a.com","a.com"]}}"#
        let settings = try JSONDecoder().decode(BrowserSettings.self, from: Data(json.utf8))
        #expect(settings.profiles.map(\.id) == [BrowserProfile.defaultID, good])
        #expect(settings.trust.trusted == ["a.com"])
    }

    @Test @MainActor func unreadableSettingsAreBackedUp() {
        let defaults = UserDefaults(suiteName: "pcode-browser-tests-\(UUID().uuidString)")!
        defaults.set(Data("not json".utf8), forKey: BrowserSettingsStore.defaultsKey)
        let store = BrowserSettingsStore(defaults: defaults, profileDeleted: { _ in })
        #expect(store.settings == BrowserSettings())
        #expect(defaults.data(forKey: BrowserSettingsStore.backupKey) == Data("not json".utf8))
    }

    @MainActor
    private func makeStore(deleted: @escaping @MainActor (UUID) -> Void = { _ in }) -> (BrowserSettingsStore, UserDefaults) {
        let defaults = UserDefaults(suiteName: "pcode-browser-tests-\(UUID().uuidString)")!
        return (BrowserSettingsStore(defaults: defaults, profileDeleted: deleted), defaults)
    }

    @Test @MainActor func storePersistsAndReloads() throws {
        guard BrowserSettingsStore.canCreateProfiles else { return }
        let (store, defaults) = makeStore()
        let work = try #require(store.addProfile(name: " Work "))
        #expect(work.name == "Work")
        store.renameProfile(work.id, to: "Client")
        store.renameProfile(work.id, to: "  ")
        store.setAllowAgent(false, forProfile: work.id)
        store.setDefaultProfile(work.id, forProject: "/p/app")
        store.setTrustMode(.defaultTrusted)
        #expect(store.alwaysTrust(host: "https://www.Example.com/x"))
        #expect(!store.addTrusted("  "))
        store.setSearchEngine(BrowserSearchEngine(preset: .kagi))

        let reloaded = BrowserSettingsStore(defaults: defaults, profileDeleted: { _ in })
        #expect(reloaded.settings == store.settings)
        #expect(reloaded.profile(id: work.id)?.name == "Client")
        #expect(reloaded.profile(id: work.id)?.allowAgent == false)
        #expect(reloaded.defaultProfile(forProject: "/p/app").id == work.id)
        #expect(reloaded.trust.trusted == ["www.example.com"])
        #expect(reloaded.searchEngine.preset == .kagi)
    }

    @Test @MainActor func trustedAndBlockedListsStayDisjoint() {
        let (store, _) = makeStore()
        store.addTrusted("example.com")
        store.addBlocked("*.example.com")
        #expect(store.trust.trusted.isEmpty)
        #expect(store.trust.blocked == ["example.com"])
        store.alwaysTrust(host: "example.com")
        #expect(store.trust.trusted == ["example.com"])
        #expect(store.trust.blocked.isEmpty)
        store.addTrusted("example.com")
        #expect(store.trust.trusted == ["example.com"])
        store.removeTrusted("example.com")
        #expect(store.trust.trusted.isEmpty)
    }

    @Test @MainActor func alwaysAllowBeatsABlockedParent() {
        let (store, _) = makeStore()
        store.addBlocked("example.com")
        store.alwaysTrust(host: "api.example.com")
        #expect(store.trust.decision(forHost: "api.example.com") == .allowed)
        #expect(store.trust.blocked.isEmpty)
        #expect(!store.alwaysTrust(host: ""))
    }

    @Test @MainActor func deletingPostsWillBeDeleted() throws {
        guard BrowserSettingsStore.canCreateProfiles else { return }
        let (store, _) = makeStore()
        let work = try #require(store.addProfile(name: "Work"))
        var posted: [UUID] = []
        let observer = NotificationCenter.default.addObserver(
            forName: BrowserSettingsStore.profileWillBeDeletedNotification, object: store, queue: nil
        ) { note in
            if let id = note.userInfo?["profileID"] as? UUID { posted.append(id) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        store.deleteProfile(work.id)
        #expect(posted == [work.id])
    }

    @Test @MainActor func deletingAProfileFallsBackToDefault() throws {
        guard BrowserSettingsStore.canCreateProfiles else { return }
        var deleted: [UUID] = []
        let (store, _) = makeStore { deleted.append($0) }
        let work = try #require(store.addProfile(name: "Work"))
        store.setDefaultProfile(work.id, forProject: "/p/app")
        #expect(store.defaultProfile(forProject: "/p/app").id == work.id)
        #expect(store.defaultProfile(forProject: "/p/other").id == BrowserProfile.defaultID)
        #expect(store.defaultProfile(forProject: nil).isDefault)

        store.deleteProfile(work.id)
        #expect(deleted == [work.id])
        #expect(store.profile(id: work.id) == nil)
        #expect(store.settings.projectDefaults.isEmpty)
        #expect(store.defaultProfile(forProject: "/p/app").isDefault)
        #expect(store.dataStore(for: work.id) === WKWebsiteDataStore.default())
    }

    @Test @MainActor func defaultProfileCannotBeDeleted() {
        var deleted: [UUID] = []
        let (store, _) = makeStore { deleted.append($0) }
        store.deleteProfile(BrowserProfile.defaultID)
        #expect(store.profiles.map(\.id) == [BrowserProfile.defaultID])
        #expect(deleted.isEmpty)
        #expect(store.dataStore(for: BrowserProfile.defaultID) === WKWebsiteDataStore.default())
    }

    @Test @MainActor func settingDefaultForProjectToDefaultOrUnknownClearsIt() throws {
        guard BrowserSettingsStore.canCreateProfiles else { return }
        let (store, _) = makeStore()
        let work = try #require(store.addProfile(name: "Work"))
        store.setDefaultProfile(work.id, forProject: "/p")
        store.setDefaultProfile(BrowserProfile.defaultID, forProject: "/p")
        #expect(store.settings.projectDefaults.isEmpty)
        store.setDefaultProfile(UUID(), forProject: "/p")
        #expect(store.settings.projectDefaults.isEmpty)
    }

    // MARK: History

    /// A clock that moves one second per reading.
    private final class Clock {
        var time = Date(timeIntervalSinceReferenceDate: 1_000_000)
        func now() -> Date {
            time += 1
            return time
        }
    }

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("pcode-browser-history-\(UUID().uuidString)")
    }

    @MainActor
    private func makeHistory(directory: URL? = nil, cap: Int = BrowserHistory.cap, clock: Clock = Clock())
        -> BrowserHistory
    {
        BrowserHistory(directory: directory ?? temporaryDirectory(), cap: cap, saveDelay: 60, now: clock.now)
    }

    @Test @MainActor func agentHistoryIsOptInAndTrialTabsNeverRecord() throws {
        let legacy = try JSONDecoder().decode(BrowserSettings.self, from: Data("{}".utf8))
        #expect(!legacy.saveAgentHistory)
        let suite = "pcode.test.agent-history.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = BrowserSettingsStore(defaults: defaults)
        let history = makeHistory()
        let tab = BrowserTab(history: history, settings: settings)
        let url = URL(string: "https://example.com/")!
        tab.recordCommittedPage(url, byAgent: true)
        #expect(history.agentHistory.entries(profileID: tab.historyProfileID).isEmpty)
        #expect(history.entries(profileID: tab.historyProfileID).isEmpty)
        settings.setSaveAgentHistory(true)
        #expect(BrowserSettingsStore(defaults: defaults).saveAgentHistory)

        let trial = BrowserSettingsStore(defaults: defaults, isolatedBitwarden: true)
        trial.setSaveAgentHistory(true)
        let trialTab = BrowserTab(history: history, settings: trial)
        trialTab.recordCommittedPage(url, byAgent: true)
        trialTab.recordCommittedPage(url, byAgent: false)
        #expect(history.agentHistory.entries(profileID: trialTab.historyProfileID).isEmpty)
        #expect(history.entries(profileID: trialTab.historyProfileID).isEmpty)
    }

    @Test @MainActor func agentNavigationAndLateTitlesStaySeparate() async throws {
        let server = try await LocalHTTPServer(pages: ["/agent": "<title>Initial</title>"])
        defer { server.stop() }
        let (store, settings, _) = BrowserProfileTrustTests.makeStore()
        settings.setSaveAgentHistory(true)
        let tab = store.activeTab
        let profile = tab.historyProfileID
        let history = store.history
        let url = URL(string: "http://localhost:\(server.port)/agent")!
        let result = await store.performRPCAction("navigate", params: ["url": url.absoluteString])
        try #require(result["ok"] as? Bool == true)
        try await BrowserProfileTrustTests.waitUntil {
            history.agentHistory.entries(profileID: profile).first?.title == "Initial"
        }
        #expect(history.agentHistory.entries(profileID: profile).first?.title == "Initial")
        #expect(history.entries(profileID: profile).isEmpty)
        #expect(history.suggestions(for: "agent", profileID: profile).isEmpty)

        history.record(url: url, title: "User", profileID: profile)
        _ = try await tab.webView.evaluateJavaScript("document.title = 'Ready'")
        try await BrowserProfileTrustTests.waitUntil {
            history.agentHistory.entries(profileID: profile).first?.title == "Ready"
        }
        let visits = history.agentHistory.entries(profileID: profile)
        #expect(visits.map(\.title) == ["Ready"])
        #expect(visits.first?.visitCount == 1)
        settings.setSaveAgentHistory(false)
        _ = try await tab.webView.evaluateJavaScript("document.title = 'Private'")
        try await BrowserProfileTrustTests.waitUntil { tab.pageTitle == "Private" }
        #expect(tab.pageTitle == "Private")
        tab.recordCommittedPage(url, byAgent: true)
        #expect(history.agentHistory.entries(profileID: profile) == visits)
        #expect(history.entries(profileID: profile).map(\.title) == ["User"])
    }

    @Test @MainActor func agentHistoryPersistsAndClearsIndependentlyAndWithProfile() {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = makeHistory(directory: directory)
        let work = UUID(), home = UUID()
        let url = URL(string: "https://example.com/")!
        history.record(url: url, title: "User", profileID: work)
        history.agentHistory.record(url: url, title: "Agent", profileID: work)
        history.agentHistory.record(url: url, title: "Home", profileID: home)
        history.flush(synchronously: true)
        history.agentHistory.flush(synchronously: true)

        let reloaded = makeHistory(directory: directory)
        #expect(reloaded.agentHistory.entries(profileID: work).map(\.title) == ["Agent"])
        reloaded.agentHistory.clear(profileID: work)
        #expect(reloaded.entries(profileID: work).map(\.title) == ["User"])
        #expect(makeHistory(directory: directory).agentHistory.entries(profileID: work).isEmpty)
        reloaded.agentHistory.record(url: url, title: "New", profileID: work)
        reloaded.agentHistory.flush(synchronously: true)
        makeHistory(directory: directory).clearAllHistory(profileID: work)
        let cleared = makeHistory(directory: directory)
        #expect(cleared.entries(profileID: work).isEmpty)
        #expect(cleared.agentHistory.entries(profileID: work).isEmpty)
        #expect(cleared.agentHistory.entries(profileID: home).map(\.title) == ["Home"])
    }

    @Test @MainActor func historyDedupesByURLAndSkipsNonHTTP() {
        let history = makeHistory()
        let profile = UUID()
        history.record(url: URL(string: "https://example.com/a")!, title: "", profileID: profile)
        history.record(url: URL(string: "https://example.com/a#section")!, title: "Page A", profileID: profile)
        history.record(url: URL(string: "https://example.com/a")!, title: nil, profileID: profile)
        history.record(url: URL(string: "about:blank")!, title: "Blank", profileID: profile)
        history.record(url: URL(string: "file:///etc/hosts")!, title: "hosts", profileID: profile)
        history.record(url: URL(string: "https://me:secret@example.com/a")!, title: nil, profileID: profile)
        let entries = history.entries(profileID: profile)
        #expect(entries.count == 1)
        #expect(entries.first?.url == "https://example.com/a")
        #expect(entries.first?.title == "Page A")
        #expect(entries.first?.visitCount == 4)
        #expect(history.entries(profileID: UUID()).isEmpty)
    }

    @Test @MainActor func updatingATitleDoesNotCountAVisit() {
        let history = makeHistory()
        let profile = UUID()
        let url = URL(string: "https://example.com/")!
        history.record(url: url, title: nil, profileID: profile)
        history.updateTitle("Example", for: url, profileID: profile)
        history.updateTitle("Ignored", for: URL(string: "https://other.com/")!, profileID: profile)
        #expect(history.entries(profileID: profile).map(\.title) == ["Example"])
        #expect(history.entries(profileID: profile).first?.visitCount == 1)
    }

    @Test @MainActor func historyDropsTheLeastRecentPastTheCap() {
        let history = makeHistory(cap: 3)
        let profile = UUID()
        for name in ["a", "b", "c"] {
            history.record(url: URL(string: "https://\(name).com/")!, title: nil, profileID: profile)
        }
        history.record(url: URL(string: "https://a.com/")!, title: nil, profileID: profile)  // a is fresh again
        history.record(url: URL(string: "https://d.com/")!, title: nil, profileID: profile)
        #expect(Set(history.entries(profileID: profile).map(\.url)) == ["https://a.com/", "https://c.com/", "https://d.com/"])
    }

    @Test @MainActor func rankingDecaysOldVisitsAndRewardsSavedPagesWithinMatchTier() {
        var time = Date()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let history = BrowserHistory(directory: directory, now: { time })
        defer { history.flush(synchronously: true); try? FileManager.default.removeItem(at: directory) }
        let profile = UUID()
        let old = URL(string: "https://docs.example.com/old")!
        let new = URL(string: "https://docs.example.com/new")!
        for _ in 0..<8 { history.record(url: old, title: nil, profileID: profile) }
        time.addTimeInterval(90 * 86_400)
        history.record(url: new, title: nil, profileID: profile)
        #expect(history.suggestions(for: "docs", profileID: profile).first?.url == new.absoluteString)
        let boosted = history.suggestions(for: "docs", profileID: profile, boosts: [old.absoluteString: 2, "https://docs.org": 5])
        #expect(boosted.map(\.url) == [old.absoluteString, new.absoluteString])
    }

    @Test @MainActor func suggestionsRankByMatchThenVisitsThenRecency() {
        let history = makeHistory()
        let profile = UUID()
        func visit(_ url: String, _ title: String, times: Int = 1) {
            for _ in 0..<times { history.record(url: URL(string: url)!, title: title, profileID: profile) }
        }
        visit("https://www.github.com/pulls", "Pull requests", times: 2)
        visit("https://docs.example.com/github-guide", "Guide", times: 5)
        visit("https://news.example.com/", "Hacker News about GitHub", times: 9)
        visit("https://github.com/issues", "Issues")
        visit("https://example.org/", "Unrelated")

        let urls = history.suggestions(for: "git", profileID: profile).map(\.url)
        // URL prefix (www. and scheme aside) first, by visits; then substrings by visits.
        #expect(urls == [
            "https://www.github.com/pulls",
            "https://github.com/issues",
            "https://news.example.com/",
            "https://docs.example.com/github-guide",
        ])
        #expect(history.suggestions(for: "git", profileID: profile, limit: 2).count == 2)
        #expect(history.suggestions(for: "  ", profileID: profile).isEmpty)
        #expect(history.suggestions(for: "zzz", profileID: profile).isEmpty)
        // Every word must match; word prefixes join across the title.
        #expect(history.suggestions(for: "pull req", profileID: profile).map(\.url) == ["https://www.github.com/pulls"])
        #expect(history.suggestions(for: "hacnews", profileID: profile).map(\.url) == ["https://news.example.com/"])
    }

    @Test @MainActor func recencyBreaksTies() {
        let history = makeHistory()
        let profile = UUID()
        history.record(url: URL(string: "https://old.example.com/")!, title: "Example", profileID: profile)
        history.record(url: URL(string: "https://new.example.com/")!, title: "Example", profileID: profile)
        #expect(history.suggestions(for: "example", profileID: profile).map(\.url)
            == ["https://new.example.com/", "https://old.example.com/"])
    }

    @Test @MainActor func historyPersistsPerProfileAndClears() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let work = UUID(), home = UUID()
        let history = makeHistory(directory: directory)
        history.record(url: URL(string: "https://work.example/")!, title: "Work", profileID: work)
        history.record(url: URL(string: "https://home.example/")!, title: "Home", profileID: home)
        // Nothing is written until the debounce fires or a flush.
        #expect(!FileManager.default.fileExists(atPath: history.fileURL(for: work).path))
        history.flush(synchronously: true)
        #expect(FileManager.default.fileExists(atPath: history.fileURL(for: work).path))

        let reloaded = makeHistory(directory: directory)
        #expect(reloaded.entries(profileID: work) == history.entries(profileID: work))
        #expect(reloaded.entries(profileID: home).map(\.title) == ["Home"])

        reloaded.clear(profileID: work)
        #expect(reloaded.entries(profileID: work).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: reloaded.fileURL(for: work).path))
        #expect(makeHistory(directory: directory).entries(profileID: home).count == 1)
    }

    @Test @MainActor func debouncedWriteLandsOnDisk() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = BrowserHistory(directory: directory, saveDelay: 0.05)
        let profile = UUID()
        history.record(url: URL(string: "https://example.com/")!, title: "Example", profileID: profile)
        let file = history.fileURL(for: profile)
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: file.path) {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test @MainActor func autoSaveDownloadsDefaultsToTrueAndRoundTrips() throws {
        // Legacy JSON without autoSaveDownloads decodes as true.
        let legacy = try JSONDecoder().decode(BrowserSettings.self, from: Data(#"{"openLinksIn":"pcode"}"#.utf8))
        #expect(legacy.autoSaveDownloads == true)

        let suite = "pcode.test.downloads.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = BrowserSettingsStore(defaults: defaults)
        #expect(store.autoSaveDownloads == true)
        store.setAutoSaveDownloads(false)
        #expect(store.autoSaveDownloads == false)
        #expect(BrowserSettingsStore(defaults: defaults).autoSaveDownloads == false)
        store.setAutoSaveDownloads(true)
        #expect(BrowserSettingsStore(defaults: defaults).autoSaveDownloads == true)
    }
}
