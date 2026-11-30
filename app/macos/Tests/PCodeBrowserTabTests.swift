import AppKit
import Foundation
import Network
import Testing
import WebKit
@testable import Ghostty

struct PCodeBrowserTabTests {
    @Test @MainActor
    func storeStartsWithOneActiveTab() {
        let store = Self.makeStore()
        #expect(store.tabs.count == 1)
        #expect(store.activeTabID == store.tabs[0].id)
        #expect(store.activeTab.profileID == PCodeBrowserProfile.defaultID)
    }

    @Test @MainActor
    func newTabSelectAndCloseKeepAValidActiveTab() throws {
        let store = Self.makeStore()
        let first = store.activeTab
        let profile = try #require(store.settings.addProfile(name: "Work")).id
        let second = store.newTab(profileID: profile)
        let third = store.newTab()
        #expect(store.tabs.map(\.id) == [first.id, second.id, third.id])
        #expect(store.activeTabID == third.id)
        #expect(second.profileID == profile)

        store.selectTab(second.id)
        #expect(store.activeTabID == second.id)

        // Closing the active tab activates the one that took its place.
        store.closeTab(second.id)
        #expect(store.tabs.map(\.id) == [first.id, third.id])
        #expect(store.activeTabID == third.id)

        // Closing a background tab leaves the active one alone.
        store.closeTab(first.id)
        #expect(store.tabs.map(\.id) == [third.id])
        #expect(store.activeTabID == third.id)

        // The last tab is replaced with a blank one, never removed.
        store.closeTab(third.id)
        #expect(store.tabs.count == 1)
        #expect(store.activeTabID != third.id)
        #expect(store.activeTab.currentURLString.isEmpty)

        store.closeTab(UUID())
        #expect(store.tabs.count == 1)
    }

    @Test @MainActor
    func teardownLeavesOneBlankTab() {
        let store = Self.makeStore()
        store.newTab()
        store.newTab()
        store.teardown()
        #expect(store.tabs.count == 1)
        #expect(store.activeTabID == store.tabs[0].id)
    }

    @Test @MainActor
    func rpcTabActionsListSwitchAndClose() async {
        let store = Self.makeStore()
        let first = store.activeTab.id.uuidString

        let created = await store.performRPCAction("new_tab", params: [:])
        #expect(created["ok"] as? Bool == true)
        let createdID = (created["tab"] as? [String: Any])?["id"] as? String
        #expect(createdID == store.activeTab.id.uuidString)

        let listed = await store.performRPCAction("tabs", params: [:])
        let tabs = (listed["tabs"] as? [[String: Any]]) ?? []
        #expect(tabs.compactMap { $0["id"] as? String } == [first, createdID])
        #expect(tabs.map { $0["active"] as? Bool } == [false, true])

        let switched = await store.performRPCAction("switch_tab", params: ["tab_id": first])
        #expect(switched["ok"] as? Bool == true)
        #expect(store.activeTab.id.uuidString == first)

        let missing = await store.performRPCAction("switch_tab", params: [:])
        #expect(missing["ok"] as? Bool == false)
        let unknown = await store.performRPCAction("close_tab", params: ["tab_id": UUID().uuidString])
        #expect(unknown["ok"] as? Bool == false)
        #expect((unknown["error"] as? String)?.contains("No browser tab") == true)
        let badTarget = await store.performRPCAction("console_logs", params: ["tab_id": "nope"])
        #expect(badTarget["ok"] as? Bool == false)

        let closed = await store.performRPCAction("close_tab", params: ["tab_id": first])
        #expect(closed["ok"] as? Bool == true)
        #expect(store.tabs.count == 1)
        #expect(((closed["active_tab"] as? [String: Any])?["id"] as? String) == createdID)

        // Closing the last tab over RPC also leaves a fresh blank tab.
        let closedLast = await store.performRPCAction("close_tab", params: ["tab_id": createdID ?? ""])
        #expect(closedLast["ok"] as? Bool == true)
        #expect(store.tabs.count == 1)
        #expect(store.activeTab.id.uuidString != createdID)
    }

