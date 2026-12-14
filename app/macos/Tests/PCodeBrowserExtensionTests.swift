import Foundation
import Testing
import WebKit
@testable import Ghostty

/// A real `WKWebExtension` content script fills a login the way a password manager does
/// (silent `.value` writes, no events), and the agent's tools must not read any of it back.
@MainActor
struct PCodeBrowserExtensionTests {
    static let user = "alice-vault-user"
    static let password = "hunter2-vault-pass"
    static let note = "vault-note-424242"

    /// An unpacked MV3 extension in a fresh temporary folder.
    static func makeFakeVault() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-fake-vault-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let manifest = """
        {"manifest_version": 3, "name": "Fake Vault", "version": "1.0", "description": "Test filler.",
         "host_permissions": ["http://localhost/*"],
         "content_scripts": [{"matches": ["http://localhost/*"], "js": ["fill.js"],
                              "run_at": "document_idle", "all_frames": true}]}
        """
        let fill = """
        (function fill() {
          const user = document.querySelector('#user');
          if (!user) return setTimeout(fill, 20);
          user.value = '\(user)';
          document.querySelector('#pass').value = '\(password)';
          document.querySelector('#note').value = '\(note)';
          document.querySelector('#editor').textContent = '\(note)';
          document.querySelector('#plain').textContent = '\(note)';
          document.querySelector('#exp').value = '11';
          document.body.dataset.filled = '1';
        })();
        """
        try manifest.write(to: dir.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try fill.write(to: dir.appendingPathComponent("fill.js"), atomically: true, encoding: .utf8)
        return dir
    }

    private func pageJS(_ tab: PCodeBrowserTab, _ script: String) async throws -> Any? {
        try await tab.webView.callAsyncJavaScript(script, contentWorld: .page)
    }

    @Test func agentCannotReadValuesAnExtensionFilledSilently() async throws {
        guard #available(macOS 15.4, *) else { return }
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let host = PCodeBrowserExtensionHost(directory: nil, persistent: false)
        settings.extensionHost = host
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore(settings: settings)
        let tab = store.activeTab
        let controller = try #require(host.controller(for: tab.historyProfileID, dataStore: tab.dataStore))
        let context = try await host.load(Self.makeFakeVault(), into: controller)
        let loadErrors = context.errors.map(\.localizedDescription) + context.webExtension.errors.map(\.localizedDescription)
        #expect(loadErrors.isEmpty, "\(loadErrors)")
        #expect(tab.webView.configuration.webExtensionController === controller)

        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, """
        <form><label>Username <input id="user" name="login"></label>
        <label>Password <input id="pass" type="password"></label>
        <label>Note <input id="note" name="memo"></label>
        <div id="editor" contenteditable="true" aria-label="Editor"></div>
        <div id="plain" contenteditable="" aria-label="Plain"></div>
        <label>Expiry <select id="exp" name="exp_month"><option value="">--</option>
        <option value="07">07</option><option value="11">11</option></select></label>
        <label>Search <input id="search" name="q"></label>
        <button type="button">Sign in</button></form><p id="chip"></p>
        <script>
        // Pages echo what was filled: a "Continue as" chip and the title.
        setInterval(() => {
          const user = document.querySelector('#user').value;
          if (user) { document.querySelector('#chip').textContent = 'Continue as ' + user; document.title = user; }
        }, 20);
        </script>
        """)
        var filled = false
        for _ in 0..<300 where !filled {
            filled = (try? await pageJS(tab, "return document.body.dataset.filled === '1';")) as? Bool == true
            if !filled { try await Task.sleep(nanoseconds: 50_000_000) }
        }
        #expect(filled, "the extension's content script ran")
        let pageSees = try await pageJS(tab, "return document.querySelector('#note').value;") as? String
        #expect(pageSees == Self.note, "the fill really landed in the DOM")

        try await Task.sleep(nanoseconds: 200_000_000)  // let the page's echo run
        let echoed = try await pageJS(tab, "return document.querySelector('#chip').textContent;") as? String
        #expect(echoed == "Continue as " + Self.user)
        let secrets = [Self.user, Self.password, Self.note]
        let snapshot = await store.performRPCAction("snapshot", params: [:])
        let snapshotText = [snapshot["title"], snapshot["elements"], snapshot["text"]]
            .compactMap { $0 as? String }.joined(separator: "\n")
        #expect(!snapshotText.contains("value=\"11\""), "the extension's select choice stays private")
        #expect(snapshotText.contains("Sign in"))
        for secret in secrets {
            #expect(!snapshotText.contains(secret), "snapshot leaked \(secret)")
        }

        // Screenshots black out every extension-filled field.
        let masked = try await tab.webView.callAsyncJavaScript(
            "return window.__pcodeBrowser.maskTargets().map(el => el.id).sort().join(',');",
            contentWorld: PCodeInspectorBrowserStore.agentWorld
        ) as? String
        #expect(masked == "editor,exp,note,pass,plain,user")

