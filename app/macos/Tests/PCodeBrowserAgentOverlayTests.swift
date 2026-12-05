import CoreGraphics
import Foundation
import Testing
import WebKit
@testable import Ghostty

struct PCodeBrowserAgentOverlayTests {
    typealias Overlay = PCodeBrowserAgentOverlay

    // MARK: - Control state

    @Test func pauseWinsOverActingAndLinger() {
        let now = Date()
        #expect(Overlay.controlState(paused: true, acting: true, lastActionEnd: now, now: now) == .paused)
        #expect(Overlay.controlState(paused: true, acting: false, lastActionEnd: nil, now: now) == .paused)
    }

    @Test func drivingWhileActingAndThroughTheLinger() {
        let end = Date(timeIntervalSince1970: 1000)
        #expect(Overlay.controlState(paused: false, acting: true, lastActionEnd: nil, now: end) == .driving)
        #expect(Overlay.controlState(paused: false, acting: false, lastActionEnd: end, now: end.addingTimeInterval(3.9), linger: 4) == .driving)
        #expect(Overlay.controlState(paused: false, acting: false, lastActionEnd: end, now: end.addingTimeInterval(4), linger: 4) == .none)
        #expect(Overlay.controlState(paused: false, acting: false, lastActionEnd: nil, now: end) == .none)
    }

    @Test func lingerRemainingCountsDown() {
        let end = Date(timeIntervalSince1970: 1000)
        #expect(Overlay.lingerRemaining(lastActionEnd: nil, now: end) == nil)
        #expect(Overlay.lingerRemaining(lastActionEnd: end, now: end.addingTimeInterval(1), linger: 4) == 3)
        #expect(Overlay.lingerRemaining(lastActionEnd: end, now: end.addingTimeInterval(5), linger: 4) == nil)
    }

    // MARK: - Captions