    @Test @MainActor
    func rpcActionsTargetTabIDOrDefaultToActiveTab() async throws {
        let store = Self.makeStore()
        let docs = store.activeTab
        let app = store.newTab()
        try await load(docs, "<h1>Docs page</h1>")
        try await load(app, "<h1>App page</h1>")
        #expect(store.activeTabID == app.id)

        let active = await store.performRPCAction("snapshot", params: [:])
        #expect(((active["text"] as? String) ?? "").contains("App page"))

        let targeted = await store.performRPCAction("snapshot", params: ["tab_id": docs.id.uuidString])
        #expect(((targeted["text"] as? String) ?? "").contains("Docs page"))
        // Targeting a background tab doesn't switch to it.
        #expect(store.activeTabID == app.id)
    }

    @Test @MainActor
    func pauseGateHoldsTabActionsPaneWide() async {
        let store = Self.makeStore()
        store.takeControl()
        let task = Task { @MainActor in
            await store.performRPCAction("new_tab", params: [:])
        }
        await Task.yield()
        #expect(store.tabs.count == 1)
        store.resumeAgent()
        let result = await task.value
        #expect(result["ok"] as? Bool == true)
        #expect(store.tabs.count == 2)
    }

    @Test @MainActor
    func closedTabRefusesPageWork() async {
        let store = Self.makeStore()
        let background = store.activeTab
        store.newTab()
        store.closeTab(background.id)
        #expect(background.isClosed)
        let result = await background.performAgentAction("snapshot", params: [:])
        #expect(result["ok"] as? Bool == false)
        #expect((result["error"] as? String)?.contains("closed") == true)
    }

    // MARK: - Embedded-frame fill

    @Test
    func frameSelectorPrefersMainFrameThenLargestVisibleFrame() {
        typealias C = PCodeLoginFrameSelector.Candidate
        let main = C(isMainFrame: true, hasFillableFields: true, isVisible: false, width: 0, height: 0)
        let emptyMain = C(isMainFrame: true, hasFillableFields: false, isVisible: true, width: 800, height: 600)
        let small = C(isMainFrame: false, hasFillableFields: true, isVisible: true, width: 300, height: 200)
        let large = C(isMainFrame: false, hasFillableFields: true, isVisible: true, width: 500, height: 400)
        let hidden = C(isMainFrame: false, hasFillableFields: true, isVisible: false, width: 900, height: 900)
        let tiny = C(isMainFrame: false, hasFillableFields: true, isVisible: true, width: 1, height: 1)
        let narrow = C(isMainFrame: false, hasFillableFields: true, isVisible: true, width: 199, height: 900)
        let noForm = C(isMainFrame: false, hasFillableFields: false, isVisible: true, width: 900, height: 900)

        #expect(PCodeLoginFrameSelector.pick([small, main, large]) == 1)
        #expect(PCodeLoginFrameSelector.pick([emptyMain, small, large]) == 2)
        #expect(PCodeLoginFrameSelector.pick([emptyMain, large, small]) == 1)
        #expect(PCodeLoginFrameSelector.pick([emptyMain, hidden, tiny, narrow, noForm]) == nil)
        #expect(PCodeLoginFrameSelector.pick([hidden, small]) == 1)
        #expect(PCodeLoginFrameSelector.pick([]) == nil)
    }

    @Test
    func frameOriginStringMatchesLocationOrigin() {
        #expect(PCodeBrowserTab.originString(scheme: "https", host: "Auth.Example.com", port: 0) == "https://auth.example.com")
        #expect(PCodeBrowserTab.originString(scheme: "https", host: "auth.example.com", port: 443) == "https://auth.example.com")
        #expect(PCodeBrowserTab.originString(scheme: "http", host: "127.0.0.1", port: 8080) == "http://127.0.0.1:8080")
        #expect(PCodeBrowserTab.originString(scheme: "http", host: "::1", port: 3000) == "http://[::1]:3000")
        #expect(PCodeBrowserTab.originString(scheme: "file", host: "", port: 0) == nil)
        #expect(PCodeBrowserTab.originString(scheme: "https", host: "", port: 0) == nil)
        #expect(PCodeBrowserTab.isFrameToken(String(repeating: "a1", count: 16)))
        #expect(!PCodeBrowserTab.isFrameToken(""))
        #expect(!PCodeBrowserTab.isFrameToken(String(repeating: "A1", count: 16)))
    }

