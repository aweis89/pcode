import AppKit
import Foundation
import Testing
import WebKit
@testable import Ghostty

struct PCodeCredentialProviderTests {
    private func url(_ raw: String) -> URL { URL(string: raw)! }

    @Test
    func matcherAcceptsSameHostAndSubdomains() {
        let page = url("https://www.github.com/login")
        #expect(PCodeCredentialMatcher.matches(itemURL: "https://github.com", pageURL: page))
        #expect(PCodeCredentialMatcher.matches(itemURL: "https://www.github.com/session", pageURL: url("https://github.com/login")))
        #expect(PCodeCredentialMatcher.matches(itemURL: "github.com", pageURL: page))
        #expect(PCodeCredentialMatcher.matches(itemURL: "login.example.com", pageURL: url("https://login.example.com/")))
    }

    @Test
    func matcherRejectsLookalikesDowngradesAndPorts() {
        #expect(!PCodeCredentialMatcher.matches(itemURL: "https://github.com", pageURL: url("https://evilgithub.com/login")))
        #expect(!PCodeCredentialMatcher.matches(itemURL: "https://github.com", pageURL: url("https://github.com.evil.io/login")))
        #expect(!PCodeCredentialMatcher.matches(itemURL: "https://login.example.com", pageURL: url("https://example.com/")))
        #expect(!PCodeCredentialMatcher.matches(itemURL: "https://github.com", pageURL: url("http://github.com/login")))
        #expect(!PCodeCredentialMatcher.matches(itemURL: "http://localhost:3000", pageURL: url("http://localhost:4000/")))
        #expect(PCodeCredentialMatcher.matches(itemURL: "http://localhost:3000", pageURL: url("http://localhost:3000/login")))
        #expect(!PCodeCredentialMatcher.matches(itemURL: "com", pageURL: url("https://github.com/")))
        #expect(!PCodeCredentialMatcher.matches(itemURL: "androidapp://com.github", pageURL: url("https://github.com/")))
        #expect(!PCodeCredentialMatcher.matches(itemURL: "https://github.com", pageURL: url("about:blank")))
        #expect(!PCodeCredentialMatcher.matches(itemURL: "", pageURL: url("https://github.com/")))
        // No scheme on the item means https: it must not fill a plain-http page.
        #expect(!PCodeCredentialMatcher.matches(itemURL: "github.com", pageURL: url("http://github.com/login")))
    }

    @Test
    func matcherRejectsRegistryPublicSuffixes() {
        for suffix in ["co.uk", "org.uk", "com.au", "co.nz", "co.jp", "com.br", "com.sg", "com.cn", "co.kr", "co.in"] {
            #expect(!PCodeCredentialMatcher.matches(itemURL: suffix, pageURL: url("https://example.\(suffix)/login")))
            #expect(!PCodeCredentialMatcher.matches(itemURL: "https://\(suffix)/", pageURL: url("https://example.\(suffix)/login")))
            #expect(!PCodeCredentialMatcher.matches(itemURL: "https://\(suffix)/", pageURL: url("https://\(suffix)/login")))
        }
        // Full registrable domains under multi-label ccTLDs still match normally.
        #expect(PCodeCredentialMatcher.matches(itemURL: "https://example.co.uk", pageURL: url("https://example.co.uk/login")))
        #expect(PCodeCredentialMatcher.matches(itemURL: "https://example.co.uk", pageURL: url("https://www.example.co.uk/login")))
        #expect(PCodeCredentialMatcher.matches(itemURL: "https://www.example.co.uk", pageURL: url("https://example.co.uk/login")))
        #expect(PCodeCredentialMatcher.matches(itemURL: "https://example.com.au", pageURL: url("https://auth.example.com.au/")))
        // Leading `www.` is never stripped into a bare registry public suffix.
        #expect(!PCodeCredentialMatcher.matches(itemURL: "https://www.co.uk", pageURL: url("https://other.co.uk/login")))
    }

