import AppKit
import Foundation
import Testing
import WebKit
@testable import Ghostty

struct PCodeBrowserPointTests {
    typealias Policy = PCodeBrowserPointPolicy
    typealias Snippet = PCodeBrowserPointSnippet
    typealias Element = PCodeBrowserPointElement

    private func availability(
        _ url: String?,
        allows: Bool = true,
        loginForm: Bool = false,
        closed: Bool = false,
        busy: Bool = false,
        handoff: Bool = false,
        magnified: Bool = false,
        isPDF: Bool = false,
        inReaderMode: Bool = false
    ) -> Policy.Availability {
        Policy.availability(
            url: url.flatMap(URL.init(string:)), profileAllowsAgent: allows, hasLoginForm: loginForm,
            isClosed: closed, agentBusy: busy, handoffActive: handoff, magnified: magnified,
            isPDF: isPDF, inReaderMode: inReaderMode)
    }

    // MARK: - Policy

    @Test func availableOnOrdinaryWebPagesInAllowedProfiles() {
        #expect(availability("https://example.com/docs") == .available)
        #expect(availability("http://localhost:3000/app") == .available)
    }

    @Test func unavailableOutsideSafeWebContent() {
        for url in ["about:blank", "file:///etc/hosts", "data:text/html,hi", "javascript:alert(1)", "blob:https://x/1"] {
            #expect(!availability(url).isAvailable, "\(url)")
        }
        #expect(!availability(nil).isAvailable)
        #expect(!availability("https://user:pw@example.com/").isAvailable)
    }

    @Test func unavailableOnAuthPagesAndLoginForms() {
        #expect(!availability("https://example.com/login").isAvailable)
        #expect(!availability("https://example.com/oauth/consent").isAvailable)
        #expect(!availability("https://example.com/account/2fa").isAvailable)
        #expect(!availability("https://example.com/home", loginForm: true).isAvailable)
    }

