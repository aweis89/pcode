import AppKit
import Foundation
import Testing
import WebKit
@testable import Ghostty

/// Native (trusted) input, cross-origin frames and closed shadow roots for the agent bridge.
@MainActor
struct PCodeBrowserAgentReachTests {
    /// Installs the tab's view in a borderless window (which never becomes key) next to a text
    /// view holding first responder, like the user's terminal beside the browser pane.
    private func host(_ tab: PCodeBrowserTab) -> (window: NSWindow, terminal: NSTextView) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        tab.webView.frame = container.bounds
        container.addSubview(tab.webView)
        let terminal = NSTextView(frame: NSRect(x: 0, y: 0, width: 4, height: 4))
        container.addSubview(terminal)
        window.contentView = container
        window.orderFrontRegardless()
        window.makeFirstResponder(terminal)
        return (window, terminal)
    }

    private func page(_ tab: PCodeBrowserTab, _ script: String, in frame: WKFrameInfo? = nil) async throws -> String {
        let raw = try await tab.webView.callAsyncJavaScript(script, arguments: [:], in: frame, contentWorld: .page)
        return (raw as? String) ?? "\(raw ?? "nil")"
    }

    private func ref(_ elements: String, labeled label: String) throws -> String {
        let line = try #require(elements.split(separator: "\n").first { $0.contains(label) })
        return String(try #require(line.split(separator: " ").first))
    }

    // MARK: - Native input

    @Test func nativeClickAndTypeAreTrustedWithoutTakingFocus() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        let tab = store.activeTab
        let (window, terminal) = host(tab)
        defer { window.close() }
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, """
        <html><body style="margin:0">
        <button id="b" style="margin:40px" onclick="this.dataset.trusted = String(event.isTrusted)">Go</button>
        <input id="i" aria-label="Name" value="old">
        <script>
          i.addEventListener('keydown', e => { i.dataset.key = String(e.isTrusted); });
          i.addEventListener('input', e => { i.dataset.input = String(e.isTrusted); });
        </script>
        </body></html>
        """)
        #expect(!window.isKeyWindow)
        let snapshot = await store.performRPCAction("snapshot", params: [:])
        let elements = snapshot["elements"] as? String ?? ""
        let button = try ref(elements, labeled: "\"Go\"")
        let field = try ref(elements, labeled: "\"Name\"")

        let clicked = await store.performRPCAction("click", params: ["ref": button])
        #expect(clicked["ok"] as? Bool == true)
        #expect(clicked["input"] as? String == "native", "\(clicked)")
        #expect((clicked["message"] as? String)?.contains("native input") == true)
        #expect(try await page(tab, "return document.getElementById('b').dataset.trusted") == "true")

        let typed = await store.performRPCAction("type", params: ["ref": field, "text": "Ada Lovelace!"])
        #expect(typed["input"] as? String == "native", "\(typed)")
        #expect(try await page(tab, "return document.getElementById('i').value") == "Ada Lovelace!")
        #expect(try await page(tab, "return document.getElementById('i').dataset.key") == "true")
        #expect(try await page(tab, "return document.getElementById('i').dataset.input") == "true")
        // The agent's own trusted keystrokes don't taint the field.
        let after = await store.performRPCAction("snapshot", params: [:])
        #expect((after["elements"] as? String)?.contains("value=\"Ada Lovelace!\"") == true, "\(after)")
        // Keyboard focus stays with the user's view.
        #expect(window.firstResponder === terminal)
    }

    @Test func backgroundTabFallsBackToSyntheticEventsAndSaysSo() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, """
        <button id="b" onclick="this.dataset.trusted = String(event.isTrusted)">Go</button>
        <select aria-label="Size"><option>S</option><option>M</option></select>
        """)
        let snapshot = await store.performRPCAction("snapshot", params: [:])
        let elements = snapshot["elements"] as? String ?? ""
        let clicked = await store.performRPCAction("click", params: ["ref": try ref(elements, labeled: "\"Go\"")])
        #expect(clicked["input"] as? String == "js")
        #expect((clicked["message"] as? String)?.contains("isn't in a window") == true, "\(clicked)")
        #expect(try await page(tab, "return document.getElementById('b').dataset.trusted") == "false")
    }

    @Test func selectMenusStayOnSyntheticEvents() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        let tab = store.activeTab
        let (window, _) = host(tab)
        defer { window.close() }
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<select aria-label=\"Size\"><option>S</option></select>")
        let elements = await store.performRPCAction("snapshot", params: [:])["elements"] as? String ?? ""
        let clicked = await store.performRPCAction("click", params: ["ref": try ref(elements, labeled: "\"Size\"")])
        #expect(clicked["input"] as? String == "js")
        #expect((clicked["message"] as? String)?.contains("native popup") == true, "\(clicked)")
    }

    @Test func controlCharactersAndTextareaSubmitStaySafe() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        let tab = store.activeTab
        let (window, terminal) = host(tab)
        defer { window.close() }
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, """
        <form onsubmit="event.preventDefault(); document.body.dataset.sent = '1'">
        <textarea id="t" aria-label="Note"></textarea><input aria-label="Other"></form>
        """)
        let elements = await store.performRPCAction("snapshot", params: [:])["elements"] as? String ?? ""
        let note = try ref(elements, labeled: "\"Note\"")
        // A Tab would move focus to the next field mid-text, so it goes through the bridge.
        let tabbed = await store.performRPCAction("type", params: ["ref": note, "text": "a\tb"])
        #expect(tabbed["input"] as? String == "js", "\(tabbed)")
        #expect((tabbed["message"] as? String)?.contains("control characters") == true)
        // In a textarea, submit submits the form instead of typing a newline.
        let sent = await store.performRPCAction("type", params: ["ref": note, "text": "hi", "submit": true])
        #expect(sent["input"] as? String == "native", "\(sent)")
        #expect(try await page(tab, "return document.getElementById('t').value") == "hi")
        #expect(try await page(tab, "return document.body.dataset.sent ?? ''") == "1")
        #expect(window.firstResponder === terminal)
    }

    @Test func waitConditionsRefuseFrameRefs() {
        #expect(PCodeInspectorBrowserStore.waitError(["ref": "@f2:e5", "state": "hidden"]) != nil)
        #expect(PCodeInspectorBrowserStore.waitError(["ref": "@e5", "state": "hidden"]) == nil)
    }

    // MARK: - Cross-origin frames

    @Test func crossOriginFrameIsInTheSnapshotAndActionable() async throws {
        let server = try await LocalHTTPServer(pages: [
            "/pay": """
            <body style="margin:0">
            <button id="pay" style="margin:20px" onclick="document.body.dataset.paid = String(event.isTrusted)">Pay now</button>
            <input id="name" aria-label="Card name">
            <input type="password" aria-label="PIN" value="1234">
            </body>
            """,
        ])
        defer { server.stop() }
        let port = server.port
        server.setPage("/top", """
        <body style="margin:0"><h1>Shop</h1>
        <iframe src="http://127.0.0.1:\(port)/pay" style="margin-left:60px;width:400px;height:200px;border:3px solid black"></iframe>
        </body>
        """)
        let store = PCodeBrowserTabTests.makeStore()
        let tab = store.activeTab
        let (window, _) = host(tab)
        defer { window.close() }
        tab.webView.load(URLRequest(url: URL(string: "http://localhost:\(port)/top")!))

        var elements = ""
        for _ in 0..<60 {
            try await Task.sleep(nanoseconds: 100_000_000)
            elements = await store.performRPCAction("snapshot", params: [:])["elements"] as? String ?? ""
            if elements.contains("Pay now") { break }
        }
        #expect(elements.contains("[frame f") && elements.contains("http://127.0.0.1:\(port)]"), "\(elements)")
        let pay = try ref(elements, labeled: "\"Pay now\"")
        let name = try ref(elements, labeled: "\"Card name\"")
        #expect(pay.hasPrefix("@f") && pay.contains(":e"))
        // The frame's sensitive field stays redacted and refused.
        #expect(elements.contains("[REDACTED]") && !elements.contains("1234"))
        let pin = try ref(elements, labeled: "\"PIN\"")
        let refused = await store.performRPCAction("type", params: ["ref": pin, "text": "0000"])
        #expect(refused["ok"] as? Bool == false)

        let frame = try #require(tab.registeredFrames.values.first?.frameInfo)
        let clicked = await store.performRPCAction("click", params: ["ref": pay])
        #expect(clicked["input"] as? String == "native", "\(clicked)")
        #expect(try await page(tab, "return document.body.dataset.paid ?? 'none'", in: frame) == "true")

        let typed = await store.performRPCAction("type", params: ["ref": name, "text": "Ada"])
        #expect(typed["ok"] as? Bool == true, "\(typed)")
        #expect(try await page(tab, "return document.getElementById('name').value", in: frame) == "Ada")

        // Frame refs route without native input too.
        tab.webView.removeFromSuperview()
        let fallback = await store.performRPCAction("click", params: ["ref": pay])
        #expect(fallback["input"] as? String == "js", "\(fallback)")
        #expect(try await page(tab, "return document.body.dataset.paid ?? 'none'", in: frame) == "false")
        let scoped = await store.performRPCAction("snapshot", params: ["ref": name])
        #expect((scoped["elements"] as? String)?.contains("value=\"Ada\"") == true, "\(scoped)")
        let bogus = await store.performRPCAction("click", params: ["ref": "@f999:e1"])
        #expect(bogus["ok"] as? Bool == false)
    }

    // MARK: - Closed shadow roots

    @Test func closedShadowRootControlsAreFoundAndPagesSeeNoChange() async throws {
        guard #available(macOS 27.0, *) else { return }
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, """
        <div id="host"></div>
        <script>
          const root = document.getElementById('host').attachShadow({mode: 'closed'});
          root.innerHTML = '<button>Secret door</button>';
          root.querySelector('button').onclick = () => { document.body.dataset.door = 'open'; };
        </script>
        """)
        let elements = await store.performRPCAction("snapshot", params: [:])["elements"] as? String ?? ""
        #expect(elements.contains("\"Secret door\" (shadow)"), "\(elements)")
        let clicked = await store.performRPCAction("click", params: ["ref": try ref(elements, labeled: "Secret door")])
        #expect(clicked["ok"] as? Bool == true, "\(clicked)")
        #expect(try await page(tab, "return document.body.dataset.door ?? 'shut'") == "open")
        #expect(try await page(tab, "return String(document.getElementById('host').shadowRoot)") == "null")
    }

    // MARK: - Units

    @Test func frameQualifiedRefsParse() {
        typealias Ref = PCodeBrowserAgentReach.Ref
        #expect(Ref("@e4") == Ref("@e4"))
        #expect(Ref("@e4")?.frameID == nil && Ref("e4")?.local == "e4")
        #expect(Ref("@f3:e12")?.frameID == 3 && Ref("@f3:e12")?.local == "@e12")
        #expect(Ref("f3:e12")?.frameID == 3)
        #expect(Ref("@f0:e1") == nil && Ref("@f03:e1") == nil && Ref("@f3:x1") == nil && Ref("@f3:e") == nil)
        #expect(Ref.qualified("@e7", frameID: 2) == "@f2:e7")
        #expect(PCodeBrowserAgentReach.qualifyRows("@e1 [button] \"A\"\njunk\n@e2 [link] \"B\"", frameID: 5)
            == ["@f5:e1 [button] \"A\"", "@f5:e2 [link] \"B\""])
    }

    @Test func keyCodesFollowTheANSILayout() {
        #expect(PCodeBrowserNativeInput.keyCode(for: "a") == (0x00, false))
        #expect(PCodeBrowserNativeInput.keyCode(for: "A") == (0x00, true))
        #expect(PCodeBrowserNativeInput.keyCode(for: "!") == (0x12, true))
        #expect(PCodeBrowserNativeInput.keyCode(for: "\r") == (0x24, false))
        #expect(PCodeBrowserNativeInput.keyCode(for: "é").code == 0x7F)
    }
}