    @Test
    func bareSharedHostingSuffixDowngradesSingleMatchToPicker() {
        typealias Store = PCodeInspectorBrowserStore
        func login(_ id: String, _ urls: [String]) -> PCodeCredentialItem {
            PCodeCredentialItem(provider: .onePassword, itemID: id, title: id, username: "u", urls: urls)
        }

        let myapp = url("https://myapp.vercel.app/login")
        let otherApp = url("https://other.vercel.app/login")
        let ghPages = url("https://alice.github.io/login")

        // Bare shared-hosting entry matches for picker display, never for silent autofill.
        #expect(PCodeCredentialMatcher.matches(itemURL: "https://vercel.app", pageURL: myapp))
        #expect(!PCodeCredentialMatcher.matchesForSilentAutofill(itemURL: "https://vercel.app", pageURL: myapp))
        #expect(!PCodeCredentialMatcher.matchesForSilentAutofill(itemURL: "https://github.io", pageURL: ghPages))
        // Leading `www.` is never stripped into a bare shared-hosting suffix.
        #expect(!PCodeCredentialMatcher.matches(itemURL: "https://www.vercel.app", pageURL: otherApp))

        // Tenant-scoped shared-hosting entry allows silent autofill on its own host/subdomains only.
        #expect(PCodeCredentialMatcher.matchesForSilentAutofill(itemURL: "https://myapp.vercel.app", pageURL: myapp))
        #expect(PCodeCredentialMatcher.matchesForSilentAutofill(itemURL: "https://myapp.vercel.app", pageURL: url("https://preview.myapp.vercel.app/")))
        #expect(!PCodeCredentialMatcher.matches(itemURL: "https://myapp.vercel.app", pageURL: otherApp))

        let bareVercel = login("bare-vercel", ["https://vercel.app"])
        let bareGitHub = login("bare-gh", ["https://github.io"])
        let tenantVercel = login("tenant-vercel", ["https://myapp.vercel.app"])
        let mixed = login("mixed", ["https://vercel.app", "https://myapp.vercel.app"])

        let barePlan = Store.planFill(
            items: [bareVercel],
            frameURL: nil,
            isCrossSite: false,
            confirmationPrompt: "Fill login?",
            pageURL: myapp
        )
        #expect(barePlan.action == .choose)
        #expect(barePlan.choices == [bareVercel])
        #expect(barePlan.confirmation != nil)
        #expect(barePlan.notes[bareVercel.id] == "Shared host match: saved for vercel.app")

        let ghPlan = Store.planFill(
            items: [bareGitHub],
            frameURL: nil,
            isCrossSite: false,
            confirmationPrompt: "Fill login?",
            pageURL: ghPages
        )
        #expect(ghPlan.action == .choose)
        #expect(ghPlan.choices == [bareGitHub])

        let tenantPlan = Store.planFill(
            items: [tenantVercel],
            frameURL: nil,
            isCrossSite: false,
            confirmationPrompt: "Fill login?",
            pageURL: myapp
        )
        #expect(tenantPlan.action == .fill(tenantVercel))

        // An item with both bare and tenant URLs fills silently on its tenant, chooses on another tenant.
        let mixedOwn = Store.planFill(
            items: [mixed],
            frameURL: nil,
            isCrossSite: false,
            confirmationPrompt: "Fill login?",
            pageURL: myapp
        )
        #expect(mixedOwn.action == .fill(mixed))
        let mixedOther = Store.planFill(
            items: [mixed],
            frameURL: nil,
            isCrossSite: false,
            confirmationPrompt: "Fill login?",
            pageURL: otherApp
        )
        #expect(mixedOther.action == .choose)

        // Even an exact-host same-site embedded frame on a bare shared-hosting suffix never fills silently.
        let framePlan = Store.planFill(
            items: [bareVercel],
            frameURL: url("https://vercel.app/"),
            isCrossSite: false,
            confirmationPrompt: "Fill login for vercel.app?"
        )
        #expect(framePlan.action == .choose)
        #expect(framePlan.choices == [bareVercel])
    }

    @Test
    func emptyOrUnparseableItemURLsNotMislabeledAsSharedHostWhenPageURLNil() {
        typealias Store = PCodeInspectorBrowserStore
        let empty = PCodeCredentialItem(
            provider: .onePassword, itemID: "empty", title: "Empty", username: "u", urls: []
        )
        let unparseable = PCodeCredentialItem(
            provider: .onePassword, itemID: "bad", title: "Bad", username: "u",
            urls: ["", "   ", "://invalid", "https://", "about:blank"]
        )
        let bareShared = PCodeCredentialItem(
            provider: .onePassword, itemID: "shared", title: "Shared", username: "u",
            urls: ["https://vercel.app"]
        )

        let emptyPlan = Store.planFill(
            items: [empty],
            frameURL: nil,
            isCrossSite: false,
            confirmationPrompt: "Fill login?",
            pageURL: nil
        )
        #expect(emptyPlan.action == .fill(empty))
        #expect(emptyPlan.notes.isEmpty)

        let badPlan = Store.planFill(
            items: [unparseable],
            frameURL: nil,
            isCrossSite: false,
            confirmationPrompt: "Fill login?",
            pageURL: nil
        )
        #expect(badPlan.action == .fill(unparseable))
        #expect(badPlan.notes.isEmpty)

        let multiPlan = Store.planFill(
            items: [empty, unparseable, bareShared],
            frameURL: nil,
            isCrossSite: false,
            confirmationPrompt: "Fill login?",
            pageURL: nil
        )
        #expect(multiPlan.action == .choose)
        #expect(multiPlan.notes[empty.id] == nil)
        #expect(multiPlan.notes[unparseable.id] == nil)
        #expect(multiPlan.notes[bareShared.id] == "Shared host match: saved for vercel.app")
    }

    @Test
    func bitwardenVersionParsingAndBiometricThreshold() {
        let old = PCodeBitwardenVersion(parsing: "2026.8.0\n")
        #expect(old?.major == 2026)
        #expect(old?.minor == 8)
        #expect(old?.patch == 0)
        #expect(old?.raw == "2026.8.0")
        #expect(old?.supportsBiometricUnlock == false)

        let minSupported = PCodeBitwardenVersion(parsing: "2026.10.0")
        #expect(minSupported?.supportsBiometricUnlock == true)

        let newer = PCodeBitwardenVersion(parsing: "v2026.11.1-beta.1")
        #expect(newer?.raw == "2026.11.1-beta.1")
        #expect(newer?.supportsBiometricUnlock == true)

        let olderMajor = PCodeBitwardenVersion(parsing: "2025.12.1")
        #expect(olderMajor?.supportsBiometricUnlock == false)

        // Equatable and Comparable agree when patch is omitted vs explicit 0.
        #expect(PCodeBitwardenVersion(parsing: "2026.10") == PCodeBitwardenVersion.minimumBiometric)

        #expect(PCodeBitwardenVersion(parsing: "") == nil)
        #expect(PCodeBitwardenVersion(parsing: "not-a-version") == nil)
        #expect(PCodeBitwardenVersion(parsing: "2026.foo.10") == nil)
        #expect(PCodeBitwardenVersion(parsing: "-2026.10.0") == nil)
        #expect(PCodeBitwardenVersion(parsing: "2026.-1.0") == nil)
        #expect(PCodeBitwardenVersion(parsing: "2026.10.0.1") == nil)
    }

