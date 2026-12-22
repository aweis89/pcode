import Foundation
import Testing
import WebKit
@testable import Pcode

/// In-memory HTML only, with no credential provider, persistent website data, or real site.
@MainActor
struct PCodeBrowserAuthPageTests {
    private func makeTab() -> PCodeBrowserTab {
        PCodeBrowserTab(
            dataStore: .nonPersistent(),
            history: PCodeBrowserProfileTrustTests.makeHistory(),
            settings: PCodeBrowserProfileTrustTests.makeSettings()
        )
    }

    private func load(_ tab: PCodeBrowserTab, _ html: String, at url: String = "https://fixture.invalid/home") async throws {
        let previous = tab.documentSerial
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, html, base: url)
        for _ in 0..<100 {
            if tab.documentSerial != previous, tab.committedURL?.absoluteString == url,
               !tab.isLoading, !tab.webView.isLoading { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        Issue.record("Fixture did not finish committing")
    }

    @Test func onlyAStableCommittedDocumentCanResume() async throws {
        let tab = makeTab()
        defer { tab.teardown() }
        #expect(await tab.isSafeForSignedInRead() == false)
        #expect(!tab.hasWebView)
        try await load(tab, "<main><input type=search><a href='/login'>Sign in</a></main>")
        #expect(await tab.isSafeForSignedInRead())
        #expect(await tab.needsAuthenticationHandoff() == false)
        tab.userLoadInFlight = true
        #expect(await tab.isSafeForSignedInRead() == false)
        tab.userLoadInFlight = false
        tab.pendingNavigationChecks = 1
        #expect(await tab.isSafeForSignedInRead() == false)
        tab.pendingNavigationChecks = 0
        #expect(await tab.isSafeForSignedInRead())
        _ = try await tab.webView.evaluateJavaScript("history.pushState({}, '', '/sign-in')")
        #expect(await tab.isSafeForSignedInRead() == false)
        #expect(await tab.needsAuthenticationHandoff())
    }

    @Test func loginStepsAreDetectedWithoutReadingValues() async throws {
        let tab = makeTab()
        defer { tab.teardown() }
        for html in [
            "<input hidden autocomplete=username>",
            "<form><input type=email><button>Continue</button></form>",
            "<input type=hidden name=password>",
            "<input autocomplete=one-time-code>",
            "<label>Verification code<input></label>",
            "<input name=2fa_code>",
            "<iframe srcdoc='<input type=password>'></iframe>",
            """
            <div id=host></div><script>
            document.getElementById('host').attachShadow({mode:'open'}).innerHTML='<input hidden name=otp>';
            Document.prototype.querySelectorAll = () => [];
            Element.prototype.matches = () => false;
            </script>
            """
        ] {
            try await load(tab, html)
            #expect(await tab.isSafeForSignedInRead() == false, "\(html)")
            #expect(await tab.needsAuthenticationHandoff(), "\(html)")
        }
    }

    @Test func notEveryBlockedReadIsALoginPrompt() async throws {
        let tab = makeTab()
        defer { tab.teardown() }
        for html in [
            "<iframe srcdoc='<p>Video</p>'></iframe>",
            "<dialog open>Preferences</dialog>",
            "<div aria-modal=true>Choose language</div>",
            "<form><input type=email><button>Subscribe</button></form>"
        ] {
            try await load(tab, html)
            #expect(await tab.isSafeForSignedInRead() == false, "\(html)")
            #expect(await tab.needsAuthenticationHandoff() == false, "\(html)")
        }
    }

    /// Regression: signed-in Google pages always carry a hidden cookie-rotation iframe, so
    /// refusing every frame made page approval impossible there.
    @Test func unrenderedFramesDoNotBlockReviewButVisibleOrInputFramesDo() async throws {
        let tab = makeTab()
        defer { tab.teardown() }
        for html in [
            "<h1>Benefits</h1><iframe style='display:none' src='about:blank'></iframe>",
            "<h1>Benefits</h1><iframe width=0 height=0 style='border:0'></iframe>",
            "<h1>Benefits</h1><iframe style='visibility:hidden'></iframe>",
            "<h1>Benefits</h1><div hidden><iframe></iframe></div>"
        ] {
            try await load(tab, html)
            #expect(await tab.isSafeForSignedInRead(), "\(html)")
        }
        for html in [
            "<h1>Benefits</h1><iframe></iframe>",
            "<h1>Benefits</h1><iframe style='display:none' srcdoc='<input type=password>'></iframe>",
            "<h1>Benefits</h1><object style='display:none' data='about:blank'></object>",
            """
            <h1>Benefits</h1><div id=host></div><script>
            document.getElementById('host').attachShadow({mode:'closed'}).innerHTML='<iframe></iframe>';
            </script>
            """
        ] {
            try await load(tab, html)
            #expect(await tab.isSafeForSignedInRead() == false, "\(html)")
        }
    }

    /// Regression: apps keep closed dialogs in the page, so the person was told to close one
    /// that wasn't there. Fields inside them still count, and so does anything on screen.
    @Test func closedDialogsDoNotBlockReviewButOpenOnesDo() async throws {
        let tab = makeTab()
        defer { tab.teardown() }
        for html in [
            "<h1>Billing</h1><div role=dialog style='display:none'>Menu</div>",
            "<h1>Billing</h1><div hidden><div role=alertdialog aria-modal=true>Menu</div></div>",
            "<h1>Billing</h1><div role=dialog style='visibility:hidden'><p>Menu</p></div>"
        ] {
            try await load(tab, html)
            #expect(await tab.isSafeForSignedInRead(), "\(html)")
        }
        for (html, why) in [
            ("<div role=dialog>Menu</div>", "dialog"),
            // A common pattern: an empty wrapper whose contents are positioned on screen.
            ("<div role=dialog style='width:0;height:0'><p style='position:fixed;top:0'>Menu</p></div>", "dialog"),
            ("<div role=dialog style='display:contents'><p>Menu</p></div>", "dialog"),
            ("<div role=dialog style='visibility:hidden'><p style='visibility:visible'>Menu</p></div>", "dialog"),
            ("<div role=dialog style='opacity:0'>Menu</div>", "dialog"),
            // Pages that could disguise an open dialog, or send the check round in circles.
            ("<form><input type=hidden name=parentElement><div role=dialog>Menu</div></form>", "dialog"),
            ("<form><input name=parentNode><div role=dialog>Menu</div></form>", "dialog"),
            ("<style>#d{visibility:hidden}#d::before{content:'Menu';visibility:visible}</style><div id=d role=dialog></div>", "dialog"),
            ("<svg style='display:none'><g id=g role=dialog><text y=20>Menu</text></g></svg><svg><use href='#g'/></svg>", "dialog"),
            ("""
            <div id=host><p style='visibility:visible'>Menu</p></div><script>
            document.getElementById('host').attachShadow({mode:'open'}).innerHTML =
              '<div role=dialog style="visibility:hidden"><slot></slot></div>';
            </script>
            """, "dialog"),
            ("<div role=dialog style='display:none'><input type=password></div>", "login"),
            ("<div role=dialog style='display:none'><input type=email></div>", "field"),
            ("<meta http-equiv=refresh content='600'><p>Billing</p>", "refresh")
        ] {
            try await load(tab, html)
            #expect(await tab.signedInReadObstacle() == why, "\(html)")
            #expect(await tab.isSafeForSignedInRead() == false, "\(html)")
        }
    }

    /// The reason is for the person only: a page with one must still fail the actual gate.
    @Test func obstaclesAreNamedWithoutOpeningTheGate() async throws {
        let tab = makeTab()
        defer { tab.teardown() }
        for (html, why) in [
            ("<input type=password>", "login"), ("<h1>Benefits</h1><iframe></iframe>", "frame"),
            ("<div role=dialog>Welcome</div>", "dialog"), ("<input type=tel name=phone>", "field")
        ] {
            try await load(tab, html)
            #expect(await tab.signedInReadObstacle() == why, "\(html)")
            #expect(await tab.isSafeForSignedInRead() == false, "\(html)")
        }
        try await load(tab, "<h1>Benefits</h1>")
        #expect(await tab.signedInReadObstacle() == nil)
        #expect(await tab.isSafeForSignedInRead())
    }

    @Test func requestedPagesOpenDirectlyUnlessTheyCouldActOrSignIn() async throws {
        let origin = URL(string: "https://fixture.invalid/")!
        let tab = makeTab()
        defer { tab.teardown() }
        for path in ["availability", "calendar/u/0/r/week", "example/project/pull/42", "browse/TEST-9", "issues?page=2",
                     "project/example-production/services/billing/overview", "/", "lesson/3"] {
            let url = try #require(URL(string: path, relativeTo: origin)?.absoluteURL)
            #expect(PCodeBrowserAuthHandoff.suggestion(url, origin: origin) == url)
            try await load(tab, "<h1>Reviewed page</h1>", at: url.absoluteString)
            #expect(await tab.isSafeForSignedInRead())
        }
        for path in ["//other.invalid/home", "sign-in", "callback/home", "issues?page=3&state=sample",
                     "home#code", "issues?page=0", "issues?page=123456", "auth/project/pull/1",
                     "account/delete", "teams/4/remove", "invite/accept", "jobs/9/run", "Account/LogOff", "cart/addItem", "server/reboot",
                     "s/Ab3-xY9_kQ2-Zz81LmN0pQr-77abC", "caf%C3%A9",
                     "i/abcdefghij0123456789abcdef"] {
            let url = try #require(URL(string: path, relativeTo: origin)?.absoluteURL)
            #expect(PCodeBrowserAuthHandoff.suggestion(url, origin: origin) == nil)
        }
    }

    @Test func addressesMatchTheFormWebKitCommits() throws {
        for raw in ["https://fixture.invalid", "HTTPS://Fixture.invalid:443", "https://fixture.invalid/"] {
            let url = PCodeBrowserAuthHandoff.canonical(try #require(URL(string: raw)))
            #expect(url.absoluteString == "https://fixture.invalid/")
        }
        let page = try #require(URL(string: "https://fixture.invalid/Billing?page=2"))
        #expect(PCodeBrowserAuthHandoff.canonical(page) == page)
    }

    @Test func denyInsecureAndIntermediateRoutesEvenWithoutForms() async throws {
        let tab = makeTab()
        defer { tab.teardown() }
        for url in [
            "http://fixture.invalid/home", "https://fixture.invalid/home?code=example",
            "https://fixture.invalid/home#access_token=example", "https://fixture.invalid/oauth2/authorize",
            "https://fixture.invalid/redirect", "https://fixture.invalid/call%62ack",
            "https://fixture.invalid/auth", "https://fixture.invalid/challenge"
        ] {
            try await load(tab, "<p>Waiting</p>", at: url)
            #expect(await tab.isSafeForSignedInRead() == false, "\(url)")
        }
    }
}
