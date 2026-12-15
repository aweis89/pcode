import AppKit
import Foundation
import PDFKit
import Testing
import WebKit
@testable import Ghostty

@MainActor
struct PCodeBrowserPrintAndPasskeyTests {
    // MARK: - Printing

    @Test func jobTitleUsesPageTitleThenURLHostOrFilename() {
        #expect(PCodeBrowserPrint.jobTitle(
            pageTitle: "  Invoice #42  ",
            url: URL(string: "https://billing.example.com/42")
        ) == "Invoice #42")
        #expect(PCodeBrowserPrint.jobTitle(
            pageTitle: "   ",
            url: URL(string: "https://docs.example.com/guide")
        ) == "docs.example.com")
        #expect(PCodeBrowserPrint.jobTitle(
            pageTitle: "",
            url: URL(fileURLWithPath: "/tmp/report.pdf")
        ) == "report.pdf")
        #expect(PCodeBrowserPrint.jobTitle(pageTitle: "", url: nil) == nil)
    }

    @Test func canPrintRequiresOpenTabWithLoadedPageOrPDF() throws {
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }

        #expect(!tab.canPrint)

        tab.currentURLString = "https://example.com/"
        // WebView not built yet
        #expect(!tab.canPrint)

        _ = tab.webView
        #expect(tab.canPrint)

        tab.currentURLString = ""
        let pdf = try #require(Self.samplePDFDocument())
        tab.pdfDocument = pdf
        #expect(tab.canPrint)

        tab.teardown()
        #expect(!tab.canPrint)
    }

    @Test func printPageRoutesToWebViewAndGuardsReentrancy() {
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }

        let view = tab.webView
        tab.currentURLString = "https://example.com/receipt"
        tab.pageTitle = "Receipt"

        var calls: [(WKWebView, String?)] = []
        var pendingFinish: (@MainActor (Bool) -> Void)?
        tab.printRequestHandler = { webView, _, title, finish in
            calls.append((webView, title))
            pendingFinish = finish
        }

        var firstResult: Bool?
        #expect(tab.printPage { firstResult = $0 })
        #expect(tab.isPrinting)
        #expect(calls.count == 1)
        #expect(calls[0].0 === view)
        #expect(calls[0].1 == "Receipt")

        // A second print while one is in flight is rejected cleanly.
        var secondResult: Bool?
        #expect(!tab.printPage { secondResult = $0 })
        #expect(secondResult == false)
        #expect(calls.count == 1)

        pendingFinish?(true)
        #expect(firstResult == true)
        #expect(!tab.isPrinting)
    }

    @Test func printPagePrefersNativePDFWhenPresent() throws {
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }

        let pdf = try #require(Self.samplePDFDocument())
        tab.pdfDocument = pdf
        tab.pageTitle = "Quarterly Report"

        var webCalls = 0
        var pdfCalls: [(PDFDocument, String?)] = []
        tab.printRequestHandler = { _, _, _, finish in
            webCalls += 1
            finish(true)
        }
        tab.printPDFRequestHandler = { doc, title, finish in
            pdfCalls.append((doc, title))
            finish(true)
        }

        var result: Bool?
        #expect(tab.printPage { result = $0 })
        #expect(result == true)
        #expect(webCalls == 0)
        #expect(pdfCalls.count == 1)
        #expect(pdfCalls[0].0 === pdf)
        #expect(pdfCalls[0].1 == "Quarterly Report")
        #expect(!tab.isPrinting)
    }

    @Test func windowPrintInWebViewTriggersDelegateAndResumesScript() async throws {
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }

        try await PCodeBrowserProfileTrustTests.loadAsUser(
            tab,
            "<title>Printable Doc</title><p>Hello print</p>",
            base: "https://example.com/doc"
        )

        var receivedView: WKWebView?
        var receivedFrame: AnyObject?
        var receivedTitle: String?
        var completedHandler = false
        tab.printRequestHandler = { webView, frame, title, finish in
            receivedView = webView
            receivedFrame = frame
            receivedTitle = title
            DispatchQueue.main.async {
                completedHandler = true
                finish(true)
            }
        }

        let resumed = try await tab.webView.evaluateJavaScript("""
            (() => {
              window.print();
              return 'resumed';
            })()
            """) as? String

        #expect(receivedView === tab.webView)
        #expect(receivedFrame != nil)
        #expect(receivedTitle == "Printable Doc")
        #expect(completedHandler)
        #expect(resumed == "resumed")
        #expect(!tab.isPrinting)
    }

    @Test func pageInitiatedPrintIsDismissedWhileAgentIsActing() {
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }

        let view = tab.webView
        tab.currentURLString = "https://example.com/auto"
        tab.activeAgentActions = 1

        var handlerCalled = false
        tab.printRequestHandler = { _, _, _, finish in
            handlerCalled = true
            finish(true)
        }

        var completed: Bool?
        let started = tab.printWebView(view, frame: nil, initiatedByPage: true) { completed = $0 }
        #expect(!started)
        #expect(completed == false)
        #expect(!handlerCalled)
        #expect(tab.consoleEntries.contains { $0.message.contains("Page print() dismissed automatically") })
    }

    @Test func pagePrintRateLimitsRunawayLoopsAndRejectsForeignWebViews() {
        var guardState = PCodeBrowserPrint.PagePrintGuard()
        let t0 = Date(timeIntervalSince1970: 1000)
        let first = guardState.allow(at: t0)
        let second = guardState.allow(at: t0.addingTimeInterval(1))
        // Third call inside the window suppresses runaway window.print() loops.
        let third = guardState.allow(at: t0.addingTimeInterval(2))
        #expect(first)
        #expect(second)
        #expect(!third)
        #expect(guardState.isSuppressed)

        // Two consecutive cancellations also suppress.
        var cancelGuard = PCodeBrowserPrint.PagePrintGuard()
        let cancelFirst = cancelGuard.allow(at: t0)
        cancelGuard.recordCompletion(success: false)
        let cancelSecond = cancelGuard.allow(at: t0.addingTimeInterval(20))
        cancelGuard.recordCompletion(success: false)
        let cancelThird = cancelGuard.allow(at: t0.addingTimeInterval(40))
        #expect(cancelFirst)
        #expect(cancelSecond)
        #expect(!cancelThird)

        // Foreign webView is rejected for page-initiated print.
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }
        _ = tab.webView
        var called = false
        tab.printRequestHandler = { _, _, _, finish in
            called = true
            finish(true)
        }
        let foreign = WKWebView()
        #expect(!tab.printWebView(foreign, frame: nil, initiatedByPage: true))
        #expect(!called)
    }

    @Test func printMenuInstallsInFileMenuWithoutKeyEquivalent() throws {
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(NSMenuItem(title: "New Session", action: nil, keyEquivalent: "n"))

        PCodeBrowserPrintMenu.shared.installInFileMenu(fileMenu)
        PCodeBrowserPrintMenu.shared.installInFileMenu(fileMenu)

        let items = fileMenu.items.filter { $0.title == PCodeBrowserPrintMenu.title }
        #expect(items.count == 1)
        let item = try #require(items.first)
        #expect(item.keyEquivalent == "")
        #expect(item.target === PCodeBrowserPrintMenu.shared)
    }

    // MARK: - Passkey Fallback

    @Test func passkeyFailureEventParsesValidPayloadsAndRejectsMalformed() {
        let getEvent = PCodeBrowserPasskey.FailureEvent(body: [
            "op": "get",
            "errorName": "NotAllowedError",
            "mediation": "optional",
        ])
        #expect(getEvent == .init(operation: .get, errorName: "NotAllowedError", mediation: "optional"))

        let createEvent = PCodeBrowserPasskey.FailureEvent(body: [
            "op": "create",
            "errorName": "NotSupportedError",
            "mediation": "",
        ])
        #expect(createEvent == .init(operation: .create, errorName: "NotSupportedError", mediation: nil))

        #expect(PCodeBrowserPasskey.FailureEvent(body: ["op": "store", "errorName": "NotAllowedError"]) == nil)
        #expect(PCodeBrowserPasskey.FailureEvent(body: ["op": "get", "errorName": ""]) == nil)
        #expect(PCodeBrowserPasskey.FailureEvent(body: "not-a-dict") == nil)
    }

    @Test func passkeyFallbackDecisionFiltersErrorsMediationURLAndRateLimits() throws {
        let loginURL = try #require(URL(string: "https://auth.example.com/login"))
        let retryURL = try #require(URL(string: "https://auth.example.com/login?attempt=2#step"))
        let settingsURL = try #require(URL(string: "https://auth.example.com/settings/passkeys"))

        let notAllowed = PCodeBrowserPasskey.FailureEvent(operation: .get, errorName: "NotAllowedError")
        let notSupported = PCodeBrowserPasskey.FailureEvent(operation: .create, errorName: "NotSupportedError")
        let aborted = PCodeBrowserPasskey.FailureEvent(operation: .get, errorName: "AbortError")
        let invalidState = PCodeBrowserPasskey.FailureEvent(operation: .create, errorName: "InvalidStateError")
        let conditional = PCodeBrowserPasskey.FailureEvent(
            operation: .get,
            errorName: "NotAllowedError",
            mediation: "conditional"
        )

        // Unsupported errors and conditional mediation are ignored.
        #expect(PCodeBrowserPasskey.shouldOfferSafariFallback(
            for: aborted, pageURL: loginURL, documentSerial: 1, offeredPageKeys: []
        ) == nil)
        #expect(PCodeBrowserPasskey.shouldOfferSafariFallback(
            for: invalidState, pageURL: loginURL, documentSerial: 1, offeredPageKeys: []
        ) == nil)
        #expect(PCodeBrowserPasskey.shouldOfferSafariFallback(
            for: conditional, pageURL: loginURL, documentSerial: 1, offeredPageKeys: []
        ) == nil)

        // Non-web and insecure plain http:// URLs are ignored; localhost http:// is allowed.
        #expect(PCodeBrowserPasskey.shouldOfferSafariFallback(
            for: notAllowed, pageURL: URL(string: "about:blank"), documentSerial: 1, offeredPageKeys: []
        ) == nil)
        #expect(PCodeBrowserPasskey.shouldOfferSafariFallback(
            for: notAllowed, pageURL: URL(fileURLWithPath: "/tmp/index.html"), documentSerial: 1, offeredPageKeys: []
        ) == nil)
        #expect(PCodeBrowserPasskey.shouldOfferSafariFallback(
            for: notAllowed, pageURL: URL(string: "http://insecure.example.com/login"), documentSerial: 1, offeredPageKeys: []
        ) == nil)
        #expect(PCodeBrowserPasskey.shouldOfferSafariFallback(
            for: notAllowed, pageURL: URL(string: "http://localhost:3000/login"), documentSerial: 1, offeredPageKeys: []
        ) != nil)

        // SPA path change dismisses active banner; query change on same path keeps it.
        let prompt = PCodeBrowserPasskey.Prompt(url: loginURL, operation: .get)
        #expect(!PCodeBrowserPasskey.shouldDismissPrompt(prompt, currentURL: retryURL))
        #expect(PCodeBrowserPasskey.shouldDismissPrompt(prompt, currentURL: settingsURL))

        // First failure on a page offers the fallback and produces a stable rate-limit key.
        let firstKey = try #require(PCodeBrowserPasskey.shouldOfferSafariFallback(
            for: notAllowed, pageURL: loginURL, documentSerial: 1, offeredPageKeys: []
        ))
        let offered: Set<String> = [firstKey]

        // Repeated failures on the same page (including query/fragment changes) are rate-limited.
        #expect(PCodeBrowserPasskey.shouldOfferSafariFallback(
            for: notAllowed, pageURL: loginURL, documentSerial: 1, offeredPageKeys: offered
        ) == nil)
        #expect(PCodeBrowserPasskey.shouldOfferSafariFallback(
            for: notSupported, pageURL: retryURL, documentSerial: 1, offeredPageKeys: offered
        ) == nil)

        // SPA path change or full reload (bumped documentSerial) allows offering again.
        #expect(PCodeBrowserPasskey.shouldOfferSafariFallback(
            for: notSupported, pageURL: settingsURL, documentSerial: 1, offeredPageKeys: offered
        ) != nil)
        #expect(PCodeBrowserPasskey.shouldOfferSafariFallback(
            for: notAllowed, pageURL: loginURL, documentSerial: 2, offeredPageKeys: offered
        ) != nil)
    }

    @Test func passkeyHelpDuringUserSignInNeverForwardsLoginTokensOrResumesAgent() throws {
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }
        let url = try #require(URL(string: "https://login.example.org:8443/auth?state=fixture#challenge"))
        tab.committedURL = url
        var opened: [URL] = []
        tab.safariURLOpener = { opened.append($0); return true }
        let failure = ["op": "get", "errorName": "NotAllowedError"]
        tab.beginAuthControl(reason: "Sign in")
        #expect(tab.handlePasskeyFailureBody(failure, pageURL: url))
        let prompt = try #require(tab.passkeyFallbackPrompt)
        #expect(prompt.message.contains("separate session"))
        #expect(!prompt.message.contains("fixture"))
        #expect(prompt.destination(currentURL: url, loading: true, suppressed: false) == nil)
        #expect(prompt.destination(currentURL: url, loading: false, suppressed: true) == nil)
        #expect(prompt.destination(currentURL: url.appendingPathComponent("changed"), loading: false, suppressed: false) == nil)
        #expect(opened.isEmpty)
        #expect(PCodeBrowserPasskey.shouldDismissPrompt(prompt, currentURL: URL(string: "https://login.example.org/auth")))
        #expect(tab.openPasskeyPageInSafari())
        #expect(opened.map(\.absoluteString) == ["https://login.example.org:8443/auth"])
        #expect(tab.isAuthBlocked && tab.isPausedByUser)
        let embeddedCredentials = try #require(URL(string: "https://user:fake@example.org/login"))
        #expect(!tab.handlePasskeyFailureBody(failure, pageURL: embeddedCredentials))
        #expect(PCodeBrowserPasskey.Prompt(url: embeddedCredentials, operation: .create).safariURL == nil)
        tab.isInAgentScope = { true }
        #expect(!tab.handlePasskeyFailureBody(failure, pageURL: URL(string: "https://example.org/agent")))
    }

    @Test func tabPasskeyFallbackRateLimitsOpensInSafariAndResetsOnNavigation() throws {
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }

        let url = try #require(URL(string: "https://github.com/session"))
        tab.committedURL = url
        var openedInSafari: [URL] = []
        var openSucceeds = false
        tab.safariURLOpener = { target in
            openedInSafari.append(target)
            return openSucceeds
        }

        let payload: [String: Any] = ["op": "get", "errorName": "NotAllowedError"]
        #expect(tab.handlePasskeyFailureBody(payload, pageURL: url))
        #expect(tab.passkeyFallbackPrompt == .init(url: url, operation: .get))

        // Rate-limited while showing and even after dismissal on the same page.
        #expect(!tab.handlePasskeyFailureBody(payload, pageURL: url))
        tab.dismissPasskeyFallback()
        #expect(tab.passkeyFallbackPrompt == nil)
        #expect(!tab.handlePasskeyFailureBody(payload, pageURL: url))

        // Full navigation (`resetPageTools`) clears the rate limit.
        tab.resetPageTools()
        #expect(tab.handlePasskeyFailureBody(["op": "create", "errorName": "NotSupportedError"], pageURL: url))
        #expect(tab.passkeyFallbackPrompt == .init(url: url, operation: .create))

        // If opening Safari fails, the banner stays visible; when it succeeds, it dismisses.
        #expect(!tab.openPasskeyPageInSafari())
        #expect(openedInSafari == [url])
        #expect(tab.passkeyFallbackPrompt != nil)

        openSucceeds = true
        #expect(tab.openPasskeyPageInSafari())
        #expect(openedInSafari == [url, url])
        #expect(tab.passkeyFallbackPrompt == nil)
    }

    @Test func injectedPasskeyScriptPreservesErrorsAndNotifiesTab() async throws {
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }

        try await PCodeBrowserProfileTrustTests.loadAsUser(
            tab,
            "<title>Sign in</title><p>Login</p>",
            base: "https://example.com/login"
        )

        // 1. Conditional mediation does not show the banner.
        let conditionalErr = try await tab.webView.callAsyncJavaScript(
            """
            try {
              await navigator.credentials.get({
                mediation: 'conditional',
                publicKey: { challenge: new Uint8Array(16), rpId: 'example.com' }
              });
              return 'resolved';
            } catch (err) {
              return err && err.name ? err.name : 'unknown';
            }
            """,
            arguments: [:],
            in: nil,
            contentWorld: .page
        ) as? String
        #expect(conditionalErr != "resolved")
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(tab.passkeyFallbackPrompt == nil)

        // 2. Explicit publicKey call rejects with the real error (so password fallback works)
        // AND surfaces the Safari fallback banner.
        let fallbackError = try await tab.webView.callAsyncJavaScript(
            """
            let fellBackToPassword = false;
            try {
              await navigator.credentials.get({
                publicKey: { challenge: new Uint8Array(16), rpId: 'example.com' }
              });
              return 'resolved';
            } catch (err) {
              fellBackToPassword = (err instanceof Error || (err && typeof err.name === 'string'));
              return (err && err.name ? err.name : 'unknown') + ':' + fellBackToPassword;
            }
            """,
            arguments: [:],
            in: nil,
            contentWorld: .page
        ) as? String
        #expect(fallbackError == "NotAllowedError:true" || fallbackError == "NotSupportedError:true")

        try await PCodeBrowserProfileTrustTests.waitUntil(3) {
            tab.passkeyFallbackPrompt != nil
        }
        #expect(tab.passkeyFallbackPrompt?.url == URL(string: "https://example.com/login"))
        #expect(tab.passkeyFallbackPrompt?.operation == .get)
    }

    // MARK: - Helpers

    private static func samplePDFDocument() -> PDFDocument? {
        let data = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: 200, height: 200)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)
        else { return nil }
        ctx.beginPDFPage(nil)
        ctx.endPDFPage()
        ctx.closePDF()
        return PDFDocument(data: data as Data)
    }
}
