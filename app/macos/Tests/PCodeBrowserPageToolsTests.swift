import AppKit
import Foundation
import Network
import PDFKit
import SwiftUI
import Testing
import WebKit
@testable import Ghostty

/// PDF viewing, link peek and "Ask Agent About Selection".
struct PCodeBrowserPageToolsTests {
    // MARK: - Selection

    @Test
    func selectionIsTrimmedCollapsedAndCapped() {
        #expect(PCodeBrowserSelection.normalized(nil) == nil)
        #expect(PCodeBrowserSelection.normalized(" \n\t ") == nil)
        #expect(PCodeBrowserSelection.normalized("  a\r\n\n \n\n b  ") == "a\n\nb")
        #expect(PCodeBrowserSelection.normalized("a\u{00A0}b") == "a b")
        let long = String(repeating: "x", count: PCodeBrowserSelection.maxCharacters + 10)
        let capped = PCodeBrowserSelection.normalized(long)
        #expect(capped?.count == PCodeBrowserSelection.maxCharacters + 1)
        #expect(capped?.hasSuffix("…") == true)
    }

    @Test
    func contextMenuKindsComeFromWebKitIdentifiers() {
        #expect(PCodeBrowserSelection.menuHasSelection(["WKMenuItemIdentifierCopy"]))
        #expect(PCodeBrowserSelection.menuHasSelection(["WKMenuItemIdentifierLookUp"]))
        #expect(!PCodeBrowserSelection.menuHasSelection(["WKMenuItemIdentifierCopyLink", "WKMenuItemIdentifierReload"]))
        #expect(PCodeBrowserSelection.menuHasLink(["WKMenuItemIdentifierOpenLinkInNewWindow"]))
        #expect(!PCodeBrowserSelection.menuHasLink(["WKMenuItemIdentifierCopy", "WKMenuItemIdentifierCopyImage"]))
    }