    @Test
    func bitwardenBiometricFallbackReasonFiltersInquirerNoise() {
        let inquirerNoise = """
        (node:12345) [DEP0040] DeprecationWarning: The `punycode` module is deprecated.
        (Use `node --trace-deprecation ...` to show where the warning was created)
        \u{001B}[32m?\u{001B}[39m Master password: [input is hidden] node:internal/readline/interface:579
              throw new ERR_USE_AFTER_CLOSE('readline');
              ^

        Error [ERR_USE_AFTER_CLOSE]: readline was closed
            at Interface.pause (node:internal/readline/interface:579:13)
        {
          code: 'ERR_USE_AFTER_CLOSE'
        }

        Node.js v26.8.1
        """
        #expect(PCodeCredentialParser.bitwardenBiometricFallbackReason(stderr: inquirerNoise) == nil)
        #expect(PCodeCredentialParser.bitwardenBiometricFallbackReason(stderr: "ExitPromptError: User force closed") == nil)
        #expect(PCodeCredentialParser.bitwardenBiometricFallbackReason(stderr: "") == nil)
        #expect(
            PCodeCredentialParser.bitwardenBiometricFallbackReason(
                stderr: "You are not logged in.\n? Master password: [input is hidden]"
            ) == "You are not logged in."
        )
    }

    @Test
    func desktopUnlockCapturesRawOutputWithoutQuietOrNoninteraction() async throws {
        let fake = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: fake) }
        let script = """
        #!/bin/sh
        [ "$*" = 'unlock --raw' ] || exit 1
        [ -z "$BW_QUIET$BW_RESPONSE$BW_NOINTERACTION$BW_SESSION" ] || exit 1
        printf '%s' 'Unlocking with biometrics...' >&2
        printf '%s' 'synthetic-session'
        """
        try script.write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)
        let result = await PCodeCredentialService().unlockWithDesktop(using: fake)
        #expect(result == .unlocked)
        #expect(PCodeCredentialParser.bitwardenBiometricFallbackReason(stderr: "Unlocking with biometrics...\n? Master password:") == nil)
    }

    @Test
    func biometricFailureOffersManualSignInInsteadOfRequestingVaultPassword() throws {
        #expect(PCodeBitwardenBiometricResult.unlocked.failureMessage == nil)
        let upgrade = try #require(PCodeBitwardenBiometricResult.unsupportedVersion("2026.8.0").failureMessage)
        #expect(upgrade.contains("2026.10.0+"))
        for detail: String? in [nil, "IPC socket error"] {
            let message = try #require(PCodeBitwardenBiometricResult.unavailable(detail).failureMessage)
            #expect(message.contains(detail ?? "Bitwarden Desktop"))
            #expect(message.contains("sign in manually"))
            #expect(!message.contains("master password"))
        }
    }

    @Test
    func credentialCommandsStripNodeOverridesAndAmbientVaultSession() {
        let environment = PCodeCredentialService.cliEnvironment([
            "NODE_TLS_REJECT_UNAUTHORIZED": "0", "NODE_OPTIONS": "--inspect", "NODE_PATH": "/tmp/modules",
            "BW_QUIET": "true", "BW_RESPONSE": "true", "BW_CLEANEXIT": "true", "BW_RAW": "true",
            "BW_SESSION": "dummy", "HOME": "/example", "NODE_EXTRA_CA_CERTS": "/example/ca.pem",
        ])
        #expect(environment == ["HOME": "/example", "NODE_EXTRA_CA_CERTS": "/example/ca.pem"])
    }

    @Test
    func bitwardenLookupSendsOnlySchemeAndHost() {
        let site = PCodeCredentialService.siteOnly(url("https://user:pw@github.com:8443/login?code=secret#frag"))
        #expect(site == "https://github.com:8443")
    }

    @Test
    func parsesOnePasswordListFilteringByHost() throws {
        let json = """
        [
          {"id": "a1", "title": "GitHub", "additional_information": "octocat",
           "urls": [{"primary": true, "href": "https://github.com"}]},
          {"id": "b2", "title": "Lookalike", "additional_information": "x",
           "urls": [{"href": "https://evilgithub.com"}]},
          {"id": "c3", "title": "No URL"}
        ]
        """
        let items = try PCodeCredentialParser.onePasswordList(Data(json.utf8), pageURL: url("https://github.com/login"))
        #expect(items.map(\.itemID) == ["a1"])
        #expect(items.first?.username == "octocat")
        #expect(items.first?.provider == .onePassword)
    }

    @Test
    func parsesOnePasswordItemSecrets() throws {
        let json = """
        {"id": "a1", "urls": [{"href": "https://github.com"}], "fields": [
          {"id": "notesPlain", "purpose": "NOTES", "value": "ignore"},
          {"id": "username", "type": "STRING", "purpose": "USERNAME", "value": "octocat"},
          {"id": "password", "type": "CONCEALED", "purpose": "PASSWORD", "value": "hunter2"},
          {"id": "otp", "type": "OTP", "value": "otpauth://totp/x", "totp": "123456"}
        ]}
        """
        let parsed = try PCodeCredentialParser.onePasswordItem(Data(json.utf8))
        #expect(parsed.secret.username == "octocat")
        #expect(parsed.secret.password == "hunter2")
        #expect(parsed.secret.totp == "123456")
        #expect(parsed.urls == ["https://github.com"])
    }

    @Test
    func parsesBitwardenListAndItem() throws {
        let list = """
        [
          {"id": "bw1", "name": "GitHub", "type": 1,
           "login": {"username": "octocat", "password": "hunter2", "uris": [{"match": null, "uri": "https://github.com"}]}},
          {"id": "note", "name": "Secure note", "type": 2}
        ]
        """
        let items = try PCodeCredentialParser.bitwardenList(Data(list.utf8), pageURL: url("https://github.com/login"))
        #expect(items.map(\.itemID) == ["bw1"])
        #expect(items.first?.username == "octocat")

        let item = """
        {"id": "bw1", "login": {"username": "octocat", "password": "hunter2", "totp": "JBSWY3DPEHPK3PXP",
         "uris": [{"uri": "github.com"}]}}
        """
        let parsed = try PCodeCredentialParser.bitwardenItem(Data(item.utf8), pageURL: url("https://github.com"))
        #expect(parsed.secret.password == "hunter2")
        #expect(parsed.secret.totp.isEmpty)
        #expect(parsed.hasTOTP)
        #expect(parsed.urls == ["github.com"])

        #expect(PCodeCredentialParser.bitwardenStatus(Data(#"{"status":"locked"}"#.utf8)) == "locked")
    }

    @Test
    func bitwardenRechecksEachURIRuleForBothLookupAndRelease() throws {
        let page = url("https://auth.example.org/login")
        let cases: [(String, Int, Bool)] = [
            ("https://example.org", 0, true), ("example.org", 1, false),
            ("auth.example.org", 1, true), ("auth.example.org:8443", 1, false),
            ("https://auth.example.org/log", 2, true), ("https://auth.example.org/admin", 2, false),
            ("https://auth.example.org/login", 3, true), ("https://auth.example.org/", 3, false),
            ("https://auth.example.org/login", 4, false), ("https://auth.example.org", 5, false),
            ("https://auth.example.org", 77, false), ("https://other.example.org", 0, false),
        ]
        for (uri, match, allowed) in cases {
            let row = """
            {"id":"one","login":{"uris":[{"uri":"\(uri)","match":\(match)},{"uri":"https://example.org","match":5}]}}
            """
            let list = try PCodeCredentialParser.bitwardenList(Data("[\(row)]".utf8), pageURL: page)
            let item = try PCodeCredentialParser.bitwardenItem(Data(row.utf8), pageURL: page)
            #expect(list.flatMap(\.urls) == (allowed ? [uri] : []))
            #expect(item.urls == (allowed ? [uri] : []))
            if match == 2 || match == 3 {
                let frame = try PCodeCredentialParser.bitwardenItem(Data(row.utf8), pageURL: page, embedded: true)
                #expect(frame.urls.isEmpty)
            }
        }
    }

    @Test
    func invalidJSONThrows() {
        #expect(throws: PCodeCredentialError.invalidOutput(.onePassword)) {
            try PCodeCredentialParser.onePasswordList(Data("nope".utf8), pageURL: URL(string: "https://x.com")!)
        }
    }

    @Test
    func summarizesOnePasswordStderr() {
        let stderr = "[ERROR] 2026/11/29 10:00:00 You are not currently signed in.\nmore"
        #expect(PCodeCredentialService.summarize(stderr: stderr) == "You are not currently signed in.")
        #expect(PCodeCredentialService.summarize(stderr: "") == "command failed")
    }

    // MARK: - JS bridge, run in a real WKWebView

    @MainActor
    private func loadPage(_ html: String) async throws -> PCodeInspectorBrowserStore {
        let store = PCodeBrowserTabTests.makeStore()
        store.installedCredentialProviders = [.bitwarden, .onePassword]
        try await Self.loadLoginPage(store, html)
        return store
    }

    /// WebKit can report !isLoading before the browser observes the committed URL.
    @MainActor static func loadLoginPage(
        _ store: PCodeInspectorBrowserStore, _ html: String, base: String = "https://example.com/login"
    ) async throws {
        store.settings.setCLIFillEnabled(true)
        // didCommit sets the URL before its main-actor callback invalidates the
        // previous document's fill. Starting a lookup in that gap cancels it.
        let previous = store.currentFillGeneration
        try await PCodeBrowserProfileTrustTests.loadAsUser(store.activeTab, html, base: base)
        for _ in 0..<100 {
            if store.currentFillGeneration != previous, store.activeTab.committedURL?.absoluteString == base,
               store.canFill, !store.webView.isLoading { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(store.currentFillGeneration != previous)
        try #require(store.activeTab.committedURL?.absoluteString == base && store.canFill && !store.webView.isLoading)
    }

    @MainActor
    private func bridge(_ store: PCodeInspectorBrowserStore, _ body: String, _ args: [String: Any] = [:]) async throws -> [String: Any] {
        let raw = try await store.webView.callAsyncJavaScript(
            "return (\(body));",
            arguments: args,
            in: nil,
            contentWorld: PCodeInspectorBrowserStore.agentWorld
        )
        return (raw as? [String: Any]) ?? [:]
    }

    @MainActor
    private func pageValue(_ store: PCodeInspectorBrowserStore, _ id: String) async throws -> String {
        let raw = try await store.webView.callAsyncJavaScript(
            "return document.getElementById(id).value;",
            arguments: ["id": id],
            in: nil,
            contentWorld: .page
        )
        return (raw as? String) ?? ""
    }

    @Test @MainActor
    func accountPickerDropsAuthorizationAfterExpiryDismissAndNavigation() async throws {
        let store = try await loadPage("<form><input type=password></form>")
        defer { store.teardown() }
        store.installedCredentialProviders = [.bitwarden]
        store.listItems = { provider, _ in
            ["a", "b"].map { PCodeCredentialItem(provider: provider, itemID: $0, title: $0, username: $0, urls: ["example.com"]) }
        }
        store.fetchSecret = { _, _, _ in
            Issue.record("A stale choice should not fetch a credential")
            throw PCodeCredentialError.itemDoesNotMatchPage
        }
        for reason in ["expired", "dismissed", "navigated", "disabled"] {
            store.beginFill(from: .bitwarden)
            for _ in 0..<100 where store.isFetchingCredentials { try await Task.sleep(for: .milliseconds(50)) }
            let choice = try #require(store.credentialChoices.first)
            weak let service = store.pickerService
            #expect(service != nil)
            switch reason {
            case "expired":
                store.pickerDeadline = ContinuousClock.now
                store.chooseCredential(choice) // A click queued before the timer resumed.
            case "dismissed": store.dismissCredentialChoices()
            case "disabled": store.settings.setCLIFillEnabled(false)
            default: store.handleDocumentCommitted(tabID: store.activeTab.id, url: nil)
            }
            #expect(service == nil)
            #expect(store.credentialChoices.isEmpty)
            store.chooseCredential(choice)
            #expect(!store.isFetchingCredentials)
        }
    }

    @Test @MainActor
    func changedPathCannotReceiveAnExactMatchAndFilledPageCannotLogSecrets() async throws {
        let store = try await loadPage("<form><input id='pass' type=password></form>")
        defer { store.teardown() }
        let tab = store.activeTab
        let secret = PCodeCredentialSecret(username: "", password: "fixture", totp: "")
        let url = try #require(await tab.describeLoginForm().pageURL)
        let refused = await tab.injectCredentials(origin: "https://example.com", secret: secret, expectedURL: "https://example.com/elsewhere")
        #expect(refused["ok"] as? Bool == false)
        #expect(try await pageValue(store, "pass") == "")
        let result = await tab.injectCredentials(origin: "https://example.com", secret: secret, expectedURL: url.absoluteString)
        #expect(result["ok"] as? Bool == true)
        tab.appendConsoleEntry(level: "log", message: "fixture")
        #expect(!tab.consoleEntries.contains { $0.message == "fixture" })
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<p>Done</p>")
        #expect(!tab.suppressCredentialDiagnostics)
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<p>Back</p>", base: url.absoluteString)
        #expect(tab.suppressCredentialDiagnostics)
    }

    @Test @MainActor
    func fillsUnrelatedSitesWithoutDomainRegistration() async throws {
        let store = PCodeBrowserTabTests.makeStore()
        defer { store.teardown() }
        store.installedCredentialProviders = [.bitwarden]
        let sites = ["https://accounts.example.org", "https://shop.example.co.uk", "https://tenant.github.io"]
        store.listItems = { provider, _ in
            sites.map { PCodeCredentialItem(provider: provider, itemID: $0, title: $0, username: "test", urls: [$0]) }
        }
        store.fetchSecret = { item, page, _ in
            #expect(page.host == URL(string: item.itemID)?.host)
            return PCodeCredentialSecret(username: "test", password: "fixture-" + item.itemID, totp: "")
        }
        for site in sites {
            try await Self.loadLoginPage(store, """
            <form><input autocomplete="username"><input id="pass" type="password" autocomplete="current-password">
            <button>Sign in</button></form>
            """, base: site + "/login")
            store.beginFill(from: .bitwarden)
            for _ in 0..<100 where store.isFetchingCredentials {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            #expect(try await pageValue(store, "pass") == "fixture-" + site, "\(site): \(store.fillStatus ?? "no status")")
        }
    }

    @Test @MainActor
    func choosingBitwardenForOTPDoesNotConsultOrReuseOnePassword() async throws {
        let store = try await loadPage("""
        <form><input id="otp" autocomplete="one-time-code"><button>Verify</button></form>
        """)
        defer { store.teardown() }
        store.installedCredentialProviders = [.onePassword, .bitwarden]
        let key = PCodeInspectorBrowserStore.fillMemoryKey(host: "example.com", profileID: store.activeTab.historyProfileID)
        store.lastFilledItemByHost[key] = PCodeCredentialItem(
            provider: .onePassword, itemID: "other", title: "Other", username: "other", urls: ["https://example.com"])
        var lookups: [PCodeCredentialProviderKind] = []
        store.listItems = { provider, _ in
            lookups.append(provider)
            return []
        }
        store.fetchSecret = { _, _, _ in
            Issue.record("Unexpected fetch from a different vault")
            throw PCodeCredentialError.itemDoesNotMatchPage
        }
        store.beginFill(from: .bitwarden)
        for _ in 0..<100 where store.isFetchingCredentials {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(!store.isFetchingCredentials)
        #expect(lookups == [.bitwarden], "\(store.fillStatus ?? "no status")")
        #expect(try await pageValue(store, "otp") == "")
    }

    @Test @MainActor
    func bridgeFillsLoginFormAndRedactsFilledFields() async throws {
        let store = try await loadPage("""
        <form>
          <input id="q" type="search" name="search" placeholder="Search">
          <input id="user" type="text" name="login" autocomplete="username">
          <input id="pass" type="password" autocomplete="current-password">
          <button>Sign in</button>
        </form>
        """)
        let shape = try await bridge(store, "window.__pcodeBrowser.describeLoginForm()")
        #expect(shape["origin"] as? String == "https://example.com")
        #expect(shape["username"] as? Bool == true)
        #expect(shape["password"] as? Bool == true)
        #expect(shape["otp"] as? Bool == false)

        let refused = try await bridge(
            store,
            "window.__pcodeBrowser.fillCredentials(origin, 'u', 'p', '')",
            ["origin": "https://evil.example"]
        )
        #expect(refused["ok"] as? Bool == false)
        #expect(try await pageValue(store, "pass") == "")

        let filled = try await bridge(
            store,
            "window.__pcodeBrowser.fillCredentials(origin, 'octocat', 'hunter2', '')",
            ["origin": "https://example.com"]
        )
        #expect(filled["ok"] as? Bool == true)
        #expect(filled["filled"] as? [String] == ["username", "password"])
        #expect(try await pageValue(store, "user") == "octocat")
        #expect(try await pageValue(store, "pass") == "hunter2")
        #expect(try await pageValue(store, "q") == "")

        let snapshot = await store.performRPCAction("snapshot", params: [:])
        let elements = (snapshot["elements"] as? String) ?? ""
        #expect(!elements.contains("octocat"))
        #expect(!elements.contains("hunter2"))
        #expect(elements.contains("[REDACTED]"))
    }

    /// Masking stops the agent reading a filled password, not submitting it. Until the user
    /// signs in (or the page navigates) agent input on the page is refused; reads still work.
    @Test @MainActor
    func agentCannotSubmitAFilledOrUserTypedPassword() async throws {
        let store = try await loadPage("""
        <form onsubmit="event.preventDefault(); document.title = 'submitted'">
          <input id="q" type="search" name="search" placeholder="Search">
          <input id="user" type="text" name="login" autocomplete="username">
          <input id="pass" type="password" autocomplete="current-password">
          <button>Sign in</button>
        </form>
        """)
        func buttonRef() async -> String? {
            let snapshot = await store.performRPCAction("snapshot", params: [:])
            let elements = (snapshot["elements"] as? String) ?? ""
            return elements.split(separator: "\n").first { $0.contains("\"Sign in\"") }
                .flatMap { $0.split(separator: " ").first }.map(String.init)
        }
        let before = try #require(await buttonRef())
        #expect(await store.performRPCAction("hover", params: ["ref": before])["ok"] as? Bool == true)

        let filled = try await bridge(
            store,
            "window.__pcodeBrowser.fillCredentials(origin, 'octocat', 'hunter2', '')",
            ["origin": "https://example.com"]
        )
        #expect(filled["ok"] as? Bool == true)
        let ref = try #require(await buttonRef())
        let click = await store.performRPCAction("click", params: ["ref": ref])
        #expect(click["ok"] as? Bool == false)
        #expect(click["pending_credential"] as? Bool == true)
        let press = await store.performRPCAction("click_at", params: ["x": 5, "y": 5])
        #expect(press["pending_credential"] as? Bool == true)
        #expect(try await store.webView.evaluateJavaScript("document.title") as? String != "submitted")

        // A single-page app that drops the login form after sign-in lifts the block, even
        // while it still holds a reference to the filled fields.
        _ = try await store.webView.evaluateJavaScript(
            "window.kept = document.querySelector('form'); window.kept.remove(); "
                + "document.body.insertAdjacentHTML('beforeend', '<button>Next</button>')"
        )
        let after = await store.performRPCAction("snapshot", params: [:])
        let nextRef = try #require(((after["elements"] as? String) ?? "").split(separator: "\n")
            .first { $0.contains("\"Next\"") }.flatMap { $0.split(separator: " ").first }.map(String.init))
        let next = await store.performRPCAction("click", params: ["ref": nextRef])
        #expect(next["pending_credential"] == nil, "\(next)")

        // A password the user typed themselves (no fill involved) blocks just the same.
        let typedStore = try await loadPage("""
        <form><input id="pass" type="password"><button>Sign in</button></form>
        """)
        _ = try await typedStore.webView.evaluateJavaScript(
            "document.getElementById('pass').value = 'hunter2'; document.getElementById('pass').type = 'text'"
        )
        let typedSnapshot = await typedStore.performRPCAction("snapshot", params: [:])
        let typedRef = try #require(((typedSnapshot["elements"] as? String) ?? "").split(separator: "\n")
            .first { $0.contains("\"Sign in\"") }.flatMap { $0.split(separator: " ").first }.map(String.init))
        let typedClick = await typedStore.performRPCAction("click", params: ["ref": typedRef])
        #expect(typedClick["pending_credential"] as? Bool == true)

        // Clearing the field lifts the block.
        _ = try await typedStore.webView.evaluateJavaScript("document.getElementById('pass').value = ''")
        let cleared = await typedStore.performRPCAction("click", params: ["ref": typedRef])
        #expect(cleared["pending_credential"] == nil, "\(cleared)")
    }

    @Test @MainActor
    func bridgeFillsSplitOTPBoxesAndSkipsSignupForms() async throws {
        let otpStore = try await loadPage("""
        <div><span><input id="d0" maxlength="1"></span><span><input id="d1" maxlength="1"></span>
        <span><input id="d2" maxlength="1"></span><span><input id="d3" maxlength="1"></span>
        <span><input id="d4" maxlength="1"></span><span><input id="d5" maxlength="1"></span></div>
        """)
        let shape = try await bridge(otpStore, "window.__pcodeBrowser.describeLoginForm()")
        #expect(shape["otp"] as? Bool == true)
        #expect(shape["username"] as? Bool == false)
        let filled = try await bridge(
            otpStore,
            "window.__pcodeBrowser.fillCredentials(origin, 'octocat', 'hunter2', '123456')",
            ["origin": "https://example.com"]
        )
        #expect(filled["filled"] as? [String] == ["one-time code"])
        #expect(try await pageValue(otpStore, "d0") == "1")
        #expect(try await pageValue(otpStore, "d5") == "6")

        let signup = try await loadPage("""
        <form><input id="email" type="email"><input id="pw" type="password" autocomplete="new-password"></form>
        """)
        let signupShape = try await bridge(signup, "window.__pcodeBrowser.describeLoginForm()")
        #expect(signupShape["password"] as? Bool == false)
        #expect(signupShape["username"] as? Bool == false)
        _ = try await bridge(
            signup,
            "window.__pcodeBrowser.fillCredentials(origin, 'octocat', 'hunter2', '')",
            ["origin": "https://example.com"]
        )
        #expect(try await pageValue(signup, "pw") == "")
    }

    @Test @MainActor
    func bridgeIgnoresCheckoutSearchAndSignupLookalikes() async throws {
        let checkout = try await loadPage("""
        <input id="q" type="text" name="q">
        <input id="fp" type="text" name="footprint">
        <input id="cvv" type="text" name="security_code" maxlength="4">
        <input id="pass" type="password">
        """)
        let shape = try await bridge(checkout, "window.__pcodeBrowser.describeLoginForm()")
        #expect(shape["otp"] as? Bool == false)
        #expect(shape["username"] as? Bool == false)
        #expect(shape["href"] as? String == "https://example.com/login")

        let signup = try await loadPage("""
        <form><input id="email" type="email"><input type="password"><input type="password"></form>
        """)
        let signupShape = try await bridge(signup, "window.__pcodeBrowser.describeLoginForm()")
        #expect(signupShape["password"] as? Bool == false)
        #expect(signupShape["username"] as? Bool == false)
    }

    @Test @MainActor
    func maskedCardCodesAndRegistrationFieldsNeverReceiveLoginCredentials() async throws {
        let store = try await loadPage("""
        <form><input id="contact" type=email><input type=password id="cvv" autocomplete="cc-csc"></form>
        <form><input id="new-user" type=email><input id="new-pass" type=password autocomplete="current-password"><button>Create account</button></form>
        <form><input id="user" autocomplete="username"><input id="pass" type=password></form>
        """)
        defer { store.teardown() }
        let result = try await bridge(store, "window.__pcodeBrowser.fillCredentials('https://example.com', 'user', 'secret', '')")
        #expect(result["ok"] as? Bool == true)
        for id in ["contact", "cvv", "new-user", "new-pass"] {
            #expect(try await pageValue(store, id) == "")
        }
        #expect(try await pageValue(store, "user") == "user")
        #expect(try await pageValue(store, "pass") == "secret")
    }

    @Test @MainActor
    func ambiguousLoginFormsRequireFocus() async throws {
        let store = try await loadPage("""
        <form><input id="a" type=password></form><form><input id="b" type=password></form>
        """)
        defer { store.teardown() }
        let fill = "window.__pcodeBrowser.fillCredentials('https://example.com', '', 'secret', '')"
        #expect(try await bridge(store, fill)["ok"] as? Bool == false)
        _ = try await store.webView.evaluateJavaScript("document.getElementById('b').focus()")
        #expect(try await bridge(store, fill)["ok"] as? Bool == true)
        #expect(try await pageValue(store, "a") == "")
        #expect(try await pageValue(store, "b") == "secret")
    }

    @Test @MainActor
    func disablingCLIFillDuringUnlockPreventsInjectionAndRetry() async throws {
        let store = try await loadPage("<form><input id='pw' type=password></form>")
        defer { store.teardown() }
        let tab = store.activeTab
        let target = try #require(await store.findFillTarget(in: tab).target)
        let item = PCodeCredentialItem(provider: .bitwarden, itemID: "1", title: "Example", username: "", urls: ["example.com"])
        let settings = store.settings
        var fetches = 0
        store.fetchSecret = { _, _, _ in
            fetches += 1
            settings.setCLIFillEnabled(false)
            return PCodeCredentialSecret(username: "", password: "fixture", totp: "")
        }
        await store.fill(item, target: target, in: tab, generation: store.currentFillGeneration)
        #expect(!store.canFill)
        #expect(store.fillStatus == nil)
        await store.fill(item, target: target, in: tab, generation: store.currentFillGeneration)
        #expect(fetches == 1)
        #expect(try await pageValue(store, "pw") == "")
    }

    @Test @MainActor
    func changingFocusDuringUnlockCannotRedirectTheFill() async throws {
        let store = try await loadPage("""
        <form><input id="a" type=password></form><form><input id="b" type=password></form>
        """)
        defer { store.teardown() }
        let tab = store.activeTab
        _ = try await tab.webView.evaluateJavaScript("document.getElementById('a').focus()")
        let target = try #require(await store.findFillTarget(in: tab).target)
        let item = PCodeCredentialItem(provider: .bitwarden, itemID: "1", title: "Example", username: "", urls: ["example.com"])
        store.fetchSecret = { _, _, _ in
            _ = try await tab.webView.evaluateJavaScript("document.getElementById('b').focus()")
            return PCodeCredentialSecret(username: "", password: "fixture", totp: "")
        }
        await store.fill(item, target: target, in: tab, generation: store.currentFillGeneration)
        #expect(store.fillStatus?.contains("form changed") == true)
        #expect(try await pageValue(store, "a") == "")
        #expect(try await pageValue(store, "b") == "")
    }

    @Test @MainActor
    func usernameInputCannotMoveThePasswordToAnotherForm() async throws {
        let store = try await loadPage("""
        <form><input id="user" autocomplete="username"><input type=password id="pass"></form>
        <form id="other"></form>
        <script>document.getElementById('user').oninput = () => {
          document.getElementById('other').append(document.getElementById('pass'));
        };</script>
        """)
        defer { store.teardown() }
        let result = try await bridge(store, "window.__pcodeBrowser.fillCredentials('https://example.com', 'user', 'fixture', '')")
        #expect(result["ok"] as? Bool == false)
        #expect(try await pageValue(store, "pass") == "")
    }

    @Test @MainActor
    func bridgeRefusesAmbiguousAndNonLoginControls() async throws {
        let store = try await loadPage("<p>Test forms</p>")
        defer { store.teardown() }
        for html in [
            "<input type=password name=passcode>",
            "<input type=password name=otp>",
            "<form><input type=password name=code><button>Place order</button></form>",
            "<form><input type=password><button>Sign in</button><button>Create account</button></form>",
            "<form><input autocomplete=username></form><form><input autocomplete=username></form>",
            "<form><input autocomplete=one-time-code></form><form><input autocomplete=one-time-code></form>",
        ] {
            _ = try await store.webView.callAsyncJavaScript("document.body.innerHTML = html;", arguments: ["html": html], contentWorld: .page)
            let form = await store.activeTab.describeLoginForm()
            #expect(!form.hasFillableFields, "Unexpected fill: \(html)")
        }
    }

    @Test @MainActor
    func bridgeRedactsPageCopiesOfFilledValues() async throws {
        let store = try await loadPage("""
        <form><input id="user" autocomplete="username"><input id="pass" type="password"></form>
        <input id="shown" type="text" placeholder="Shown password"><p id="chip"></p>
        """)
        _ = try await bridge(
            store,
            "window.__pcodeBrowser.fillCredentials(origin, 'octocat', 'hunter2-long', '')",
            ["origin": "https://example.com"]
        )
        // The page copies the secret into an untainted field and the username into text.
        _ = try await store.webView.callAsyncJavaScript(
            "document.getElementById('shown').value = document.getElementById('pass').value;"
                + "document.getElementById('chip').textContent = 'Signed in as ' + document.getElementById('user').value;",
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        let snapshot = await store.performRPCAction("snapshot", params: [:])
        let elements = (snapshot["elements"] as? String) ?? ""
        let text = (snapshot["text"] as? String) ?? ""
        #expect(!elements.contains("hunter2-long"))
        #expect(!text.contains("octocat"))
        #expect(text.contains("Signed in as [REDACTED]"))
    }

    @Test @MainActor
    func authWallKeyIgnoresQueryAndFragment() {
        let a = PCodeInspectorBrowserStore.authWallKey(for: url("https://github.com/login?return_to=%2Fa#x"))
        let b = PCodeInspectorBrowserStore.authWallKey(for: url("https://github.com/login?return_to=%2Fb"))
        #expect(a == b)
        #expect(a == "https://github.com/login")
    }

    @Test @MainActor
    func authWallCheckRunsAfterNavigationClicksAndSubmits() {
        let ok: [String: Any] = ["ok": true]
        let failed: [String: Any] = ["ok": false]
        #expect(PCodeInspectorBrowserStore.triggersAuthWallCheck(action: "navigate", params: [:], result: ok))
        #expect(PCodeInspectorBrowserStore.triggersAuthWallCheck(action: "click", params: [:], result: ok))
        #expect(PCodeInspectorBrowserStore.triggersAuthWallCheck(action: "type", params: ["submit": true], result: ok))
        #expect(!PCodeInspectorBrowserStore.triggersAuthWallCheck(action: "type", params: ["submit": false], result: ok))
        #expect(!PCodeInspectorBrowserStore.triggersAuthWallCheck(action: "snapshot", params: [:], result: ok))
        #expect(!PCodeInspectorBrowserStore.triggersAuthWallCheck(action: "navigate", params: [:], result: failed))
    }

    @Test @MainActor
    func bridgeDetectsMasksAndFillsOpenShadowDOMLoginFields() async throws {
        let store = try await loadPage("""
        <div id="host"></div>
        <script>
          const root = document.getElementById('host').attachShadow({ mode: 'open' });
          root.innerHTML = `
            <form>
              <input id="shadow-user" type="email" autocomplete="username">
              <input id="shadow-pass" type="password" autocomplete="current-password">
            </form>
            <div id="nested"></div>
          `;
          const nested = root.getElementById('nested').attachShadow({ mode: 'open' });
          nested.innerHTML = `<input id="shadow-otp" type="text" autocomplete="one-time-code">`;
        </script>
        """)

        let shape = try await bridge(store, "window.__pcodeBrowser.describeLoginForm()")
        #expect(shape["username"] as? Bool == true)
        #expect(shape["password"] as? Bool == true)
        #expect(shape["otp"] as? Bool == true)

        let hasPw = try await bridge(store, "window.__pcodeBrowser.hasPasswordField()")
        #expect(hasPw["has_password_field"] as? Bool == true)

        // Masking blurs sensitive fields inside open shadow roots and restores them afterward.
        _ = try await bridge(store, "window.__pcodeBrowser.setSensitiveMask(true)")
        let maskedFilters = try await store.webView.callAsyncJavaScript(
            """
            const root = document.getElementById('host').shadowRoot;
            const nested = root.getElementById('nested').shadowRoot;
            return [
              root.getElementById('shadow-pass').style.filter,
              nested.getElementById('shadow-otp').style.filter
            ];
            """,
            arguments: [:],
            in: nil,
            contentWorld: .page
        ) as? [String]
        #expect(maskedFilters == ["blur(12px)", "blur(12px)"])

        _ = try await bridge(store, "window.__pcodeBrowser.setSensitiveMask(false)")
        let restoredFilter = try await store.webView.callAsyncJavaScript(
            "return document.getElementById('host').shadowRoot.getElementById('shadow-pass').style.filter;",
            arguments: [:],
            in: nil,
            contentWorld: .page
        ) as? String
        #expect(restoredFilter == "")

        // Credential fill writes into open shadow DOM inputs.
        let filled = try await bridge(
            store,
            "window.__pcodeBrowser.fillCredentials(origin, 'shadow-user@example.com', 's3cr3t', '654321')",
            ["origin": "https://example.com"]
        )
        #expect(filled["ok"] as? Bool == true)
        #expect(filled["filled"] as? [String] == ["username", "password", "one-time code"])

        let shadowValues = try await store.webView.callAsyncJavaScript(
            """
            const root = document.getElementById('host').shadowRoot;
            const nested = root.getElementById('nested').shadowRoot;
            return [
              root.getElementById('shadow-user').value,
              root.getElementById('shadow-pass').value,
              nested.getElementById('shadow-otp').value
            ];
            """,
            arguments: [:],
            in: nil,
            contentWorld: .page
        ) as? [String]
        #expect(shadowValues == ["shadow-user@example.com", "s3cr3t", "654321"])
    }
}
