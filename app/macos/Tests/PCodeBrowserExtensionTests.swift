import AppKit
import Foundation
import Testing
import WebKit
@testable import Ghostty

/// A real `WKWebExtension` content script fills a login the way a password manager does
/// (silent `.value` writes, no events), and the agent's tools must not read any of it back.
@Suite(.serialized)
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
         "background": {"service_worker": "worker.js"},
         "action": {"default_popup": "popup.html"},
         "host_permissions": ["http://localhost/*"],
         "content_scripts": [{"matches": ["http://localhost/*"], "js": ["fill.js"],
                              "run_at": "document_idle", "all_frames": true}]}
        """
        let worker = """
        browser.runtime.onMessage.addListener((message, sender, reply) => {
          reply(Number.isInteger(sender.tab?.id) && Number.isInteger(sender.tab?.windowId));
        });
        """
        try worker.write(to: dir.appendingPathComponent("worker.js"), atomically: true, encoding: .utf8)
        try "<body>Vault</body>".write(to: dir.appendingPathComponent("popup.html"), atomically: true, encoding: .utf8)
        let fill = """
        browser.runtime.sendMessage('identify').then(known => {
        if (!known) return;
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
        });
        """
        try manifest.write(to: dir.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try fill.write(to: dir.appendingPathComponent("fill.js"), atomically: true, encoding: .utf8)
        return dir
    }

    /// Counts permission prompts and answers them with `answer`.
    @MainActor
    final class PromptCounter {
        var answer: Bool
        var requests: [PCodeBrowserExtensionPermissionRequest] = []
        init(answer: Bool) { self.answer = answer }
        var prompter: PCodeBrowserExtensionPrompter {
            { [self] request in
                requests.append(request)
                return answer
            }
        }
    }

    static func makeDefaults() -> UserDefaults {
        UserDefaults(suiteName: "pcode-browser-extension-tests-\(UUID().uuidString)")!
    }

    /// A host with no managed folder whose permission prompts are approved without UI.
    @available(macOS 15.4, *)
    static func makeHost(
        directory: URL? = nil, defaults: UserDefaults? = nil, prompts: PromptCounter? = nil
    ) -> PCodeBrowserExtensionHost {
        PCodeBrowserExtensionHost(
            directory: directory, persistent: false,
            decisions: PCodeBrowserExtensionDecisions(defaults: defaults ?? makeDefaults()),
            prompter: (prompts ?? PromptCounter(answer: true)).prompter
        )
    }

    private func pageJS(_ tab: PCodeBrowserTab, _ script: String) async throws -> Any? {
        try await tab.webView.callAsyncJavaScript(script, contentWorld: .page)
    }

    @Test func agentCannotReadValuesAnExtensionFilledSilently() async throws {
        guard #available(macOS 15.4, *) else { return }
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let host = PCodeBrowserExtensionTests.makeHost()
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

        var echoed: String?
        for _ in 0..<100 where echoed != "Continue as " + Self.user {
            try await Task.sleep(nanoseconds: 50_000_000)
            echoed = try await pageJS(tab, "return document.querySelector('#chip').textContent;") as? String
        }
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

    @Test func extensionTracksTabsAndPopupBlocksOnlyItsOwner() async throws {
        guard #available(macOS 15.4, *) else { return }
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let host = PCodeBrowserExtensionTests.makeHost()
        settings.extensionHost = host
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore(settings: settings)
        let first = store.activeTab
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = first.webView
        panel.orderFront(nil)
        defer { panel.orderOut(nil) }
        let controller = try #require(first.webView.configuration.webExtensionController)
        let context = try await host.load(Self.makeFakeVault(), into: controller)
        let window = try #require(first.window(for: context) as? PCodeBrowserExtensionWindow)
        #expect(context.focusedWindow === window)
        #expect(context.openTabs.contains(first))
        let other = try #require(host.controller(for: UUID(), dataStore: .default()))
        let foreign = try await host.load(Self.makeFakeVault(), into: other)
        #expect(first.webView(for: foreign) == nil)
        #expect(window.tabs(for: foreign).isEmpty)
        try await PCodeBrowserProfileTrustTests.loadAsUser(first, "<p>Test</p>")
        let pause = first.beginAgentBlock(.permissionPrompt)
        // Exercise WebKit's delegate path as well as the overflow menu's direct presentation.
        context.performAction(for: first)
        for _ in 0..<100 where !first.isAgentBlocked(for: .extensionPopover) {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(first.isAgentBlocked(for: .extensionPopover))
        // Extension pages run in WebKit's own web views, with none of the tab's agent bridge.
        let popupView = try #require(context.action(for: first)?.popupWebView)
        #expect(popupView !== first.webView)
        #expect(popupView.configuration.userContentController !== first.webView.configuration.userContentController)
        #expect(!popupView.configuration.userContentController.userScripts.contains {
            $0.source == PCodeInspectorBrowserStore.agentBridgeJS
        })
        #expect(controller.configuration.webViewConfiguration.userContentController.userScripts.isEmpty)
        for world in [WKContentWorld.page, PCodeInspectorBrowserStore.agentWorld] {
            let reachable = try await popupView.callAsyncJavaScript(
                "const h = window.webkit && window.webkit.messageHandlers; return !!(h && (h.pcodeConsole || h.pcodeFrame));",
                contentWorld: world
            ) as? Bool
            #expect(reachable == false)
        }
        window.dismissPopup(for: first)
        #expect(first.activeAgentBlockReasons == [.permissionPrompt])
        first.performExtensionAction(context)
        #expect(first.isAgentBlocked(for: .extensionPopover))
        let second = store.newTab(profileID: first.historyProfileID)
        _ = second.webView
        #expect(first.activeAgentBlockReasons == [.permissionPrompt])
        first.endAgentBlock(pause)
        #expect(window.activeTab(for: context) === second)
        #expect(context.openTabs.count == 2)
        store.closeTab(second.id)
        #expect(context.openTabs.count == 1)
        #expect(window.activeTab(for: context) === first)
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
        defer { try? FileManager.default.removeItem(at: copy) }
        try FileManager.default.copyItem(at: URL(fileURLWithPath: source), to: copy)
        let host = PCodeBrowserExtensionTests.makeHost()
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        settings.extensionHost = host
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore(settings: settings)
        let tab = store.activeTab
        defer { store.teardown() }
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = tab.webView
        panel.orderFront(nil)
        defer { panel.orderOut(nil) }
        let controller = try #require(tab.webView.configuration.webExtensionController)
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
        #expect(context.openTabs.contains(tab))
        log("registered=\(context.openTabs.contains(tab)) active=\(context.focusedWindow?.activeTab?(for: context) === tab)")
        let action = context.action(for: tab)
        log("action=\(action?.label ?? "none") popup=\(action?.presentsPopup ?? false)")
        if let action, action.presentsPopup {
            log("action enabled=\(action.isEnabled) anchor=\(tab.webView.visibleRect) attached=\(tab.webView.window != nil)")
            tab.performExtensionAction(context)
            for _ in 0..<100 where !tab.isAgentBlocked(for: .extensionPopover) {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            log("popover gated=\(tab.isAgentBlocked(for: .extensionPopover))")
            guard let popup = action.popupWebView else { log("popup unavailable"); return }
            try await Task.sleep(nanoseconds: 1_000_000_000)
            let status: String = await withCheckedContinuation { done in
                let once = ResumeOnce(done)
                // Return only capability flags, never page text or an extension's account data.
                popup.callAsyncJavaScript("""
                    const tabs = await browser.tabs.query({active: true});
                    return [document.readyState, document.body?.childElementCount, navigator.userAgent,
                            typeof browser, typeof chrome, 'found test tab=' + tabs.some(t => t.url === 'https://example.com/login')].join('|');
                    """, in: nil, in: .page) { result in
                    switch result {
                    case .success(let value): once.finish(value as? String ?? "unavailable")
                    case .failure(let error): once.finish(error.localizedDescription)
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { once.finish("no answer after 5s") }
            }
            log("popup status=\(status)")
            log("popup errors=\(context.errors.map(\.localizedDescription))")
        }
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

    @Test func transferringAndTearingDownTabsUpdatesExtensionWindows() async throws {
        guard #available(macOS 15.4, *) else { return }
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let host = PCodeBrowserExtensionTests.makeHost()
        settings.extensionHost = host
        let (source, _, _) = PCodeBrowserProfileTrustTests.makeStore(settings: settings)
        let (destination, _, _) = PCodeBrowserProfileTrustTests.makeStore(settings: settings)
        defer {
            source.teardown()
            destination.teardown()
        }

        let placeholder = destination.activeTab
        _ = placeholder.webView
        let tab = source.activeTab
        let controller = try #require(tab.webView.configuration.webExtensionController)
        let context = try await host.load(Self.makeFakeVault(), into: controller)
        let originalWindow = try #require(tab.window(for: context) as? PCodeBrowserExtensionWindow)
        let destinationWindow = try #require(placeholder.window(for: context) as? PCodeBrowserExtensionWindow)
        let remaining = source.newTab(profileID: tab.historyProfileID, activate: false)
        _ = remaining.webView
        #expect(destinationWindow !== originalWindow)
        #expect(context.focusedWindow === originalWindow)
        #expect(context.openTabs.contains(tab))
        #expect(context.openTabs.contains(remaining))
        #expect(context.openTabs.contains(placeholder))
        #expect(context.openTabs.count == 3)

        #expect(source.transferTab(tab.id, to: destination) === tab)

        let transferredWindow = try #require(tab.window(for: context) as? PCodeBrowserExtensionWindow)
        #expect(transferredWindow === destinationWindow)
        #expect(transferredWindow !== originalWindow)
        #expect(placeholder.window(for: context) == nil)
        #expect(originalWindow.tabs(for: context).count == 1)
        #expect(originalWindow.activeTab(for: context) === remaining)
        #expect(transferredWindow.tabs(for: context).count == 1)
        #expect(transferredWindow.activeTab(for: context) === tab)
        #expect(context.focusedWindow === transferredWindow)
        #expect(context.openTabs.contains(tab))
        #expect(context.openTabs.contains(remaining))
        #expect(!context.openTabs.contains(placeholder))
        #expect(context.openTabs.count == 2)

        destination.teardown()
        #expect(tab.window(for: context) == nil)
        #expect(transferredWindow.tabs(for: context).isEmpty)
        #expect(context.focusedWindow === originalWindow)
        #expect(!context.openTabs.contains(tab))
        #expect(context.openTabs.contains(remaining))
        #expect(context.openTabs.count == 1)

        source.teardown()
        #expect(remaining.window(for: context) == nil)
        #expect(originalWindow.tabs(for: context).isEmpty)
        #expect(context.focusedWindow == nil)
        #expect(context.openTabs.isEmpty)
    }

    @Test func deletingAProfileReleasesItsController() throws {
        guard #available(macOS 15.4, *) else { return }
        let host = PCodeBrowserExtensionTests.makeHost()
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

    // MARK: - Permissions

    /// An extension with required and optional permissions, in a fresh temporary folder.
    static func makePermissionProbe() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-permission-probe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let manifest = """
        {"manifest_version": 3, "name": "Permission Probe", "version": "2.1",
         "permissions": ["storage"], "optional_permissions": ["cookies"],
         "host_permissions": ["http://localhost/*"], "optional_host_permissions": ["https://example.com/*"]}
        """
        try manifest.write(to: dir.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        return dir
    }

    @Test func refusedExtensionIsNotLoadedAndTheAnswerPersists() async throws {
        guard #available(macOS 15.4, *) else { return }
        let defaults = Self.makeDefaults()
        let prompts = PromptCounter(answer: false)
        let host = Self.makeHost(defaults: defaults, prompts: prompts)
        let profile = UUID()
        let controller = try #require(host.controller(for: profile, dataStore: .default()))
        let probe = try Self.makePermissionProbe()
        await #expect(throws: CocoaError.self) { try await host.load(probe, into: controller, identifier: "probe") }
        #expect(prompts.requests.count == 1)
        #expect(prompts.requests.first?.kind == .install)
        #expect(prompts.requests.first?.extensionName == "Permission Probe")
        let items = prompts.requests.first?.items ?? []
        #expect(items.contains("Read and change localhost"), "\(items)")
        #expect(items.contains("Store data"), "\(items)")
        #expect(!items.contains { $0.contains("example.com") || $0.contains("cookies") }, "optional ones aren't asked up front")
        #expect(controller.extensionContexts.isEmpty)

        // A later launch (new host, same defaults) remembers the refusal without asking again.
        let again = PromptCounter(answer: true)
        let relaunched = Self.makeHost(defaults: defaults, prompts: again)
        let next = try #require(relaunched.controller(for: profile, dataStore: .default()))
        await #expect(throws: CocoaError.self) { try await relaunched.load(probe, into: next, identifier: "probe") }
        #expect(again.requests.isEmpty)
        #expect(next.extensionContexts.isEmpty)
        let record = try #require(relaunched.decisions.record("probe", profileID: profile))
        #expect(record.consented && !record.allowed && !record.enabled)
    }

    @Test func approvalGrantsOnlyWhatWasAskedAndPersists() async throws {
        guard #available(macOS 15.4, *) else { return }
        let defaults = Self.makeDefaults()
        let prompts = PromptCounter(answer: true)
        let host = Self.makeHost(defaults: defaults, prompts: prompts)
        let profile = UUID()
        let controller = try #require(host.controller(for: profile, dataStore: .default()))
        let probe = try Self.makePermissionProbe()
        let localhost = try #require(URL(string: "http://localhost/page"))
        let example = try #require(URL(string: "https://example.com/"))
        let context = try await host.load(probe, into: controller, identifier: "probe")
        #expect(prompts.requests.count == 1)
        #expect(context.hasPermission(.storage))
        #expect(!context.hasPermission(.cookies), "optional permissions aren't auto-granted")
        #expect(context.hasAccess(to: localhost))
        #expect(!context.hasAccess(to: example), "optional sites aren't auto-granted")

        // Optional permissions requested at runtime go through the prompt and are remembered.
        prompts.answer = false
        let (cookies, _) = await host.webExtensionController(controller, promptForPermissions: [.cookies], in: nil, for: context)
        #expect(cookies.isEmpty)
        prompts.answer = true
        let pattern = try WKWebExtension.MatchPattern(string: "https://example.com/*")
        let (sites, _) = await host.webExtensionController(controller, promptForPermissionMatchPatterns: [pattern], in: nil, for: context)
        #expect(sites == [pattern])
        #expect(prompts.requests.count == 3)
        #expect(prompts.requests.last?.kind == .runtime)

        // A new launch restores exactly those answers, without asking.
        let again = PromptCounter(answer: true)
        let relaunched = Self.makeHost(defaults: defaults, prompts: again)
        let next = try #require(relaunched.controller(for: profile, dataStore: .default()))
        let restored = try await relaunched.load(probe, into: next, identifier: "probe")
        #expect(again.requests.isEmpty)
        #expect(restored.hasPermission(.storage))
        #expect(!restored.hasPermission(.cookies), "a runtime refusal isn't a grant")
        #expect(restored.permissionStatus(for: .cookies) != .deniedExplicitly, "but it lasts only the session")
        #expect(restored.hasAccess(to: localhost))
        #expect(restored.hasAccess(to: example))
    }

    @Test func installCopiesIntoTheManagedFolderAndRemoveForgets() async throws {
        guard #available(macOS 15.4, *) else { return }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pcode-ext-root-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let prompts = PromptCounter(answer: false)
        let host = Self.makeHost(directory: root, prompts: prompts)
        let profile = UUID()
        let probe = try Self.makePermissionProbe()
        #expect(try await host.install(from: probe, profileID: profile, window: nil) == nil)
        #expect(host.installedURLs(profileID: profile).isEmpty, "a refused install keeps nothing")

        prompts.answer = true
        let id = try #require(try await host.install(from: probe, profileID: profile, window: nil))
        let second = try #require(try await host.install(from: probe, profileID: profile, window: nil))
        #expect(id != second)
        #expect(FileManager.default.fileExists(atPath: probe.path), "the original stays where it was")
        let listed = await host.installed(profileID: profile)
        #expect(listed.map(\.id) == [id, second])
        #expect(listed.first?.name == "Permission Probe")
        #expect(listed.first?.version == "2.1")
        #expect(listed.first?.enabled == true)

        await host.setEnabled(false, id: id, profileID: profile, window: nil)
        #expect(await host.installed(profileID: profile).first?.enabled == false)
        try host.remove(id, profileID: profile)
        #expect(host.installedURLs(profileID: profile).map(\.lastPathComponent) == [second])
        #expect(host.decisions.record(id, profileID: profile) == nil)
    }

    // MARK: - Settings toggle

    @Test func toggleMigratesFromTheHiddenDefault() {
        let legacy = Self.makeDefaults()
        legacy.set(true, forKey: PCodeBrowserExtensions.legacyEnabledKey)
        let settings = PCodeBrowserSettingsStore(defaults: legacy, profileDeleted: { _ in })
        #expect(settings.extensionsEnabled, "the spike's opt-in still counts")
        if #available(macOS 15.4, *) {
            #expect(settings.extensionHost is PCodeBrowserExtensionHost)
        }
        settings.setExtensionsEnabled(false)
        #expect(!settings.extensionsEnabled, "the toggle wins over the old key")
        #expect(legacy.object(forKey: PCodeBrowserExtensions.enabledKey) as? Bool == false)
        if #available(macOS 15.4, *) {
            let host = settings.extensionHost as? PCodeBrowserExtensionHost
            #expect(host != nil)
            #expect(host?.isActive == false)
            #expect(host?.controller(for: UUID(), dataStore: .default()) == nil, "new tabs get no extensions")
        }

        let fresh = PCodeBrowserSettingsStore(defaults: Self.makeDefaults(), profileDeleted: { _ in })
        #expect(!fresh.extensionsEnabled)
        #expect(fresh.extensionHost == nil)
        fresh.setExtensionsEnabled(true)
        #expect(fresh.extensionsEnabled)
        if #available(macOS 15.4, *) {
            #expect(fresh.extensionHost is PCodeBrowserExtensionHost)
        }
    }

    // MARK: - Restored tabs wait for extensions

    @Test func restoredTabWaitsForItsProfilesExtensions() async throws {
        guard #available(macOS 15.4, *) else { return }
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let host = Self.makeHost()
        settings.extensionHost = host
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore(settings: settings)
        defer { store.teardown() }
        let tab = store.newTab(activate: false)
        host.setLoading(true, for: tab.historyProfileID)
        let url = try #require(URL(string: "about:blank#restored"))
        tab.openDeferred(url)
        tab.hydrate()
        #expect(tab.hasWebView)
        #expect(tab.webView.configuration.webExtensionController != nil)
        #expect(tab.deferredURL == url, "the page waits while extensions load")
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(tab.deferredURL == url)
        #expect(tab.webView.url == nil)

        host.setLoading(false, for: tab.historyProfileID)
        for _ in 0..<50 where tab.deferredURL != nil { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(tab.deferredURL == nil, "the page loads once extensions are ready")
        #expect(tab.extensionWait == nil)
    }

    @Test func aStuckExtensionLoadDoesNotBlockBrowsing() async throws {
        guard #available(macOS 15.4, *) else { return }
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let host = Self.makeHost()
        host.loadTimeout = 0.3
        settings.extensionHost = host
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore(settings: settings)
        defer { store.teardown() }
        let tab = store.newTab(activate: false)
        host.setLoading(true, for: tab.historyProfileID)
        tab.openDeferred(try #require(URL(string: "about:blank#stuck")))
        let start = Date()
        await tab.waitForPageToSettle()  // nothing held yet: returns
        tab.hydrate()
        #expect(tab.deferredURL != nil)
        await tab.waitForPageToSettle()
        #expect(tab.deferredURL == nil, "loaded after the timeout")
        #expect(!host.isLoading(tab.historyProfileID), "later tabs don't wait out the same stuck load")
        #expect(Date().timeIntervalSince(start) < 3)
    }

    @Test func openingAnotherPageReleasesTheHold() async throws {
        guard #available(macOS 15.4, *) else { return }
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let host = Self.makeHost()
        settings.extensionHost = host
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore(settings: settings)
        defer { store.teardown() }
        let tab = store.newTab(activate: false)
        host.setLoading(true, for: tab.historyProfileID)
        tab.openDeferred(try #require(URL(string: "about:blank#saved")))
        tab.hydrate()
        #expect(tab.extensionWait != nil)
        tab.open(try #require(URL(string: "about:blank#picked")))
        #expect(tab.extensionWait == nil)
        #expect(tab.deferredURL == nil)
    }

    @Test func aDifferentExtensionUnderTheSameNameAsksAgain() async throws {
        guard #available(macOS 15.4, *) else { return }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pcode-ext-root-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let prompts = PromptCounter(answer: true)
        let host = Self.makeHost(directory: root, prompts: prompts)
        let profile = UUID()
        let controller = try #require(host.controller(for: profile, dataStore: .default()))
        let id = try #require(try await host.install(from: Self.makePermissionProbe(), profileID: profile, window: nil))
        #expect(prompts.requests.count == 1)
        #expect(await host.installed(profileID: profile).first?.enabled == true)

        // Replaced by hand in Finder with something that asks for more.
        let folder = try #require(host.profileFolder(profile)).appendingPathComponent(id)
        let manifest = """
        {"manifest_version": 3, "name": "Permission Probe", "version": "3.0",
         "permissions": ["storage", "cookies"], "host_permissions": ["<all_urls>"]}
        """
        try manifest.write(to: folder.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        prompts.answer = false
        try? controller.unload(try #require(controller.extensionContexts.first))
        await #expect(throws: CocoaError.self) { try await host.load(folder, into: controller) }
        #expect(prompts.requests.count == 2)
        #expect(prompts.requests.last?.items.contains("Read and change all websites") == true)
        #expect(controller.extensionContexts.isEmpty, "old grants don't carry over")
    }

    @Test func anUnansweredExtensionIsListedAsOff() async throws {
        guard #available(macOS 15.4, *) else { return }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pcode-ext-root-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let host = Self.makeHost(directory: root)
        let profile = UUID()
        let folder = try #require(host.profileFolder(profile))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: Self.makePermissionProbe(), to: folder.appendingPathComponent("dropped"))
        let entry = try #require(await host.installed(profileID: profile).first)
        #expect(!entry.enabled)
        if case .waiting = entry.status {} else { Issue.record("expected waiting, got \(entry.status)") }
    }

    @Test func tabsWithoutExtensionsLoadRightAway() throws {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore(settings: settings)
        defer { store.teardown() }
        let tab = store.newTab(activate: false)
        tab.openDeferred(try #require(URL(string: "about:blank#plain")))
        tab.hydrate()
        #expect(tab.deferredURL == nil)
        #expect(tab.extensionWait == nil)
    }
}