    @Test @MainActor
    func loginMenuTargetsOnlyTheDocumentAndProviderTheUserChose() async throws {
        let store = PCodeBrowserTabTests.makeStore()
        defer { store.teardown() }
        store.installedCredentialProviders = [.onePassword, .bitwarden]
        store.settings.setLoginChoice(.bitwarden)
        var lookedUp: [PCodeCredentialProviderKind] = []
        store.listItems = { provider, _ in lookedUp.append(provider); return [] }
        let tab = store.activeTab
        let web = try #require(tab.webView as? PCodeBrowserWebView)
        try await PCodeCredentialProviderTests.loadLoginPage(store, "<input type=password>", base: "https://example.org/one")
        await tab.refreshLoginFormState()
        let stale = try #require(web.loginMenuItems().first)
        #expect(stale.title == "Fill from Bitwarden")
        try await PCodeCredentialProviderTests.loadLoginPage(store, "<input type=password>", base: "https://example.org/two")
        await tab.refreshLoginFormState()
        NSApp.sendAction(try #require(stale.action), to: web, from: stale)
        #expect(!store.isFetchingCredentials)
        let fresh = try #require(web.loginMenuItems().first)
        NSApp.sendAction(try #require(fresh.action), to: web, from: fresh)
        for _ in 0..<100 where store.isFetchingCredentials { try await Task.sleep(for: .milliseconds(50)) }
        #expect(lookedUp == [.bitwarden])
        store.settings.setCLIFillEnabled(false)
        #expect(web.loginMenuItems().isEmpty)
        #expect(!PCodeBrowserFill.showsInline(store))
        NSApp.sendAction(try #require(fresh.action), to: web, from: fresh)
        #expect(!store.isFetchingCredentials)
        #expect(store.fillStatus == nil)
        store.settings.setCLIFillEnabled(true)
        #expect(PCodeBrowserFill.showsInline(store))
        store.settings.setLoginChoice(.manual)
        #expect(web.loginMenuItems().isEmpty)
    }

    @Test @MainActor
    func askAgentNeedsAHandlerAndText() {
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        #expect(!tab.canAskAgent)
        #expect(!tab.askAgent(about: "hello"))

        var sent: [String] = []
        tab.onAskAgent = { sent.append($0) }
        #expect(tab.canAskAgent)
        #expect(!tab.askAgent(about: "   "))
        #expect(tab.askAgent(about: "  hello \n"))
        #expect(sent == ["hello"])

        tab.teardown()
        #expect(!tab.canAskAgent)
        #expect(!tab.askAgent(about: "again"))
        #expect(sent == ["hello"])
    }

    @Test @MainActor
    func tabWebViewOffersPageTools() {
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        let view = tab.webView as? PCodeBrowserWebView
        #expect(view != nil)
        #expect(view?.browserTab === tab)
        tab.teardown()
        #expect(view?.browserTab == nil)
    }

    @Test @MainActor
    func browserWebViewsOptIntoOneTimeCodeAutoFill() throws {
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }
        let tabView = try #require(tab.webView as? PCodeBrowserWebView)
        #expect(tabView.conforms(to: NSTextContent.self))
        #expect(tabView.contentType == .oneTimeCode)

        final class StubDelegate: NSObject, WKUIDelegate, WKNavigationDelegate {}
        let stub = StubDelegate()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let popup = PCodeBrowserPopupWindow(
            configuration: config,
            windowFeatures: WKWindowFeatures(),
            openerWindow: nil,
            uiDelegate: stub,
            makeGate: { _ in stub },
            onOpenInBrowser: { _ in },
            onClose: { _ in }
        )
        defer { popup.teardown(closeWindow: true) }
        let popupView = try #require(popup.webView as? PCodeBrowserWebView)
        #expect(popupView.conforms(to: NSTextContent.self))
        #expect(popupView.contentType == .oneTimeCode)
        #expect(popupView.browserTab == nil)
    }

    @Test
    func autoFillHeuristicControllerHookMatchesOSVersion() {
        #expect(!PCodeAppHooksImpl.enablesAutoFillHeuristicController(
            for: OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0)
        ))
        #expect(PCodeAppHooksImpl.enablesAutoFillHeuristicController(
            for: OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 1)
        ))
        #expect(PCodeAppHooksImpl.enablesAutoFillHeuristicController(
            for: OperatingSystemVersion(majorVersion: 26, minorVersion: 1, patchVersion: 0)
        ))
        #expect(PCodeAppHooksImpl.enablesAutoFillHeuristicController(
            for: OperatingSystemVersion(majorVersion: 27, minorVersion: 2, patchVersion: 1)
        ))
        #expect(PCodeAppHooksImpl.enablesAutoFillHeuristicController(
            for: OperatingSystemVersion(majorVersion: 15, minorVersion: 5, patchVersion: 0)
        ))

        let registration = UserDefaults.ghostty.volatileDomain(forName: UserDefaults.registrationDomain)
        let registered = registration["NSAutoFillHeuristicControllerEnabled"] as? Bool
        if PCodeHooks.shared.enablesAutoFillHeuristicController {
            #expect(registered == nil)
        } else {
            #expect(registered == false)
        }
        #expect(
            (Bundle.main.object(forInfoDictionaryKey: "NSAutoFillRequiresTextContentTypeForOneTimeCodeOnMac") as? Bool)
                == true
        )
    }

    @Test @MainActor
    func selectedPageTextGoesToTheAgent() async throws {
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }
        var sent: [String] = []
        tab.onAskAgent = { sent.append($0) }
        try await load(tab, "<p id=a>Alpha  beta</p><p>Gamma</p>")
        #expect(!(await tab.askAgentAboutSelection()))

        _ = try await tab.webView.evaluateJavaScript(
            "getSelection().selectAllChildren(document.getElementById('a')); true")
        let selected = await tab.selectedText()
        #expect(selected?.hasPrefix("Alpha") == true)
        #expect(selected?.contains("Gamma") == false)
        #expect(await tab.askAgentAboutSelection())
        #expect(sent.count == 1)
        #expect(sent.first?.hasPrefix("Alpha") == true)
    }

    // MARK: - PDF

    @Test @MainActor
    func pdfDetectionNeedsTheMagicBytes() throws {
        #expect(!PCodeBrowserPDF.isPDFData(Data("<html>".utf8)))
        #expect(PCodeBrowserPDF.isPDFData(Data("%PDF-1.7\n".utf8)))
        #expect(PCodeBrowserPDF.isPDFData(Data(("\n\n%PDF-1.4").utf8)))
        #expect(PCodeBrowserPDF.document(from: Data("%PDF-1.7 garbage".utf8)) == nil)

        let data = try #require(Self.samplePDF())
        let document = try #require(PCodeBrowserPDF.document(from: data))
        #expect(document.pageCount == 1)
    }

    @Test @MainActor
    func lockedPDFsStayInWebKit() throws {
        let sample = try #require(Self.samplePDF())
        let source = try #require(PDFDocument(data: sample))
        let locked = try #require(source.dataRepresentation(options: [
            PDFDocumentWriteOption.userPasswordOption: "secret",
            PDFDocumentWriteOption.ownerPasswordOption: "owner",
        ]))
        #expect(PCodeBrowserPDF.document(from: locked) == nil)
    }

    @Test @MainActor
    func htmlPagesGetNoPDFOverlay() async throws {
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }
        try await load(tab, "<p>Not a PDF</p>")
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(tab.pdfDocument == nil)
    }

    @Test @MainActor
    func pdfViewerLoadsSelectsAsksAgentAndClearsOnNavigationAway() async throws {
        let pdf = try #require(Self.samplePDF())
        let server = try await LocalPDFServer()
        defer { server.stop() }
        server.set("/doc.pdf", contentType: "application/pdf", headers: "Cache-Control: no-store", body: pdf)
        server.set("/after.html", contentType: "text/html; charset=utf-8", body: Data("<p>After PDF</p>".utf8))

        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }
        var sent: [String] = []
        tab.onAskAgent = { sent.append($0) }

        let hosting = NSHostingView(rootView: PDFHostOverlay(tab: tab))
        hosting.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        hosting.layoutSubtreeIfNeeded()

        let pdfURL = try #require(URL(string: "http://127.0.0.1:\(server.port)/doc.pdf"))
        try await loadURL(tab, pdfURL)
        for _ in 0..<100 where tab.pdfDocument == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let document = try #require(tab.pdfDocument)
        #expect(document.pageCount == 1)
        #expect(document.string?.contains("Hello PDF") == true)
        #expect(server.hitCount(for: "/doc.pdf") == 1)
        #expect(tab.consoleEntries.isEmpty)

        for _ in 0..<20 where tab.pdfView == nil {
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let pdfView = try #require(tab.pdfView)
        #expect(pdfView.document === document)

        let match = try #require(document.findString("Hello PDF", withOptions: [.caseInsensitive]).first)
        pdfView.setCurrentSelection(match, animate: false)
        #expect(await tab.selectedText() == "Hello PDF")
        #expect(await tab.askAgentAboutSelection())
        #expect(sent == ["Hello PDF"])

        let nextURL = try #require(URL(string: "http://127.0.0.1:\(server.port)/after.html"))
        try await loadURL(tab, nextURL)
        try await Task.sleep(nanoseconds: 50_000_000)
        hosting.layoutSubtreeIfNeeded()

        #expect(tab.pdfDocument == nil)
        #expect(tab.pdfView == nil)
        #expect(await tab.selectedText() == nil)
        #expect(!(await tab.askAgentAboutSelection()))
        #expect(sent == ["Hello PDF"])
        #expect(server.hitCount(for: "/doc.pdf") == 1)
    }

    @Test @MainActor
    func pdfMemoryLimitsKeepOversizedFilesInWebKitWithoutRefetch() async throws {
        let pdf = try #require(Self.samplePDF())
        let encoded = pdf.base64EncodedString()
        #expect(PCodeBrowserPDF.decodeBase64(encoded, maxBytes: pdf.count - 1) == nil)
        #expect(PCodeBrowserPDF.decodeBase64(encoded, maxBytes: pdf.count) == pdf)
        #expect(PCodeBrowserPDF.document(from: pdf, maxBytes: pdf.count - 1) == nil)
        #expect(PCodeBrowserPDF.document(from: pdf, maxBytes: pdf.count)?.pageCount == 1)

        let server = try await LocalPDFServer()
        defer { server.stop() }
        server.set("/sized.pdf", contentType: "application/pdf", headers: "Cache-Control: no-store", body: pdf)
        server.set("/chunked.pdf", contentType: "application/pdf", headers: "Cache-Control: no-store", body: pdf, chunked: true)

        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }
        tab.pdfMaxBytes = pdf.count - 1

        try await loadURL(tab, try #require(URL(string: "http://127.0.0.1:\(server.port)/sized.pdf")))
        try await Task.sleep(nanoseconds: 250_000_000)
        #expect(tab.pdfDocument == nil)
        #expect(server.hitCount(for: "/sized.pdf") == 1)

        try await loadURL(tab, try #require(URL(string: "http://127.0.0.1:\(server.port)/chunked.pdf")))
        try await Task.sleep(nanoseconds: 250_000_000)
        #expect(tab.pdfDocument == nil)
        #expect(server.hitCount(for: "/chunked.pdf") == 1)
    }

    @Test @MainActor
    func pdfExternalLinksConfirmBeforeOpening() async throws {
        let pdf = try #require(Self.samplePDF())
        let server = try await LocalPDFServer()
        defer { server.stop() }
        server.set("/doc.pdf", contentType: "application/pdf", headers: "Cache-Control: no-store", body: pdf)

        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }
        var opened: [URL] = []
        var prompted: [(url: URL, source: String)] = []
        var nextChoice = PCodeBrowserTab.ExternalAppChoice(allow: false)
        tab.externalURLAppResolver = { _ in URL(fileURLWithPath: "/Applications/Slack.app") }
        tab.externalURLOpener = { opened.append($0); return true }
        tab.externalAppPrompt = { url, _, source, _ in
            prompted.append((url, source))
            return nextChoice
        }

        let hosting = NSHostingView(rootView: PDFHostOverlay(tab: tab))
        hosting.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        hosting.layoutSubtreeIfNeeded()

        let pdfURL = try #require(URL(string: "http://127.0.0.1:\(server.port)/doc.pdf"))
        try await loadURL(tab, pdfURL)
        for _ in 0..<100 where tab.pdfDocument == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        _ = try #require(tab.pdfDocument)
        for _ in 0..<20 where tab.pdfView == nil {
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let pdfView = try #require(tab.pdfView)
        let slackURL = try #require(URL(string: "slack://open?team=T123"))

        // Denied prompt must not open the external app.
        pdfView.delegate?.pdfViewWillClick?(onLink: pdfView, with: slackURL)
        for _ in 0..<40 where prompted.count < 1 {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        #expect(prompted.count == 1)
        #expect(prompted.first?.source.contains("127.0.0.1:\(server.port)") == true)
        #expect(opened.isEmpty)

        // Approved with "Always allow" opens and remembers the origin+scheme.
        nextChoice = PCodeBrowserTab.ExternalAppChoice(allow: true, alwaysAllow: true)
        pdfView.delegate?.pdfViewWillClick?(onLink: pdfView, with: slackURL)
        for _ in 0..<40 where opened.count < 1 {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        #expect(prompted.count == 2)
        #expect(opened == [slackURL])

        // Second click on the same origin+scheme opens without re-prompting.
        pdfView.delegate?.pdfViewWillClick?(onLink: pdfView, with: slackURL)
        #expect(prompted.count == 2)
        #expect(opened == [slackURL, slackURL])

        // Non-external non-web schemes stay ignored.
        pdfView.delegate?.pdfViewWillClick?(onLink: pdfView, with: try #require(URL(string: "javascript:alert(1)")))
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(prompted.count == 2)
        #expect(opened.count == 2)
    }

    @Test @MainActor
    func pdfControlsFindTracksMatchStateAndLaysOutInDarkAndLightModes() throws {
        let sample = try #require(Self.samplePDF())
        let document = try #require(PCodeBrowserPDF.document(from: sample))
        let pdfView = PDFView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        pdfView.document = document

        let controls = PCodeBrowserPDFControlsModel()
        controls.attach(pdfView)
        defer { controls.detach(pdfView) }
        #expect(controls.pageCount == 1)
        #expect(controls.pageNumber == 1)
        #expect(!controls.noMatch)

        controls.query = "Hello PDF"
        controls.find()
        #expect(!controls.noMatch)
        #expect(pdfView.currentSelection?.string == "Hello PDF")

        controls.query = "NotInThisDocument"
        controls.find()
        #expect(controls.noMatch)

        // Editing the query resets the no-match error tint before the next submit.
        controls.query = "Hello"
        #expect(!controls.noMatch)

        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }
        for scheme in [ColorScheme.dark, ColorScheme.light] {
            let hosting = NSHostingView(
                rootView: PCodeBrowserPDFView(document: document, tab: tab)
                    .environment(\.colorScheme, scheme)
            )
            hosting.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
            hosting.layoutSubtreeIfNeeded()
            #expect(hosting.fittingSize.width >= 0)

            let barHosting = NSHostingView(
                rootView: PCodeBrowserPDFControlBar(controls: controls, tab: tab)
                    .environment(\.colorScheme, scheme)
            )
            barHosting.layoutSubtreeIfNeeded()
            #expect(barHosting.fittingSize.width > 0)
            #expect(barHosting.fittingSize.width <= PCodeBrowserSplit.minimumPaneWidth)
        }

        // A navigation error overlaying a PDF tab disables printing the hidden PDF underneath.
        tab.pdfDocument = document
        #expect(tab.canPrint)
        let error = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorCannotConnectToHost,
            userInfo: [
                NSURLErrorFailingURLErrorKey: try #require(URL(string: "http://127.0.0.1:1/fail")),
                NSLocalizedDescriptionKey: "Could not connect to the server.",
            ]
        )
        tab.webView(tab.webView, didFailProvisionalNavigation: nil, withError: error)
        #expect(!tab.canPrint)
        #expect(!tab.printPage())
    }

    /// A one-page PDF with real text, drawn by AppKit.
    @MainActor
    static func samplePDF() -> Data? {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 300, height: 200)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &box, nil)
        else { return nil }
        context.beginPDFPage(nil)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        ("Hello PDF" as NSString).draw(at: NSPoint(x: 20, y: 100), withAttributes: [.font: NSFont.systemFont(ofSize: 18)])
        NSGraphicsContext.restoreGraphicsState()
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }

    @MainActor
    private func load(_ tab: PCodeBrowserTab, _ html: String, baseURL: String = "https://example.com/") async throws {
        tab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        tab.webView.loadHTMLString(html, baseURL: URL(string: baseURL)!)
        let target = URL(string: baseURL)!
        for _ in 0..<100 {
            try await Task.sleep(nanoseconds: 50_000_000)
            if !tab.webView.isLoading, tab.webView.url == target { break }
        }
    }

    @MainActor
    private func loadURL(_ tab: PCodeBrowserTab, _ url: URL) async throws {
        tab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        tab.webView.load(URLRequest(url: url))
        for _ in 0..<100 {
            try await Task.sleep(nanoseconds: 50_000_000)
            if !tab.webView.isLoading, tab.webView.url == url, tab.currentURLString == url.absoluteString { break }
        }
    }
}