    private static let loginFrameHTML = """
    <form><input id="user" autocomplete="username"><input id="pass" type="password" autocomplete="current-password"></form>
    """

    /// A top page on `localhost:PORT` embedding a login form from `127.0.0.1:PORT` (another origin).
    @MainActor
    private func loadEmbeddedLogin(
        topHTML: ((UInt16) -> String)? = nil
    ) async throws -> (store: PCodeInspectorBrowserStore, server: LocalHTTPServer, window: NSWindow) {
        let server = try await LocalHTTPServer(pages: ["/frame": Self.loginFrameHTML])
        let port = server.port
        server.setPage("/top", topHTML?(port) ?? """
        <h1>Shop</h1>
        <iframe id="login" src="http://127.0.0.1:\(port)/frame" style="width:420px;height:300px;border:0"></iframe>
        """)
        let store = Self.makeStore()
        let tab = store.activeTab
        // Frame visibility uses IntersectionObserver, which needs the view in a window.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = tab.webView
        window.orderFrontRegardless()
        tab.webView.load(URLRequest(url: URL(string: "http://localhost:\(port)/top")!))
        for _ in 0..<100 {
            try await Task.sleep(nanoseconds: 50_000_000)
            if !tab.webView.isLoading, tab.webView.url != nil { break }
        }
        return (store, server, window)
    }