    @Test func elementCaptionsQuoteTheLabelOrNameTheElement() {
        #expect(Overlay.elementCaption(kind: .click, label: "Sign in", tag: "button", role: "") == "Clicking 'Sign in'")
        #expect(Overlay.elementCaption(kind: .click, label: "  ", tag: "a", role: "") == "Clicking link")
        #expect(Overlay.elementCaption(kind: .click, label: "", tag: "div", role: "button") == "Clicking button")
        #expect(Overlay.elementCaption(kind: .type, label: "Email", tag: "input", role: "") == "Typing into 'Email'")
        #expect(Overlay.elementCaption(kind: .type, label: "", tag: "textarea", role: "", submit: true)
            == "Typing into text area and submitting")
    }

    @Test func labelsCollapseWhitespaceAndTruncate() {
        #expect(Overlay.quotedLabel("Sign\n   in") == "'Sign in'")
        #expect(Overlay.quotedLabel("") == nil)
        let long = String(repeating: "word ", count: 20)
        let quoted = try? #require(Overlay.quotedLabel(long))
        #expect(quoted?.hasSuffix("…'") == true)
        #expect((quoted?.count ?? 0) <= Overlay.maxLabelLength + 2)
    }

    @Test func pageCaptions() {
        #expect(Overlay.navigateCaption(url: URL(string: "https://www.example.com/a")!) == "Opening example.com")
        #expect(Overlay.navigateCaption(url: URL(string: "http://localhost:3000")!) == "Opening localhost")
        #expect(Overlay.navigateCaption(url: URL(string: "about:blank")!) == "Opening page")
        #expect(Overlay.scrollCaption(direction: "UP") == "Scrolling up")
        #expect(Overlay.scrollCaption(direction: "sideways") == "Scrolling down")
        #expect(Overlay.scrollCaption(direction: "top") == "Scrolling to top")
    }

    // MARK: - Geometry

    @Test func viewRectScalesByZoomAndDropsOffscreenOrEmptyBoxes() {
        let size = CGSize(width: 800, height: 600)
        #expect(Overlay.viewRect(cssX: 10, cssY: 20, width: 30, height: 40, zoom: 1, viewSize: size)
            == CGRect(x: 10, y: 20, width: 30, height: 40))
        #expect(Overlay.viewRect(cssX: 10, cssY: 20, width: 30, height: 40, zoom: 1.5, viewSize: size)
            == CGRect(x: 15, y: 30, width: 45, height: 60))
        // Partly visible still shows; wholly offscreen, empty or unmeasured doesn't.
        #expect(Overlay.viewRect(cssX: -20, cssY: 10, width: 40, height: 10, zoom: 1, viewSize: size) != nil)
        #expect(Overlay.viewRect(cssX: 900, cssY: 10, width: 40, height: 10, zoom: 1, viewSize: size) == nil)
        #expect(Overlay.viewRect(cssX: 10, cssY: 10, width: 0, height: 10, zoom: 1, viewSize: size) == nil)
        #expect(Overlay.viewRect(cssX: .nan, cssY: 10, width: 10, height: 10, zoom: 1, viewSize: size) == nil)
        #expect(Overlay.viewRect(cssX: 10, cssY: 10, width: 10, height: 10, zoom: 1, viewSize: .zero) == nil)
    }

    @Test func captionAvoidsCoveringTheTarget() {
        #expect(Overlay.captionEdge(for: nil, viewHeight: 600) == .bottom)
        #expect(Overlay.captionEdge(for: CGRect(x: 0, y: 100, width: 10, height: 10), viewHeight: 600) == .bottom)
        #expect(Overlay.captionEdge(for: CGRect(x: 0, y: 500, width: 10, height: 10), viewHeight: 600) == .top)
    }

    // MARK: - Tab wiring

    @Test @MainActor
    func clickAndTypePublishMarksThroughTheBridge() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, """
        <html><body style="margin:0">
        <button style="position:absolute;left:100px;top:200px;width:80px;height:30px">Sign in</button>
        <input aria-label="Email" style="position:absolute;left:100px;top:300px;width:200px;height:24px">
        </body></html>
        """)
        #expect(tab.agentControl == .none)
        #expect(tab.agentMark == nil)

        let snapshot = await store.performRPCAction("snapshot", params: [:])
        #expect(tab.agentMark == nil, "reading the page shows no mark")
        let elements = (snapshot["elements"] as? String) ?? ""
        #expect(elements.contains("@e1 [button] \"Sign in\""))

        let clicked = await store.performRPCAction("click", params: ["ref": "@e1"])
        #expect((clicked["ok"] as? Bool) == true)
        #expect(clicked["label"] == nil && clicked["x"] == nil, "overlay data stays out of the agent's result")
        let clickMark = try #require(tab.agentMark)
        #expect(clickMark.kind == .click)
        #expect(clickMark.caption == "Clicking 'Sign in'")
        let rect = try #require(clickMark.rect)
        #expect(abs(rect.minX - 100) < 1 && abs(rect.minY - 200) < 1)
        #expect(abs(rect.width - 80) < 1 && abs(rect.height - 30) < 1)
        // Between actions the border lingers instead of blinking off.
        #expect(!tab.isAgentDriving)
        #expect(tab.agentControl == .driving)

        _ = await store.performRPCAction("type", params: ["ref": "@e2", "text": "me@example.com"])
        let typeMark = try #require(tab.agentMark)
        #expect(typeMark.serial > clickMark.serial)
        #expect(typeMark.caption == "Typing into 'Email'")
        #expect(!typeMark.caption.contains("example.com"), "typed text never reaches a caption")

        // A pause takes over at once, and resuming doesn't bring back the stale linger.
        tab.isPausedByUser = true
        #expect(tab.agentControl == .paused)
        tab.isPausedByUser = false
        #expect(tab.agentControl == .none)
    }

    @Test @MainActor
    func refusedTypesShowNoMarkAndLeaveTheScrollAlone() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        let tab = store.activeTab
        // Both fields sit far below the fold, so a peek that scrolled would move the page.
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, """
        <html><body><div style="height:3000px"></div>
        <input type="password" aria-label="Password"><button>Go</button></body></html>
        """)
        let snapshot = await store.performRPCAction("snapshot", params: [:])
        let elements = (snapshot["elements"] as? String) ?? ""
        #expect(elements.contains("@e1 [input:password]"))
        #expect(elements.contains("@e2 [button]"))

        for ref in ["@e1", "@e2"] {
            let typed = await store.performRPCAction("type", params: ["ref": ref, "text": "x"])
            #expect((typed["ok"] as? Bool) == false)
            #expect(tab.agentMark == nil)
        }
        let scrollY = try await tab.webView.evaluateJavaScript("window.scrollY") as? Double
        #expect(scrollY == 0)
    }

    @Test @MainActor
    func editorCaptionsNeverQuoteTheEditorsText() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, """
        <html><body>
        <div contenteditable="true" style="width:200px;height:40px">draft secret text</div>
        <div role="textbox" tabindex="0" style="width:200px;height:40px">other draft</div>
        <div contenteditable="true" aria-label="Message" style="width:200px;height:40px">hidden words</div>
        </body></html>
        """)
        _ = await store.performRPCAction("snapshot", params: [:])

        _ = await store.performRPCAction("type", params: ["ref": "@e1", "text": "typed words"])
        #expect(tab.agentMark?.caption == "Typing into element")
        _ = await store.performRPCAction("click", params: ["ref": "@e1"])
        #expect(tab.agentMark?.caption == "Clicking element", "not the text typed a moment ago")
        _ = await store.performRPCAction("click", params: ["ref": "@e2"])
        #expect(tab.agentMark?.caption == "Clicking text field")
        _ = await store.performRPCAction("type", params: ["ref": "@e3", "text": "x"])
        #expect(tab.agentMark?.caption == "Typing into 'Message'")
    }

    @Test @MainActor
    func handoffAndTheUsersOwnNavigationEndTheDrivingBorder() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<html><body>one</body></html>")
        _ = await store.performRPCAction("scroll", params: ["direction": "down"])
        #expect(tab.agentControl == .driving)

        tab.isWaitingForHuman = true
        #expect(tab.agentControl == .paused)
        tab.isWaitingForHuman = false
        #expect(tab.agentControl == .none)

        _ = await store.performRPCAction("scroll", params: ["direction": "down"])
        #expect(tab.agentControl == .driving)
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<html><body>two</body></html>")
        for _ in 0..<40 where tab.agentControl != .none {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        #expect(tab.agentControl == .none, "the user's own load takes the page back")
    }

    @Test @MainActor
    func teardownClearsTheOverlay() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<html><body>ok</body></html>")
        _ = await store.performRPCAction("scroll", params: ["direction": "down"])
        #expect(tab.agentMark?.caption == "Scrolling down")
        #expect(tab.agentControl == .driving)
        tab.teardown()
        #expect(tab.agentMark == nil)
        #expect(tab.agentControl == .none)
    }
}
