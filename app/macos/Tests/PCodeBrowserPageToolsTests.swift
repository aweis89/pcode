import AppKit
import Foundation
import PDFKit
import Testing
import WebKit
@testable import Ghostty

/// PDF viewing, reader mode, link peek and "Ask Agent About Selection".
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
        #expect(view?.offersLinkPeek == true)
        tab.teardown()
        #expect(view?.browserTab == nil)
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

    // MARK: - Reader mode

    @Test
    func readerArticleNeedsEnoughText() {
        let url = URL(string: "https://example.com/post")!
        #expect(PCodeBrowserReaderArticle(["html": "<p>x</p>", "textLength": 20], url: url) == nil)
        #expect(PCodeBrowserReaderArticle(["html": "", "textLength": 900], url: url) == nil)
        let article = PCodeBrowserReaderArticle(
            ["html": "<p>x</p>", "textLength": 900, "title": " T ", "siteName": "Site"], url: url)
        #expect(article?.title == "T")
        #expect(article?.siteName == "Site")
    }

    @Test
    func readerDocumentEscapesMetadataAndForbidsScripts() {
        let article = PCodeBrowserReaderArticle(
            url: URL(string: "https://example.com/post")!,
            title: "<script>alert(1)</script>", byline: "A & B", siteName: "", html: "<p>Body</p>")
        let html = article.document
        #expect(!html.contains("<script>alert"))
        #expect(html.contains("&lt;script&gt;alert(1)&lt;/script&gt;"))
        #expect(html.contains("example.com · A &amp; B"))
        #expect(html.contains("default-src 'none'"))
        #expect(html.contains("<p>Body</p>"))
    }

    @Test
    func readerAnchorsStayInTheArticle() {
        let page = URL(string: "https://example.com/post?id=1")!
        #expect(PCodeBrowserReaderArticle.isAnchor(URL(string: "https://example.com/post?id=1#s2")!, in: page))
        #expect(!PCodeBrowserReaderArticle.isAnchor(URL(string: "https://example.com/post?id=1")!, in: page))
        #expect(!PCodeBrowserReaderArticle.isAnchor(URL(string: "https://example.com/other#s2")!, in: page))
    }

    @Test @MainActor
    func readerModeExtractsTheArticleAndSanitizesIt() async throws {
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }
        let paragraph = String(repeating: "Readable article text. ", count: 20)
        try await load(tab, """
            <title>Post</title>
            <nav><a href="/a">Home</a><a href="/b">About</a></nav>
            <article>
              <h2 onclick="evil()">Heading</h2>
              <p style="color:red">\(paragraph)</p>
              <p><a href="/next" onmouseover="x()">Next</a> <a href="javascript:evil()">bad</a></p>
              <script>evil()</script><form><input name=q></form>
              <img data-src="/pic.png">
            </article>
            """)
        tab.currentURLString = "https://example.com/"
        #expect(tab.canUseReaderMode)
        #expect(await tab.toggleReaderMode())
        let article = try #require(tab.readerArticle)
        #expect(article.title == "Post")
        #expect(article.html.contains("Readable article text."))
        #expect(article.html.contains("href=\"https://example.com/next\""))
        #expect(article.html.contains("src=\"https://example.com/pic.png\""))
        #expect(!article.html.contains("Home"))
        for banned in ["onclick", "onmouseover", "style=", "<script", "<form", "<input", "javascript:"] {
            #expect(!article.html.contains(banned), "reader HTML kept \(banned)")
        }

        #expect(await tab.toggleReaderMode())
        #expect(tab.readerArticle == nil)
    }

    @Test @MainActor
    func readerModeDeclinesPagesWithoutAnArticle() async throws {
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }
        try await load(tab, "<p>Short.</p>")
        tab.currentURLString = "https://example.com/"
        #expect(!(await tab.toggleReaderMode()))
        #expect(tab.readerArticle == nil)
    }

    @Test @MainActor
    func aNewDocumentLeavesReaderMode() async throws {
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }
        let paragraph = String(repeating: "Readable article text. ", count: 20)
        try await load(tab, "<article><p>\(paragraph)</p></article>")
        tab.currentURLString = "https://example.com/"
        #expect(await tab.toggleReaderMode())
        try await load(tab, "<p>Next page</p>", baseURL: "https://example.com/next")
        #expect(tab.readerArticle == nil)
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
}