    @Test func unavailableForDisallowedProfilesClosedTabsAndControlConflicts() {
        #expect(availability("https://example.com", allows: false)
            == .unavailable("This browser profile doesn't allow the agent"))
        #expect(!availability("https://example.com", closed: true).isAvailable)
        #expect(!availability("https://example.com", busy: true).isAvailable)
        #expect(!availability("https://example.com", handoff: true).isAvailable)
        #expect(!availability("https://example.com", magnified: true).isAvailable)
        #expect(!availability("https://example.com", isPDF: true).isAvailable)
        #expect(!availability("https://example.com", inReaderMode: true).isAvailable)
    }

    @Test @MainActor
    func pointingCancelsWhenOverlayAppearsAndRefusesStartWhileActive() async throws {
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        defer { tab.teardown() }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = tab.webView

        let paragraph = String(repeating: "Readable article text. ", count: 20)
        let target = URL(string: "https://example.com/post")!
        tab.webView.loadHTMLString("<article><p>\(paragraph)</p></article>", baseURL: target)
        for _ in 0..<100 {
            try await Task.sleep(nanoseconds: 50_000_000)
            if !tab.webView.isLoading, tab.webView.url == target { break }
        }
        tab.currentURLString = target.absoluteString

        let session = PCodeBrowserPointSession()
        defer { session.cancel() }
        session.start(tab: tab, isStillAllowed: { true }, onPick: { _ in })
        #expect(session.isPointing)
        #expect(tab.webView.subviews.contains { $0 is PCodeBrowserPointOverlayView })

        // Turning reader mode on cancels active pointing and removes the overlay.
        #expect(await tab.toggleReaderMode())
        #expect(tab.readerArticle != nil)
        #expect(!session.isPointing)
        #expect(!tab.webView.subviews.contains { $0 is PCodeBrowserPointOverlayView })

        // Starting while reader mode is active is refused even if the caller passes true.
        session.start(tab: tab, isStillAllowed: { true }, onPick: { _ in })
        #expect(!session.isPointing)

        // Leaving reader mode allows pointing again.
        tab.exitReaderMode()
        session.start(tab: tab, isStillAllowed: { true }, onPick: { _ in })
        #expect(session.isPointing)
    }

    // MARK: - Script result parsing

    @Test func parsesScriptResultAndFailsClosedOnMissingFlags() {
        let full: [String: Any] = [
            "ok": true, "tag": "button", "attrs": [["id", "save"], ["bogus"]], "text": "Save",
            "path": ["main", "button#save"], "sensitive": false, "editable": false,
        ]
        let element = Element(script: full)
        #expect(element == Element(tag: "button", attributes: [("id", "save")], text: "Save",
                                   path: ["main", "button#save"]))

        let bare = Element(script: ["ok": true, "tag": "div"])
        #expect(bare?.sensitive == true)
        #expect(bare?.editable == true)
        #expect(Element(script: ["ok": false, "tag": "div"]) == nil)
        #expect(Element(script: ["ok": true]) == nil)
    }

    // MARK: - Snippet

    @Test func snippetShowsTagAttributesTextAndPath() {
        let element = Element(
            tag: "BUTTON",
            attributes: [("class", "btn  primary"), ("id", "save"), ("onclick", "steal()"), ("style", "x"),
                         ("data-secret", "abc"), ("aria-label", "Save changes")],
            text: "  Save\n  changes ",
            path: ["body", "main", "div.card", "button#save"])
        let snippet = Snippet.make(
            element: element, pageURL: URL(string: "https://example.com/edit?token=abc#frag"), title: "Editor")
        #expect(snippet == """
        Element on "Editor" (https://example.com/edit)
        Path: body > main > div.card > button#save
        ```html
        <button id="save" class="btn primary" aria-label="Save changes">Save changes</button>
        ```
        """)
    }

    @Test func snippetOmitsFieldContentsAndRefusesSensitiveElements() {
        let field = Element(
            tag: "input", attributes: [("type", "email"), ("value", "me@example.com"), ("name", "email")],
            text: "me@example.com", editable: true)
        let snippet = Snippet.make(element: field, pageURL: URL(string: "https://example.com/"), title: "")
        #expect(snippet?.contains("me@example.com") == false)
        #expect(snippet?.contains("<input name=\"email\" type=\"email\">") == true)
        #expect(snippet?.hasSuffix("Field contents omitted.") == true)

        let password = Element(tag: "input", attributes: [("type", "password")], sensitive: true, editable: true)
        #expect(Snippet.make(element: password, pageURL: nil, title: "") == nil)
    }

    @Test func snippetEscapesMarkupAndTruncatesText() {
        let element = Element(tag: "p", attributes: [("title", "a \"quote\" <b>")],
                              text: "<script>" + String(repeating: "x", count: 1000))
        let snippet = Snippet.make(element: element, pageURL: nil, title: "")!
        #expect(snippet.hasPrefix("Element on the current page"))
        #expect(snippet.contains("title=\"a &quot;quote&quot; &lt;b&gt;\""))
        #expect(snippet.contains("&lt;script&gt;"))
        #expect(!snippet.contains("<script>"))
        #expect(snippet.contains("…</p>"))
    }

    @Test func referencesKeepOnlySafePaths() {
        #expect(Snippet.sanitizedReference("/docs/a?session=1#x") == "/docs/a")
        #expect(Snippet.sanitizedReference("https://u:p@cdn.example.com/i.png?sig=1") == "https://cdn.example.com/i.png")
        #expect(Snippet.sanitizedReference("javascript:alert(1)") == nil)
        #expect(Snippet.sanitizedReference("data:image/png;base64,AAAA") == nil)
        #expect(Snippet.sanitizedReference("mailto:a@b.c") == nil)
        #expect(Snippet.sanitizedReference("?q=secret") == nil)
        #expect(Snippet.sanitizedReference("page.html?x:y") == "page.html")
    }

    @Test func attributesAreAllowlistedDeduplicatedAndOrdered() {
        let kept = Snippet.sanitizedAttributes([
            ("HREF", "javascript:void(0)"), ("Role", "tab"), ("role", "dup"), ("value", "x"), ("id", "t1"),
        ])
        #expect(kept.map { $0.name } == ["id", "role"])
        #expect(kept.map { $0.value } == ["t1", "tab"])
    }

    @Test func highlightLabelIsCompact() {
        #expect(Snippet.label(tag: "BUTTON", id: "save", className: "btn primary") == "button#save.btn")
        #expect(Snippet.label(tag: "div", id: "", className: nil) == "div")
    }
}