private struct PDFHostOverlay: View {
    @ObservedObject var tab: PCodeBrowserTab

    var body: some View {
        if let document = tab.pdfDocument {
            PCodeBrowserPDFView(document: document, tab: tab)
                .id(ObjectIdentifier(document))
        } else {
            Color.clear
        }
    }
}

/// Ephemeral loopback HTTP/1.1 server for binary PDF tests, counting exact hits per path.
private final class LocalPDFServer: @unchecked Sendable {
    private struct Route {
        let contentType: String
        let headers: String
        let body: Data
        let chunked: Bool
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "pcode.tests.pdf-http")
    private let lock = NSLock()
    private var routes: [String: Route] = [:]
    private var hits: [String: Int] = [:]
    private(set) var port: UInt16 = 0

    init() async throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: params)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.receive(on: connection, buffer: Data())
        }
        let ready: UInt16 = try await withCheckedThrowingContinuation { cont in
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

    func set(_ path: String, contentType: String, headers: String = "", body: Data, chunked: Bool = false) {
        lock.lock()
        routes[path] = Route(contentType: contentType, headers: headers, body: body, chunked: chunked)
        lock.unlock()
    }

    func hitCount(for path: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return hits[path, default: 0]
    }

    func stop() {
        listener.cancel()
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
            let target = head.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            let path = String(target.split(separator: "?").first ?? "/")
            self.lock.lock()
            self.hits[path, default: 0] += 1
            let route = self.routes[path]
            self.lock.unlock()

            let response: Data
            if let route {
                let extra = route.headers.isEmpty ? "" : route.headers + "\r\n"
                if route.chunked {
                    var bytes = Data(
                        "HTTP/1.1 200 OK\r\nContent-Type: \(route.contentType)\r\n\(extra)Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n".utf8
                    )
                    bytes.append(Data("\(String(route.body.count, radix: 16))\r\n".utf8))
                    bytes.append(route.body)
                    bytes.append(Data("\r\n0\r\n\r\n".utf8))
                    response = bytes
                } else {
                    var bytes = Data(
                        "HTTP/1.1 200 OK\r\nContent-Type: \(route.contentType)\r\n\(extra)Content-Length: \(route.body.count)\r\nConnection: close\r\n\r\n".utf8
                    )
                    bytes.append(route.body)
                    response = bytes
                }
            } else {
                response = Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
            }
            connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