    /// Waits for the subframe bridge to register and describe a login form.
    @MainActor
    private func waitForLoginFrame(_ tab: PCodeBrowserTab, host: String) async throws -> PCodeBrowserTab.EmbeddedLoginFrame? {
        for _ in 0..<60 {
            if let frame = await tab.describeEmbeddedLoginFrames().first(where: { $0.host == host && $0.shape.password }) {
                return frame
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        return nil
    }

    @MainActor
    private func frameValue(_ tab: PCodeBrowserTab, _ frame: PCodeBrowserTab.EmbeddedLoginFrame, _ id: String) async throws -> String {
        let raw = try await tab.webView.callAsyncJavaScript(
            "return document.getElementById(id).value;",
            arguments: ["id": id],
            in: frame.frameInfo,
            contentWorld: .page
        )
        return (raw as? String) ?? ""
    }

    private static func item(_ urls: [String]) -> PCodeCredentialItem {
        PCodeCredentialItem(provider: .onePassword, itemID: "i1", title: "Login", username: "octocat", urls: urls)
    }

    @Test @MainActor
    func embeddedLoginFrameIsDetectedFilledAndRedacted() async throws {
        let (store, server, window) = try await loadEmbeddedLogin()
        defer { window.close(); server.stop() }
        let tab = store.activeTab
        let port = server.port

        let detected = try await waitForLoginFrame(tab, host: "127.0.0.1")
        #expect(detected?.origin == "http://127.0.0.1:\(port)")
        #expect(detected?.isVisible == true)

        // The main frame has no form, so Fill targets the frame, named by the frame's host.
        let found = await store.findFillTarget(in: tab)
        let target = try #require(found.target)
        #expect(target.frame != nil)
        #expect(target.url.absoluteString == "http://127.0.0.1:\(port)/")
        #expect(target.label == "127.0.0.1 (embedded)")

        var fetchedFor: URL?
        store.fetchSecret = { _, url, _ in
            fetchedFor = url
            return PCodeCredentialSecret(username: "octocat", password: "hunter2-frame", totp: "")
        }
        await store.fill(
            Self.item(["http://127.0.0.1:\(port)"]),
            target: target,
            in: tab,
            generation: store.currentFillGeneration
        )
        #expect(fetchedFor?.absoluteString == "http://127.0.0.1:\(port)/")
        #expect(store.fillStatus?.contains("for 127.0.0.1 (embedded)") == true)
        let frame = try #require(target.frame)
        #expect(try await frameValue(tab, frame, "user") == "octocat")
        #expect(try await frameValue(tab, frame, "pass") == "hunter2-frame")

        // Both filled fields are tainted inside the frame (the username only through tainting).
        let masked = await tab.evalBridge(
            "window.__pcodeBrowser.maskTargets().map(function(el) { return el.id; })",
            arguments: [:],
            in: frame.frameInfo
        )
        let maskedIDs = (masked["value"] as? [String]) ?? []
        #expect(maskedIDs.contains("user"))
        #expect(maskedIDs.contains("pass"))

        // Agent actions don't exist in subframes; the main-frame snapshot never reads the frame.
        let agentAPI = await tab.evalBridge(
            "typeof window.__pcodeBrowser.snapshot + ',' + typeof window.__pcodeBrowser.click",
            arguments: [:],
            in: frame.frameInfo
        )
        #expect(agentAPI["value"] as? String == "undefined,undefined")
        let snapshot = await store.performRPCAction("snapshot", params: [:])
        let snapshotText = ((snapshot["elements"] as? String) ?? "") + ((snapshot["text"] as? String) ?? "")
        #expect(snapshotText.contains("Shop"))
        #expect(!snapshotText.contains("octocat"))
        #expect(!snapshotText.contains("hunter2-frame"))

        // Screenshots still mask the cross-origin frame as a whole.
        _ = await tab.evalBridge("window.__pcodeBrowser.setSensitiveMask(true)", arguments: [:])
        let filter = try await tab.webView.callAsyncJavaScript(
            "return document.getElementById('login').style.getPropertyValue('filter');",
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        _ = await tab.evalBridge("window.__pcodeBrowser.setSensitiveMask(false)", arguments: [:])
        #expect((filter as? String)?.contains("blur") == true)
    }

    @Test @MainActor
    func topOriginItemNeverFillsCrossOriginFrame() async throws {
        let (store, server, window) = try await loadEmbeddedLogin()
        defer { window.close(); server.stop() }
        let tab = store.activeTab
        let port = server.port
        _ = try await waitForLoginFrame(tab, host: "127.0.0.1")
        let target = try #require(await store.findFillTarget(in: tab).target)

        var fetched = false
        store.fetchSecret = { _, _, _ in
            fetched = true
            return PCodeCredentialSecret(username: "octocat", password: "hunter2-frame", totp: "")
        }
        // Saved for the top page (localhost), not for the frame's own origin (127.0.0.1).
        await store.fill(
            Self.item(["http://localhost:\(port)"]),
            target: target,
            in: tab,
            generation: store.currentFillGeneration
        )
        #expect(!fetched)
        let frame = try #require(target.frame)
        #expect(try await frameValue(tab, frame, "pass") == "")
        #expect(try await frameValue(tab, frame, "user") == "")
    }

    @Test @MainActor
    func frameFillRefusesAfterTheFrameNavigates() async throws {
        let (store, server, window) = try await loadEmbeddedLogin()
        defer { window.close(); server.stop() }
        let tab = store.activeTab
        let port = server.port
        let old = try #require(try await waitForLoginFrame(tab, host: "127.0.0.1"))
        let target = try #require(await store.findFillTarget(in: tab).target)

        // The frame moves to another origin (the top page's) after the user picked it.
        _ = try await tab.webView.callAsyncJavaScript(
            "document.getElementById('login').src = src;",
            arguments: ["src": "http://localhost:\(port)/frame"],
            in: nil,
            contentWorld: .page
        )
        #expect(try await waitForLoginFrame(tab, host: "localhost") != nil)

        // Injecting with the old frame handle refuses: different document and origin.
        let secret = PCodeCredentialSecret(username: "octocat", password: "hunter2-frame", totp: "")
        let direct = await tab.injectCredentials(into: old, secret: secret)
        #expect(direct["ok"] as? Bool != true)

        // The store path refuses before even fetching the secret.
        var fetched = false
        store.fetchSecret = { _, _, _ in
            fetched = true
            return secret
        }
        await store.fill(
            Self.item(["http://127.0.0.1:\(port)", "http://localhost:\(port)"]),
            target: target,
            in: tab,
            generation: store.currentFillGeneration
        )
        #expect(!fetched)
        #expect(store.fillStatus?.contains("changed") == true)

        let newPass = try await tab.webView.callAsyncJavaScript(
            "return document.getElementById('login').contentDocument.getElementById('pass').value;",
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        #expect((newPass as? String) == "")
    }

    @Test @MainActor
    func hiddenAndTinyFramesAreNotFillTargets() async throws {
        let (store, server, window) = try await loadEmbeddedLogin(topHTML: { port in
            """
            <h1>Shop</h1>
            <iframe src="http://127.0.0.1:\(port)/frame" style="display:none"></iframe>
            <iframe src="http://127.0.0.1:\(port)/frame" style="width:1px;height:1px;border:0"></iframe>
            <iframe src="http://127.0.0.1:\(port)/frame" style="position:absolute;left:-5000px;width:400px;height:300px"></iframe>
            """
        })
        defer { window.close(); server.stop() }
        let tab = store.activeTab
        // The tiny and off-screen frames answer; WebKit may suspend the display:none one, which
        // then times out and is skipped either way.
        var answered = 0
        for _ in 0..<20 {
            answered = await tab.describeEmbeddedLoginFrames().count
            if answered >= 2 { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        #expect(answered >= 2)
        #expect(await tab.bestEmbeddedLoginFrame() == nil)
        #expect(await store.findFillTarget(in: tab).target == nil)
    }

    /// A store with its own settings (never the user's) and a prompt that blocks.
    @MainActor
    static func makeStore() -> PCodeInspectorBrowserStore {
        // Fixture pages live on untrusted hosts (example.com); these tests aren't about the
        // trusted-sites gate, so its prompt allows (the trust tests cover blocking).
        let prompt = PCodeBrowserProfileTrustTests.PromptRecorder()
        prompt.answer = .allowOnce
        return PCodeBrowserProfileTrustTests.makeStore(prompt: prompt).0
    }

    @MainActor
    private func load(_ tab: PCodeBrowserTab, _ html: String) async throws {
        tab.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        tab.webView.loadHTMLString(html, baseURL: URL(string: "https://example.com/")!)
        for _ in 0..<100 {
            try await Task.sleep(nanoseconds: 50_000_000)
            if !tab.webView.isLoading, tab.webView.url != nil { break }
        }
    }
}

/// Tiny HTTP/1.1 server for WebKit tests: serves fixed HTML by path on every interface, so
/// `localhost:PORT` and `127.0.0.1:PORT` are two origins backed by one listener.
final class LocalHTTPServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "pcode.tests.http")
    private let lock = NSLock()
    private var pages: [String: String]
    private(set) var port: UInt16 = 0

    init(pages: [String: String]) async throws {
        self.pages = pages
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.receive(on: connection, buffer: Data())
        }
        let ready: UInt16 = try await withCheckedThrowingContinuation { cont in
            // State updates arrive on the serial `queue`, so this flag needs no lock.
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

    func setPage(_ path: String, _ html: String) {
        lock.lock()
        pages[path] = html
        lock.unlock()
    }

    func stop() {
        listener.cancel()
    }

    private func page(_ path: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return pages[path]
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
            let html = self.page(path)
            let body = Data((html ?? "not found").utf8)
            let status = html == nil ? "404 Not Found" : "200 OK"
            var response = Data(
                "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8
            )
            response.append(body)
            connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