        // What the agent typed itself stays readable, until something else rewrites it.
        let elements = (snapshot["elements"] as? String) ?? ""
        let searchRef = try #require(elements.split(separator: "\n").first { $0.contains("\"Search\"") }
            .flatMap { $0.split(separator: " ").first }.map(String.init))
        let typed = await store.performRPCAction("type", params: ["ref": searchRef, "text": "cats"])
        #expect((typed["ok"] as? Bool) == true, "\(typed)")
        let afterType = (await store.performRPCAction("snapshot", params: [:]))["elements"] as? String ?? ""
        #expect(afterType.contains("value=\"cats\""), "\(afterType)")
        _ = try await pageJS(tab, "document.querySelector('#search').value = 'rewritten-secret';")
        let afterRewrite = "\(await store.performRPCAction("snapshot", params: [:]))"
        #expect(!afterRewrite.contains("rewritten-secret"))
    }

    /// Manual compatibility probe for a real extension build: run with
    /// `TEST_RUNNER_PCODE_EXTENSION_PROBE=/path/to/unpacked make app-test ONLY=PCodeBrowserExtensionTests`.
    /// Loads a copy (never the original folder), starts its background content, and writes what
    /// WebKit reports to /tmp/pcode-extension-probe.out. Does nothing without the variable.
    @Test func probeRealExtension() async throws {
        guard #available(macOS 15.4, *),
              let source = ProcessInfo.processInfo.environment["PCODE_EXTENSION_PROBE"], !source.isEmpty
        else { return }
        var lines: [String] = []
        func log(_ line: String) {
            lines.append(line)
            try? lines.joined(separator: "\n").write(toFile: "/tmp/pcode-extension-probe.out", atomically: true, encoding: .utf8)
        }
        let copy = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-extension-probe-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: source), to: copy)
        let host = PCodeBrowserExtensionHost(directory: nil, persistent: false)
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        settings.extensionHost = host
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore(settings: settings)
        let tab = store.activeTab
        let controller = try #require(host.controller(for: tab.historyProfileID, dataStore: tab.dataStore))
        log("loading \(copy.path)")
        let context = try await host.load(copy, into: controller)
        let ext = context.webExtension
        log("name=\(ext.displayName ?? "?") version=\(ext.version ?? "?") mv=\(ext.manifestVersion)")
        log("extension errors=\(ext.errors.map(\.localizedDescription))")
        log("loaded; starting background")
        let background: String = await withCheckedContinuation { done in
            let once = ResumeOnce(done)
            context.loadBackgroundContent { error in once.finish(error.map { "\($0)" } ?? "ok") }
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { once.finish("no answer after 15s") }
        }
        log("background=\(background)")
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, """
        <form><label>Email <input id="user" type="email" autocomplete="username"></label>
        <label>Password <input id="pass" type="password" autocomplete="current-password"></label>
        <button>Sign in</button></form>
        """, base: "https://example.com/login")
        try await Task.sleep(nanoseconds: 3_000_000_000)
        log("context errors=\(context.errors.map(\.localizedDescription))")
        log("action=\(context.action(for: nil)?.label ?? "none") popup=\(context.action(for: nil)?.presentsPopup ?? false)")
        let injected = try await tab.webView.callAsyncJavaScript(
            "return Array.from(document.documentElement.querySelectorAll('*')).filter(e => !/^(HTML|HEAD|BODY|FORM|LABEL|INPUT|BUTTON|META|TITLE)$/.test(e.tagName)).map(e => e.tagName.toLowerCase()).join(',');",
            contentWorld: .page
        ) as? String
        log("injected-elements=\(injected ?? "")")
    }

    /// Resumes a continuation exactly once, whichever of a callback or a timeout comes first.
    private final class ResumeOnce: @unchecked Sendable {
        private var continuation: CheckedContinuation<String, Never>?
        private let lock = NSLock()
        init(_ continuation: CheckedContinuation<String, Never>) { self.continuation = continuation }
        func finish(_ value: String) {
            lock.lock()
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume(returning: value)
        }
    }

    @Test func deletingAProfileReleasesItsController() throws {
        guard #available(macOS 15.4, *) else { return }
        let host = PCodeBrowserExtensionHost(directory: nil, persistent: false)
        let id = UUID()
        let store = WKWebsiteDataStore.nonPersistent()
        #expect(host.controller(for: id, dataStore: store) == nil, "private tabs never run extensions")
        let first = try #require(host.controller(for: id, dataStore: .default()))
        #expect(host.controller(for: id, dataStore: .default()) === first)
        host.removeController(for: id)
        #expect(host.controller(for: id, dataStore: .default()) !== first)
    }

    @Test func extensionsStayOffUnlessOptedIn() async throws {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        #expect(settings.extensionHost == nil)
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore(settings: settings)
        let tab = store.activeTab
        if #available(macOS 15.4, *) {
            #expect(tab.webView.configuration.webExtensionController == nil)
        }
        // Without extensions, ordinary prefilled values stay readable as before.
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<label>City <input value=\"Lisbon\"></label>")
        let snapshot = "\(await store.performRPCAction("snapshot", params: [:]))"
        #expect(snapshot.contains("Lisbon"))
    }
}
