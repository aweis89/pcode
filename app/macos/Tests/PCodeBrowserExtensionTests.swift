import AppKit
import Combine
import Foundation
import SwiftUI
import Testing
import WebKit
@testable import Ghostty

/// A real `WKWebExtension` content script fills a login the way a password manager does
/// (silent `.value` writes, no events), and the agent's tools must not read any of it back.
@Suite(.serialized)
@MainActor
struct PCodeBrowserExtensionTests {
    @Test func extensionSystemThemeFollowsAppearanceChangesInsteadOfWindowTheme() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 300), configuration: config)
        let panel = NSPanel(contentRect: view.frame, styleMask: [.nonactivatingPanel], backing: .buffered, defer: false)
        panel.appearance = NSAppearance(named: .aqua)
        panel.contentView = view
        PCodeTestDisplay.show(panel)
        defer { panel.orderOut(nil) }
        let dark = try #require(NSAppearance(named: .darkAqua))
        let light = try #require(NSAppearance(named: .aqua))
        let changes = CurrentValueSubject<NSAppearance, Never>(dark)
        let observer = PCodeBrowserExtensions.followAppearance(view, changes: changes)
        defer { observer.cancel() }
        view.loadHTMLString("<meta name='color-scheme' content='light dark'><body>Appearance</body>", baseURL: nil)
        try await waitUntil { !view.isLoading && view.url != nil }
        for theme in [dark, light, dark] {
            changes.send(theme)
            let expected = theme === dark ? "true" : "false"
            let result = await Self.evaluate("""
                const query = matchMedia('(prefers-color-scheme: dark)');
                for (let i=0; i<50 && String(query.matches) !== '\(expected)'; i++) await new Promise(done=>setTimeout(done,20));
                return String(query.matches);
                """, in: view)
            #expect(result == expected)
        }
    }

    @Test func catalogSeparatesWorkingBuildsFromIssuesAndUntestedPicks() {
        typealias Pick = PCodeBrowserExtensionPick
        #expect(Pick.picks(matching: .tested).map(\.name) == [
            "Bitwarden", "Dark Reader", "Refined GitHub", "Tranquility Reader", "Vimium",
        ])
        #expect(Pick.picks(matching: .issues).map(\.name) == ["uBlock Origin Lite", "uBlock Origin"])
        #expect(Pick.picks(matching: .untested).allSatisfy { $0.result == nil })
        #expect(Pick.picks(matching: .all).allSatisfy { $0.releases.scheme == "https" })
    }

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

        // While the extension's password sits in the form the agent can't act on the page:
        // masking stops it reading the password, not submitting it.
        let elements = (snapshot["elements"] as? String) ?? ""
        let searchRef = try #require(elements.split(separator: "\n").first { $0.contains("\"Search\"") }
            .flatMap { $0.split(separator: " ").first }.map(String.init))
        let refused = await store.performRPCAction("type", params: ["ref": searchRef, "text": "cats"])
        #expect(refused["pending_credential"] as? Bool == true, "\(refused)")
        _ = try await pageJS(tab, "document.querySelector('#pass').value = '';")

        // What the agent typed itself stays readable, until something else rewrites it.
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
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let panelHeight = min(600, max(400, screen.height - 80))
        let panelRect = NSRect(
            x: screen.minX + 100,
            y: max(screen.minY, screen.maxY - panelHeight - 40),
            width: min(700, screen.width - 120),
            height: panelHeight
        )
        let panel = NSPanel(contentRect: panelRect,
                            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = first.webView
        PCodeTestDisplay.show(panel)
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
        // Overflow menu path goes through WebKit's `performAction` so popups preload and size cleanly.
        first.performExtensionAction(context)
        try await waitUntil { first.isAgentBlocked(for: .extensionPopover) }
        #expect(first.isAgentBlocked(for: .extensionPopover))
        let popover = try #require(context.action(for: first)?.popupPopover)
        #expect(popover.isShown)
        #expect(popover.contentSize.width > 60 && popover.contentSize.height > 60)
        let popoverWindow = try #require(popover.contentViewController?.view.window)
        if panel.frame.height >= 580 {
            // Opens downward into the browser pane rather than upward above the window's title bar.
            #expect(popoverWindow.frame.maxY <= panel.frame.maxY,
                    "popover \(popoverWindow.frame) should open downward below top of \(panel.frame)")
        }
        // Clicking the same extension action again toggles the popover closed.
        first.performExtensionAction(context)
        #expect(first.activeAgentBlockReasons == [.permissionPrompt])
        #expect(!popover.isShown)
        // Re-open so switching tabs proves tab switch also dismisses the popover.
        first.performExtensionAction(context)
        try await waitUntil { first.isAgentBlocked(for: .extensionPopover) }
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

    /// `chrome.runtime.reload()` keeps the context but orphans the open popup page; Pcode must close
    /// it and lift the agent block rather than leave a blank, locked popover (Bitwarden after login).
    @Test func extensionReloadClosesItsOpenPopup() async throws {
        guard #available(macOS 15.4, *) else { return }
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let host = PCodeBrowserExtensionTests.makeHost()
        settings.extensionHost = host
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore(settings: settings)
        defer { store.teardown() }
        let tab = store.activeTab
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let panel = NSPanel(contentRect: NSRect(x: screen.minX + 100, y: max(screen.minY, screen.maxY - 560),
                                                width: min(700, screen.width - 120), height: min(500, screen.height - 60)),
                            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = tab.webView
        PCodeTestDisplay.show(panel)
        defer { panel.orderOut(nil) }
        let controller = try #require(tab.webView.configuration.webExtensionController)
        let context = try await host.load(try Self.makeFakeVault(), into: controller, identifier: "reloader")
        let window = try #require(tab.window(for: context) as? PCodeBrowserExtensionWindow)
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<p>Host</p>")

        tab.performExtensionAction(context)
        try await waitUntil { window.isPresentingPopup(for: context) }
        let popup = try #require(context.action(for: tab)?.popupWebView)
        // The reload can tear down the calling page mid-call, so don't wait on its answer.
        _ = await Self.evaluate("chrome.runtime.reload(); return 'called';", in: popup, timeout: 1)
        try await waitUntil { !window.isPresentingPopup }
        #expect(!window.isPresentingPopup)
        #expect(!tab.isAgentBlocked(for: .extensionPopover))

        // The reloaded extension's popup opens again normally (allowing a slow reload under load).
        for _ in 0..<3 where !window.isPresentingPopup(for: context) {
            tab.performExtensionAction(context)
            try await waitUntil { window.isPresentingPopup(for: context) }
        }
        #expect(window.isPresentingPopup(for: context))
        #expect(tab.isAgentBlocked(for: .extensionPopover))
        window.dismissPopup(for: tab)
    }

    @Test func extensionPopoverLifecycleSizingReplacementAndUnload() async throws {
        guard #available(macOS 15.4, *) else { return }
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let host = PCodeBrowserExtensionTests.makeHost()
        settings.extensionHost = host
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore(settings: settings)
        defer { store.teardown() }
        let tab = store.activeTab
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let panelRect = NSRect(
            x: screen.minX + 100,
            y: max(screen.minY, screen.maxY - 560),
            width: min(700, screen.width - 120),
            height: min(500, screen.height - 60)
        )
        let panel = NSPanel(contentRect: panelRect,
                            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = tab.webView
        PCodeTestDisplay.show(panel)
        defer { panel.orderOut(nil) }
        let controller = try #require(tab.webView.configuration.webExtensionController)

        // Extension A with an explicitly sized compact popup (300×48) must NOT be inflated to 380×540.
        let extA = try Self.makeFakeVault()
        let compactHTML = "<!doctype html><html><body style='margin:0;width:300px;height:48px'>Compact</body></html>"
        try compactHTML.write(to: extA.appendingPathComponent("popup.html"), atomically: true, encoding: .utf8)
        let extB = try Self.makeFakeVault()
        let contextA = try await host.load(extA, into: controller, identifier: "ext-a")
        let contextB = try await host.load(extB, into: controller, identifier: "ext-b")
        let window = try #require(tab.window(for: contextA) as? PCodeBrowserExtensionWindow)
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<p>Host</p>")

        tab.performExtensionAction(contextA)
        try await waitUntil { tab.isAgentBlocked(for: .extensionPopover) }
        let popA = try #require(contextA.action(for: tab)?.popupPopover)
        #expect(popA.isShown)
        #expect(popA.contentSize.width >= 280 && popA.contentSize.width <= 320, "compact width preserved: \(popA.contentSize)")
        #expect(popA.contentSize.height <= 80, "compact height not inflated to 540: \(popA.contentSize)")
        let popAWin = try #require(popA.contentViewController?.view.window)
        #expect(popAWin.frame.maxY <= panel.frame.maxY, "compact popover opens downward into pane")

        // External close (e.g. clicking outside / Escape) releases the agent block.
        popA.close()
        try await waitUntil { !tab.isAgentBlocked(for: .extensionPopover) }
        #expect(!tab.isAgentBlocked(for: .extensionPopover))

        // Clicking a second extension replaces the open popover cleanly.
        tab.performExtensionAction(contextA)
        try await waitUntil { window.isPresentingPopup(for: contextA) }
        tab.performExtensionAction(contextB)
        try await waitUntil { window.isPresentingPopup(for: contextB) }
        #expect(!popA.isShown)
        #expect(tab.isAgentBlocked(for: .extensionPopover))

        // Detaching the webView from its window dismisses the popover and lifts the block.
        tab.webView.removeFromSuperview()
        #expect(!window.isPresentingPopup)
        #expect(!tab.isAgentBlocked(for: .extensionPopover))

        // Re-attach and verify deactivating extensions dismisses an open popover and lifts the block.
        panel.contentView = tab.webView
        tab.performExtensionAction(contextB)
        try await waitUntil { window.isPresentingPopup(for: contextB) }
        let popB = try #require(contextB.action(for: tab)?.popupPopover)
        #expect(popB.isShown)
        host.deactivate()
        #expect(!popB.isShown)
        #expect(!window.isPresentingPopup)
        #expect(!tab.isAgentBlocked(for: .extensionPopover))
    }

    /// An MV3 extension whose background touches WebKit-omitted APIs at startup (`notifications`,
    /// `webNavigation.onCreatedNavigationTarget`, `storage.managed`, `scripting.ExecutionWorld`)
    /// — which kills it without the compat shim — and answers "ping".
    static func makeTabDriver(module: Bool = false) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-tab-driver-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let type = module ? ", \"type\": \"module\"" : ""
        let manifest = """
        {"manifest_version": 3, "name": "Tab Driver", "version": "1.0",
         "permissions": ["tabs", "notifications", "webNavigation", "scripting", "storage", "nativeMessaging"],
         "background": {"service_worker": "worker.js"\(type)},
         "options_page": "options.html", "action": {"default_popup": "page.html"}}
        """
        let worker = """
        chrome.notifications.onClicked.addListener(() => {});
        chrome.webNavigation.onCreatedNavigationTarget.addListener(() => {});
        chrome.storage.managed.onChanged.addListener(() => {});
        if (chrome.scripting.ExecutionWorld.ISOLATED !== 'ISOLATED') throw new Error('bad ExecutionWorld');
        chrome.runtime.onMessage.addListener((message, sender, reply) => { reply(message === 'ping' ? 'pong' : null); });
        """
        try manifest.write(to: dir.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try worker.write(to: dir.appendingPathComponent("worker.js"), atomically: true, encoding: .utf8)
        for page in ["page.html", "options.html"] {
            try "<body>\(page)</body>".write(to: dir.appendingPathComponent(page), atomically: true, encoding: .utf8)
        }
        return dir
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    @Test func extensionOpensNavigatesAndClosesTabsInItsProfile() async throws {
        guard #available(macOS 15.4, *) else { return }
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let host = PCodeBrowserExtensionTests.makeHost()
        settings.extensionHost = host
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore(settings: settings)
        defer { store.teardown() }
        let first = store.activeTab
        let controller = try #require(first.webView.configuration.webExtensionController)
        let context = try await host.load(Self.makeTabDriver(), into: controller)
        let window = try #require(first.window(for: context) as? PCodeBrowserExtensionWindow)
        #expect(window.pane === store)

        // An extension page in an ordinary tab gates the agent before it even loads.
        let page = context.baseURL.appendingPathComponent("page.html")
        try first.openForExtension(page)
        #expect(first.isAgentBlocked(for: .extensionPopover))
        let snapshot = await store.performRPCAction("snapshot", params: [:])
        #expect((snapshot["blocked"] as? Bool) == true, "\(snapshot)")
        try await PCodeBrowserProfileTrustTests.loadAsUser(first, "<p>Plain</p>")
        try await waitUntil { !first.isAgentBlocked(for: .extensionPopover) }
        #expect(first.activeAgentBlockReasons.isEmpty, "an ordinary page lifts the gate")

        // runtime.openOptionsPage: a tab in the same profile and pane, built so the page gets
        // its extension APIs, and gated.
        try await host.webExtensionController(controller, openOptionsPageFor: context)
        #expect(store.tabs.count == 2)
        let options = try #require(store.tabs.last)
        #expect(options.profileID == first.profileID)
        #expect(options.webView.configuration.webExtensionController === controller)
        #expect(store.activeTabID == options.id)
        #expect(options.isSelected(for: context))
        #expect(!first.isSelected(for: context))
        #expect(options.isAgentBlocked(for: .extensionPopover))
        try await waitUntil { options.webView.url?.lastPathComponent == "options.html" && !options.webView.isLoading }
        try #require(options.webView.url?.lastPathComponent == "options.html")
        func run(_ script: String) async throws -> Any? {
            try await options.webView.callAsyncJavaScript(script, contentWorld: .page)
        }

        // Extension-page tabs carry none of Pcode's console/frame handlers or agent bridge scripts.
        #expect(!options.webView.configuration.userContentController.userScripts.contains {
            $0.source == PCodeInspectorBrowserStore.agentBridgeJS || $0.source == PCodeInspectorBrowserStore.consoleHookJS
        })
        for world in [WKContentWorld.page, PCodeInspectorBrowserStore.agentWorld] {
            let reachable = try await options.webView.callAsyncJavaScript(
                "const h = window.webkit && window.webkit.messageHandlers; return !!(h && (h.pcodeConsole || h.pcodeFrame));",
                contentWorld: world
            ) as? Bool
            #expect(reachable == false)
        }

        // Extension pages get the extension runtime UA (with Chrome/ so cross-browser extensions
        // don't spin on Safari-only native app loops); ordinary web tabs stay Safari.
        let extUA = try await run("return navigator.userAgent;") as? String
        let webUA = try await first.webView.callAsyncJavaScript("return navigator.userAgent;", contentWorld: .page) as? String
        #expect(extUA?.contains("Chrome/") == true, "\(extUA ?? "nil")")
        #expect(webUA?.contains("Chrome/") == false, "\(webUA ?? "nil")")

        // The background survived its compat-shimmed listeners; native messaging says no host.
        #expect(try await run("return await browser.runtime.sendMessage('ping');") as? String == "pong")
        let missing = try await run("""
            try { await browser.runtime.sendNativeMessage('com.example.app', {}); return 'sent'; }
            catch (error) { return String(error.message); }
            """) as? String
        #expect(missing?.contains("not found") == true, "\(missing ?? "nil")")

        // tabs.create, then tabs.update to an ordinary page lifts the gate once it commits.
        let createdID = try await run(
            "return (await browser.tabs.create({url: browser.runtime.getURL('page.html')})).id;") as? Int
        #expect(store.tabs.count == 3)
        let created = try #require(store.tabs.last)
        #expect(store.activeTabID == created.id)
        #expect(created.isAgentBlocked(for: .extensionPopover))
        _ = try await run("await browser.tabs.update(\(createdID ?? -1), {url: 'about:blank'}); return 1;")
        try await waitUntil { !created.isAgentBlocked(for: .extensionPopover) }
        #expect(created.activeAgentBlockReasons.isEmpty)

        // An ordinary tab updated to an extension page swaps web views, gets APIs, and gates
        // the agent; updating it back to an ordinary page swaps back and lifts the gate.
        let firstID = try await run(
            "return (await browser.tabs.query({})).find(t => !t.url || t.url.startsWith('http')).id;") as? Int
        _ = try await run("await browser.tabs.update(\(firstID ?? -1), {url: browser.runtime.getURL('page.html')}); return 1;")
        try await waitUntil { first.webView.url?.lastPathComponent == "page.html" && !first.webView.isLoading }
        #expect(first.isAgentBlocked(for: .extensionPopover))
        let swappedRuntime = try await first.webView.callAsyncJavaScript("return typeof browser?.runtime?.id;", contentWorld: .page) as? String
        #expect(swappedRuntime == "string")
        _ = try await run("await browser.tabs.update(\(firstID ?? -1), {url: 'about:blank'}); return 1;")
        try await waitUntil { !first.isAgentBlocked(for: .extensionPopover) }
        #expect(first.activeAgentBlockReasons.isEmpty)

        // Unknown extension URLs are refused cleanly by both tabs.update and tabs.create.
        let refused = try await run("""
            try { await browser.tabs.update(\(firstID ?? -1), {url: 'webkit-extension://00000000-0000-0000-0000-000000000000/page.html'}); return 'loaded'; }
            catch (error) { return 'refused'; }
            """) as? String
        #expect(refused == "refused")
        #expect(!first.isAgentBlocked(for: .extensionPopover))
        let refusedCreate = try await run("""
            try { await browser.tabs.create({url: 'webkit-extension://00000000-0000-0000-0000-000000000000/page.html'}); return 'opened'; }
            catch (error) { return 'refused'; }
            """) as? String
        #expect(refusedCreate == "refused")
        #expect(store.tabs.count == 3)

        // Tab metadata & zoom hooks, window close refusal, file:// rejection, busy-tab refusal.
        #expect(first.indexInWindow(for: context) == 0)
        #expect(options.indexInWindow(for: context) == 1)
        #expect(window.windowType(for: context) == .normal)
        try await first.setZoomFactor(1.25, for: context)
        #expect(abs(first.zoomFactor(for: context) - 1.25) < 0.01)
        try await first.setZoomFactor(.infinity, for: context)
        #expect(abs(first.zoomFactor(for: context) - 1.25) < 0.01)
        try await first.setZoomFactor(0, for: context)
        #expect(abs(first.zoomFactor(for: context) - 1.0) < 0.01)
        await #expect(throws: (any Error).self) { try await window.close(for: context) }
        let refusedFile = try await run("""
            try { await browser.tabs.create({url: 'file:///etc/hosts'}); return 'opened'; }
            catch (error) { return 'refused'; }
            """) as? String
        #expect(refusedFile == "refused")
        #expect(store.tabs.count == 3)
        // Extension-page tab metadata is redacted from agent-facing tab descriptions.
        let described = store.describe(options)
        #expect((described["url"] as? String) == "")
        #expect((described["title"] as? String) == "")
        #expect((described["status"] as? String) == "paused")
        // Busy tabs (agent action lock held) refuse extension mutations.
        first.agentActionLockHeld = true
        await #expect(throws: (any Error).self) { try await first.close(for: context) }
        await #expect(throws: (any Error).self) { try await first.loadURL(try #require(URL(string: "about:blank")), for: context) }
        first.agentActionLockHeld = false

        // Selecting and closing.
        try await first.activate(for: context)
        #expect(store.activeTabID == first.id)
        try await created.activate(for: context)
        #expect(store.activeTabID == created.id)
        _ = try await run("await browser.tabs.remove(\(createdID ?? -1)); return 1;")
        #expect(store.tabs.count == 2)
        #expect(created.isClosed)

        // openOptionsPage again reuses the options tab.
        try await first.activate(for: context)
        _ = try await run("await browser.runtime.openOptionsPage(); return 1;")
        #expect(store.tabs.count == 2)
        #expect(store.activeTabID == options.id)

        // windows.create opens its URLs as tabs in this pane and returns its window.
        let windowTabs = try await run("""
            const created = await browser.windows.create({url: ['about:blank', 'about:blank'], focused: true});
            const current = await browser.windows.getCurrent();
            return [created.id === current.id, (await browser.tabs.query({windowId: created.id})).length];
            """) as? [Any]
        #expect(store.tabs.count == 4)
        #expect((windowTabs?.first as? Bool) == true, "\(windowTabs ?? [])")
        #expect((windowTabs?.last as? Int) == 4, "\(windowTabs ?? [])")
        let privateWindow = try await run("""
            try { await browser.windows.create({incognito: true}); return 'opened'; }
            catch (error) { return 'refused'; }
            """) as? String
        #expect(privateWindow == "refused")
        #expect(store.tabs.count == 4)

        // A non-extension block (like user auth handoff) prevents extensions from stealing focus.
        try await first.activate(for: context)
        let authBlock = first.beginAgentBlock(.authentication)
        defer { first.endAgentBlock(authBlock) }
        _ = try await run("await browser.tabs.create({url: 'about:blank', active: true}); return 1;")
        #expect(store.tabs.count == 5)
        #expect(store.activeTabID == first.id, "auth handoff keeps focus")
    }

    @Test func extensionPageKeepsBlockAcrossClearPauseAndSwapsBackAfterUnload() async throws {
        guard #available(macOS 15.4, *) else { return }
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let host = PCodeBrowserExtensionTests.makeHost()
        settings.extensionHost = host
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore(settings: settings)
        defer { store.teardown() }
        let tab = store.activeTab
        let controller = try #require(tab.webView.configuration.webExtensionController)
        let context = try await host.load(Self.makeTabDriver(), into: controller)
        let pageURL = context.baseURL.appendingPathComponent("page.html")

        // Direct open() gates before commit and keeps the gate even if pause state clears.
        tab.open(pageURL)
        #expect(tab.isExtensionPageWebView)
        #expect(tab.isAgentBlocked(for: .extensionPopover))
        try await waitUntil { tab.webView.url?.lastPathComponent == "page.html" && !tab.webView.isLoading }
        tab.clearPauseState()
        #expect(tab.isAgentBlocked(for: .extensionPopover), "transferring/clearing pause state must keep extension-page gate")

        // Unload/deactivate the extension so weak extensionPageContext goes nil, then navigate
        // to an ordinary page: the tab must still swap back to an ordinary web view with bridge.
        host.deactivate()
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<p>Back to web</p>")
        try await waitUntil { !tab.isAgentBlocked(for: .extensionPopover) }
        #expect(!tab.isExtensionPageWebView)
        #expect(tab.webView.configuration.userContentController.userScripts.contains {
            $0.source == PCodeInspectorBrowserStore.agentBridgeJS
        })
        let webUA = try await tab.webView.callAsyncJavaScript("return navigator.userAgent;", contentWorld: .page) as? String
        #expect(webUA?.contains("Chrome/") == false, "\(webUA ?? "nil")")
    }

    @Test func extensionTabsNeverOpenWhereTheProfileIsGone() async throws {
        guard #available(macOS 15.4, *) else { return }
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let host = PCodeBrowserExtensionTests.makeHost()
        settings.extensionHost = host
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore(settings: settings)
        defer { store.teardown() }
        let first = store.activeTab
        let controller = try #require(first.webView.configuration.webExtensionController)
        let context = try await host.load(Self.makeTabDriver(), into: controller)
        // A controller for a profile with no pane open has nowhere to put a tab.
        let orphan = try #require(host.controller(for: UUID(), dataStore: .default()))
        let orphanContext = try await host.load(Self.makeTabDriver(), into: orphan)
        await #expect(throws: (any Error).self) {
            try await host.webExtensionController(orphan, openOptionsPageFor: orphanContext)
        }
        #expect(store.tabs.count == 1)
        // Turned off: nothing opens.
        host.deactivate()
        await #expect(throws: (any Error).self) {
            try await host.webExtensionController(controller, openOptionsPageFor: context)
        }
        #expect(store.tabs.count == 1)
    }

    @Test func bitwardenRequiresSavedProfileConsentAndClosesBeforeAgentAccess() throws {
        guard #available(macOS 15.4, *) else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("profiles.json")
        let profiles = PCodeProfileStore(fileURL: file, configDirURL: dir, onDelete: { _ in })
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = PCodeBrowserSettingsStore(defaults: defaults, profileStore: profiles, profileDeleted: { _ in })
        let id = PCodeBrowserProfile.defaultID
        let source = PCodeBrowserTab(settings: settings)
        defer { source.teardown() }
        #expect(PCodeBitwardenSession.Sites(source) == nil)
        settings.setAllowAgent(false, forProfile: id)
        let approved = try #require(PCodeBitwardenSession.Sites(source))
        let session = try PCodeBitwardenSession(profile: UUID(), sites: approved)
        defer { session.close() }
        var closedBeforeGrant = false
        session.onAccessRevoked = { closedBeforeGrant = profiles.profile(id: id)?.allowAgent == false }
        profiles.setAllowAgent(true, forProfile: id)
        #expect(closedBeforeGrant && !session.host.isActive)
        settings.setAllowAgent(false, forProfile: id)
        try FileManager.default.removeItem(at: file)
        #expect(!settings.isHumanOnly(id))
        #expect(PCodeBitwardenSession.Sites(source) == nil)
    }

    @Test func bitwardenWebsiteSessionsRequireHumanControl() async throws {
        guard #available(macOS 15.4, *) else { return }
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let id = try #require(settings.addProfile(name: "Example")?.id)
        let source = PCodeInspectorBrowserStore(settings: settings)
        defer { source.teardown() }
        let original = source.newTab(profileID: id)
        #expect(PCodeBitwardenSession.Sites(original) == nil)
        settings.setAllowAgent(false, forProfile: id)
        let privateTab = PCodeBrowserTab(dataStore: .nonPersistent(), profileID: id, settings: settings)
        defer { privateTab.teardown() }
        #expect(PCodeBitwardenSession.Sites(privateTab) == nil)
        let sites = try #require(PCodeBitwardenSession.Sites(original))
        #expect(PCodeBitwardenSession.Sites.startPage(URL(string: "https://example.test:8443/oauth/authorize?x=1#test"))?.absoluteString == "https://example.test:8443/oauth/authorize?x=1#test")
        #expect(PCodeBitwardenSession.Sites.startPage(URL(string: "http://example.test/login")) == nil)
        #expect(PCodeBitwardenSession.Sites.startPage(URL(string: "https://user@example.test/")) == nil)
        let start = URL(string: "https://example.test/login?next=1")
        #expect(PCodeBitwardenBrowser.returnPage(URL(string: "https://example.test/inbox?code=1#token=2"), start: start)?.absoluteString == "https://example.test/inbox")
        #expect(PCodeBitwardenBrowser.returnPage(URL(string: "https://idp.example.test/authorize"), start: start) == nil)
        #expect(PCodeBitwardenBrowser.returnPage(URL(string: "http://example.test/inbox"), start: start) == nil)
        #expect(PCodeBitwardenBrowser.returnPage(URL(string: "https://example.test/inbox"), start: nil) == nil)
        let vault = UUID()
        let session = try PCodeBitwardenSession(profile: vault, sites: sites)
        defer { session.close() }
        let tab = session.store.activeTab
        #expect(tab.dataStore === original.dataStore)
        #expect(tab.webView.configuration.webExtensionController?.configuration.identifier == vault)
        #expect(original.webView.configuration.webExtensionController == nil)
        #expect(!session.store.isAgentAllowed(tab) && !source.isAgentAllowed(original))
        #expect(!tab.webView.isInspectable && session.store.credentialProviders.isEmpty)
        #expect(session.store.transferTab(tab.id, to: source) == nil)
        #expect(session.host.controller(for: tab.historyProfileID, dataStore: .default()) == nil)
        settings.renameProfile(id, to: "Renamed")
        #expect(session.host.sites?.name == "Renamed")
        var revoked = false
        session.onAccessRevoked = { revoked = true }
        settings.setAllowAgent(true, forProfile: id)
        #expect(revoked && tab.isClosed && !session.host.isActive)
        #expect(!original.isClosed)
        #expect(throws: PCodeBitwardenSession.Failure.self) { try PCodeBitwardenSession(profile: vault, sites: sites) }
        await PCodeBitwardenBrowser.clearStorage(vault)
    }

    /// Serve a fresh document for the HTTPS login page without a network request.
    /// The document, not the test harness, decides whether it sees a login.
    private final class SignInFixture: NSObject, WKNavigationDelegate {
        var loads = 0
        /// Web views loading the fixture's own document, which must not be intercepted again.
        private var serving = Set<ObjectIdentifier>()
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard !serving.contains(ObjectIdentifier(webView)), let url = navigationAction.request.url,
                  ["/login", "/account"].contains(url.path), url.scheme == "https" else { return .allow }
            loads += 1
            serving.insert(ObjectIdentifier(webView))
            webView.loadHTMLString("<script>document.title = document.cookie.includes('fixture=active') ? 'Signed in' : 'Signed out'</script>",
                                   baseURL: url)
            return .cancel
        }
        /// Tabs whose own delegate the fixture replaced; commits still reach them so
        /// `committedURL` tracks the page as it would in the app.
        var tabs: [PCodeBrowserTab] = []
        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            serving.remove(ObjectIdentifier(webView))
            tabs.first { $0.webView === webView }?.webView(webView, didCommit: navigation)
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            serving.remove(ObjectIdentifier(webView))
        }
    }

    @Test func inlineBitwardenReturnsSignedInDefaultTabOnVirtualDisplay() async throws {
        guard #available(macOS 15.4, *) else { return }
        let screen = try #require(PCodeTestDisplay.screen)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = PCodeBrowserSettingsStore(defaults: Self.makeDefaults(), approvalDirectory: root)
        let store = PCodeInspectorBrowserStore(settings: settings, history: PCodeBrowserProfileTrustTests.makeHistory())
        defer { store.teardown() }
        let original = store.activeTab
        let sibling = store.newTab(activate: false)
        let view = original.webView
        let base = "https://\(UUID().uuidString.lowercased()).test"
        try await PCodeBrowserProfileTrustTests.loadAsUser(original, "<title>Signed out</title>", base: base + "/login?state=fixture")
        try #require(original.historyProfileID == PCodeBrowserProfile.defaultID)
        try #require(original.dataStore === WKWebsiteDataStore.default())
        let sites = try #require(PCodeBitwardenSession.Sites(sharing: original))
        try #require(sites.start?.absoluteString == base + "/login?state=fixture")
        let id = UUID()
        let prompts = PromptCounter(answer: true)
        let session = try PCodeBitwardenSession(profile: id, sites: sites, prompter: prompts.prompter)
        defer { session.close() }
        if let path = ProcessInfo.processInfo.environment["PCODE_BITWARDEN_TRIAL_ZIP"] {
            try await session.load(Data(contentsOf: URL(fileURLWithPath: path)))
            try #require(!session.store.activeTab.extensionActions.isEmpty)
        }
        let page = session.store.activeTab
        let fixture = SignInFixture()
        fixture.tabs = [original, page]
        view.navigationDelegate = fixture
        page.webView.navigationDelegate = fixture
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 960, height: 600), styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = NSHostingView(rootView: PCodeInspectorBrowserView(store: store))
        PCodeTestDisplay.show(panel)
        defer { panel.orderOut(nil) }
        try #require(panel.screen == screen)
        let browser = PCodeBitwardenBrowser.shared
        try #require(browser.beginSignIn(from: original))
        defer { browser.end() }
        try browser.mount(session)
        try await waitUntil { page.webView.window === panel && page.webView.title == "Signed out" }
        try #require(page.webView.window === panel && page.webView.title == "Signed out")
        #expect(browser.inlineStore(for: sibling) == nil)
        #expect(store.activeTab === original && store.tabs.count == 2 && view.window == nil)
        #expect(!store.isAgentAllowed(sibling) && !store.canTransferTab(original.id))
        #expect(!session.store.supportsAgent && page.webView.configuration.websiteDataStore === original.dataStore)
        #expect(session.store.settings.bitwardenStore?.identifier == id)
        let blocked = await store.performRPCAction("snapshot", params: [:])
        #expect(blocked["ok"] as? Bool == false)
        _ = try await page.webView.evaluateJavaScript("document.cookie = 'fixture=active; Path=/; Secure'")
        // Done returns to the page the user ended on, minus any token-bearing query or fragment.
        page.open(try #require(URL(string: base + "/account?code=secret#access_token=x")))
        try await waitUntil { page.committedURL?.path == "/account" }
        browser.finish(in: session.store)
        try await waitUntil { view.window === panel && view.title == "Signed in" }
        #expect(fixture.loads == 3)
        #expect(view.url?.absoluteString == base + "/account")
        #expect(view.window === panel && view.title == "Signed in")
        #expect(store.activeTab === original && original.webView === view && page.isClosed)
        #expect(settings.requiresPageApproval(original.historyProfileID) && !settings.loginPaused)
        _ = try await view.evaluateJavaScript("document.cookie = 'fixture=; Max-Age=0; Path=/; Secure'")
        await PCodeBitwardenBrowser.clearStorage(id)
    }

    @Test func concurrentBitwardenSplitUsesOneVaultAndIndependentProfiles() async throws {
        guard #available(macOS 15.4, *), let path = ProcessInfo.processInfo.environment["PCODE_BITWARDEN_TRIAL_ZIP"] else { return }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = PCodeBrowserSettingsStore(defaults: Self.makeDefaults(), approvalDirectory: root)
        let profile = try #require(settings.addProfile(name: "Second")?.id)
        defer { settings.deleteProfile(profile) }
        settings.setAllowAgent(false, forProfile: profile)
        let source = PCodeInspectorBrowserStore(settings: settings, history: PCodeBrowserProfileTrustTests.makeHistory())
        defer { source.teardown() }
        let a = source.activeTab
        let b = source.newTab(profileID: profile)
        let manager = PCodeBitwardenBrowser.shared
        let id = UUID()
        let prompts = PromptCounter(answer: true)
        let sitesA = try #require(PCodeBitwardenSession.Sites(sharing: a))
        let first = try PCodeBitwardenSession(profile: id, sites: sitesA, prompter: prompts.prompter)
        defer { manager.end(); first.close() }
        try #require(manager.beginSignIn(from: a))
        try await first.load(Data(contentsOf: URL(fileURLWithPath: path)))
        try manager.mount(first)
        let left = first.store.activeTab
        let base = "https://\(UUID().uuidString.lowercased()).test"
        try await PCodeBrowserProfileTrustTests.loadAsUser(left, "<title>A</title><input>", base: base + "/a")
        _ = try await left.webView.evaluateJavaScript("document.querySelector('input').value='draft'; document.cookie='fixture=A; Secure'")
        let serial = left.documentSerial
        let sitesB = try #require(PCodeBitwardenSession.Sites(b))
        #expect(!first.vault.authorize(sitesB) { false })
        #expect(throws: PCodeBitwardenSession.Failure.access) {
            try PCodeBitwardenSession(profile: id, sites: sitesB, sharing: first.vault)
        }
        #expect(first.vault.authorize(sitesB) { true })
        let second = try PCodeBitwardenSession(profile: id, sites: sitesB, sharing: first.vault)
        // The first popup is still waiting for its split to mount.
        let slow = Task { await manager.presentRequestedPopup(in: first.store) }
        try await Task.sleep(for: .milliseconds(70))
        #expect(manager.pendingPopup === left)
        defer { second.close() }
        try #require(manager.beginSignIn(from: b))
        try manager.mount(second)
        let right = second.store.activeTab
        await slow.value
        #expect(manager.pendingPopup === right)
        try await PCodeBrowserProfileTrustTests.loadAsUser(right, "<title>B</title><input>", base: base + "/b")
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 590), styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = NSHostingView(rootView: HStack {
            PCodeInspectorBrowserView(store: source, tab: a)
            PCodeInspectorBrowserView(store: source, tab: b)
        })
        PCodeTestDisplay.show(panel)
        defer { panel.orderOut(nil) }
        try await waitUntil { left.webView.window === panel && right.webView.window === panel }
        let context = try #require(left.extensionActions.first)
        try #require(right.extensionActions.first === context)
        #expect(first.store.settings.bitwardenStore === second.store.settings.bitwardenStore)
        #expect(left.dataStore === a.dataStore && right.dataStore === b.dataStore && a.dataStore !== b.dataStore)
        #expect(first.host.controller(for: a.historyProfileID, dataStore: a.dataStore, owner: settings) == nil)
        #expect(!first.store.supportsAgent && !second.store.supportsAgent && settings.manualSignIn)
        #expect(await Self.evaluate("return document.cookie", in: right.webView) == "")
        #expect(await Self.evaluate("return document.querySelector('input').value", in: left.webView) == "draft")
        source.selectTab(a.id)
        source.selectTab(b.id)
        #expect(left.documentSerial == serial && manager.inlineStore(for: a) === first.store)
        #expect(manager.inlineStore(for: b) === second.store)
        // Simulate a lock transition with a harmless test marker, never a vault key.
        // Exercise the real publisher popup, currentWindow routing and extension storage.
        try await Task.sleep(for: .seconds(2))
        for (tab, route, before, after) in [(left, "/a", "none", "open"), (right, "/b", "open", "locked"), (left, "/a", "locked", "locked")] {
            if context.action(for: tab)?.popupPopover?.isShown != true { PCodeBitwardenToolbar.showPopup(for: tab) }
            try await waitUntil { context.action(for: tab)?.popupPopover?.isShown == true }
            let popup = try #require(context.action(for: tab)?.popupWebView)
            let result = await Self.evaluate("""
                const tabs = await browser.tabs.query({active:true,currentWindow:true});
                const state = (await browser.storage.local.get('fixtureLock')).fixtureLock || 'none';
                await browser.storage.local.set({fixtureLock:'\(after)'});
                return tabs.length === 1 && tabs[0].url.endsWith('\(route)') ? state : 'wrong tab';
                """, in: popup)
            #expect(result == before)
        }
        _ = try await left.webView.evaluateJavaScript("document.cookie='fixture=; Max-Age=0; Secure'")
        let sibling = source.newTab(profileID: profile, activate: false)
        let siblingSites = try #require(PCodeBitwardenSession.Sites(sibling))
        let third = try PCodeBitwardenSession(profile: id, sites: siblingSites, sharing: first.vault)
        defer { third.close() }
        try #require(manager.beginSignIn(from: sibling))
        try manager.mount(third)
        #expect(third.store.activeTab.dataStore === right.dataStore && third.store !== second.store)
        manager.finish(in: third.store)
        #expect(!right.isClosed && !left.isClosed && settings.manualSignIn)
        source.closeTab(a.id)
        #expect(left.isClosed && !right.isClosed && context.isLoaded && settings.manualSignIn)
        #expect(manager.inlineStore(for: b) === second.store && !source.isAgentAllowed(b))
        #expect((await source.performRPCAction("snapshot", params: [:]))["ok"] as? Bool == false)
        manager.finish(in: second.store)
        #expect(right.isClosed && !context.isLoaded && !settings.loginPaused && !manager.hasProtectedTabs)
        #expect(settings.requiresPageApproval(a.historyProfileID) && settings.isHumanOnly(profile))
        await PCodeBitwardenBrowser.clearStorage(id)
    }

    @Test func bitwardenSharesOnlyWebsiteSessionsOnVirtualDisplay() async throws {
        guard #available(macOS 15.4, *), let path = ProcessInfo.processInfo.environment["PCODE_BITWARDEN_TRIAL_ZIP"] else { return }
        let screen = try #require(PCodeTestDisplay.screen)
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let id = try #require(settings.addProfile(name: "Example")?.id)
        settings.setAllowAgent(false, forProfile: id)
        let source = PCodeInspectorBrowserStore(settings: settings)
        defer { source.teardown() }
        let original = source.newTab(profileID: id)
        let cookie = try #require(HTTPCookie(properties: [.name: "pcodeTest", .value: "before", .domain: "example.test", .path: "/"]))
        await original.dataStore.httpCookieStore.setCookie(cookie)
        let prompts = PromptCounter(answer: true)
        let vault = UUID()
        let sites = try #require(PCodeBitwardenSession.Sites(original))
        let session = try PCodeBitwardenSession(profile: vault, sites: sites, prompter: prompts.prompter)
        defer { session.close() }
        try await session.load(Data(contentsOf: URL(fileURLWithPath: path)))
        let tab = session.store.activeTab
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 960, height: 600), styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = NSHostingView(rootView: PCodeBrowserWindowContent(store: session.store))
        PCodeTestDisplay.show(panel)
        defer { panel.orderOut(nil) }
        try #require(panel.screen == screen)
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<input type=password>", base: "https://example.test/login")
        try await Task.sleep(for: .seconds(2))
        let context = try #require(tab.extensionActions.first)
        #expect(prompts.requests.first?.items.contains { $0.contains("Example") } == true)
        let cookies = await tab.webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        #expect(cookies.contains { $0.name == "pcodeTest" && $0.value == "before" })
        PCodeBitwardenToolbar.showPopup(for: tab)
        try await waitUntil { context.action(for: tab)?.popupPopover?.isShown == true }
        let popup = try #require(context.action(for: tab)?.popupWebView)
        #expect(popup.configuration.websiteDataStore.identifier == vault)
        let system = NSApplication.shared.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
        let media = await Self.evaluate("return String(matchMedia('(prefers-color-scheme: dark)').matches)", in: popup)
        #expect(media == (system == .darkAqua ? "true" : "false"))
        let passwordSaver = await Self.evaluate("return typeof chrome.privacy?.services?.passwordSavingEnabled?.set", in: popup)
        #expect(passwordSaver == "undefined")
        let active = await Self.evaluate("return (await browser.tabs.query({active:true,currentWindow:true})).some(t => t.url === 'https://example.test/login') ? 'yes' : 'no'", in: popup)
        #expect(active == "yes")
        let updated = try #require(HTTPCookie(properties: [.name: "pcodeTest", .value: "after", .domain: "example.test", .path: "/"]))
        await tab.webView.configuration.websiteDataStore.httpCookieStore.setCookie(updated)
        settings.setAllowAgent(true, forProfile: id)
        #expect(!context.isLoaded && tab.isClosed)
        await PCodeBitwardenBrowser.clearStorage(vault)
        let remaining = await original.dataStore.httpCookieStore.allCookies()
        #expect(remaining.contains { $0.name == "pcodeTest" && $0.value == "after" })
        await original.dataStore.httpCookieStore.deleteCookie(updated)
    }

    @Test func persistentBitwardenUsesDedicatedStoresAndBlocksTransfers() async throws {
        guard #available(macOS 15.4, *) else { return }
        let id = UUID()
        let session = try PCodeBitwardenSession(profile: id)
        let store = session.store
        let tab = store.activeTab
        let regular = PCodeBrowserTabTests.makeStore()
        defer { regular.teardown() }
        #expect(tab.dataStore.identifier == id)
        #expect(tab.dataStore !== regular.activeTab.dataStore)
        #expect(tab.webView.configuration.webExtensionController?.configuration.identifier == id)
        #expect(!tab.webView.isInspectable && !store.supportsAgent)
        #expect(!store.profile(for: tab).allowAgent)
        #expect(store.credentialProviders.isEmpty)
        #expect(session.host.controller(for: tab.historyProfileID, dataStore: .default()) == nil)
        #expect(store.transferTab(tab.id, to: regular) == nil)
        #expect(regular.transferAllTabs(to: store).isEmpty)
        let palette = PCodeWorkspace.routeBrowserPalette(.all, poppedOut: false, vault: store)
        #expect(palette == nil)
        #expect(store.tabs.count == 2 && store.activeTab !== tab)
        #expect(store.activeTab.dataStore === tab.dataStore)
        let search = PCodeWorkspace.routeBrowserPalette(.tabs, poppedOut: false, vault: store)
        #expect(search == nil && store.tabs.count == 2)
        #expect(PCodeWorkspace.routeBrowserPalette(.all, poppedOut: true, vault: nil)?.poppedOut == true)
        session.close()
        #expect(tab.isClosed)
        await PCodeBitwardenBrowser.clearStorage(id)
    }

    /// A synthetic marker in the publisher's extension storage, never a signed-in vault.
    @Test func bitwardenToolbarReopensAndClearsStorageOnVirtualDisplay() async throws {
        guard #available(macOS 15.4, *), let path = ProcessInfo.processInfo.environment["PCODE_BITWARDEN_TRIAL_ZIP"] else { return }
        let screen = try #require(PCodeTestDisplay.screen)
        let id = UUID()
        let package = try Data(contentsOf: URL(fileURLWithPath: path))
        let prompts = PromptCounter(answer: true)
        func visit(_ pass: Int) async throws {
            let session = try PCodeBitwardenSession(profile: id, prompter: prompts.prompter)
            defer { session.close() }
            try await session.load(package)
            let store = session.store
            let tab = store.activeTab
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 960, height: 600), styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.contentView = NSHostingView(rootView: PCodeBrowserWindowContent(store: store))
            PCodeTestDisplay.show(panel)
            defer { panel.orderOut(nil) }
            try #require(panel.screen == screen)
            try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<input type=password>", base: "https://example.test/login")
            try await Task.sleep(for: .seconds(2))
            let context = try #require(tab.extensionActions.first)
            #expect(!context.hasPermission(.nativeMessaging))
            #expect(!context.isInspectable)
            PCodeBitwardenToolbar.showPopup(for: tab)
            try await waitUntil { context.action(for: tab)?.popupPopover?.isShown == true }
            let popup = try #require(context.action(for: tab)?.popupWebView)
            #expect(popup.configuration.websiteDataStore.identifier == id)
            let marker = await Self.evaluate("return (await browser.storage.local.get('pcodeTestMarker')).pcodeTestMarker || 'absent'", in: popup)
            #expect(marker == (pass == 1 ? "saved" : "absent"))
            let originMarker = await Self.evaluate("return localStorage.getItem('pcodeOriginTest') || 'absent'", in: popup)
            #expect(originMarker == (pass == 1 ? "saved" : "absent"))
            if pass == 0 {
                let originSaved = await Self.evaluate("localStorage.setItem('pcodeOriginTest','saved'); return 'done'", in: popup)
                #expect(originSaved == "done")
                let saved = await Self.evaluate("await browser.storage.local.set({pcodeTestMarker:'saved'}); return 'done'", in: popup)
                #expect(saved == "done")
            }
            _ = store.newTab()
            try await waitUntil { context.action(for: tab)?.popupPopover?.isShown != true }
        }
        try await visit(0)
        try await visit(1)
        #expect(prompts.requests.filter { $0.kind == .install }.count == 1)
        await PCodeBitwardenBrowser.clearStorage(id)
        try await visit(2)
        #expect(prompts.requests.filter { $0.kind == .install }.count == 2)
        await PCodeBitwardenBrowser.clearStorage(id)
    }

    @Test func bitwardenTrialIsSeparateFromPrivateAndRegularBrowsing() async throws {
        guard #available(macOS 15.4, *) else { return }
        let prompts = PromptCounter(answer: true)
        let trial = try PCodeBitwardenSession(prompter: prompts.prompter)
        defer { trial.close() }
        let store = trial.store
        let tab = store.activeTab
        let regular = PCodeBrowserTabTests.makeStore()
        defer { regular.teardown() }
        #expect(!store.supportsAgent && !store.profile(for: tab).allowAgent)
        #expect(store.credentialProviders.isEmpty)
        #expect(!tab.dataStore.isPersistent)
        #expect(!tab.webView.isInspectable)
        #expect(tab.dataStore !== regular.activeTab.dataStore)
        #expect(tab.webView.configuration.webExtensionController != nil)
        #expect(trial.host.controller(for: tab.historyProfileID, dataStore: .default()) == nil)
        #expect(trial.host.controller(for: tab.historyProfileID, dataStore: .nonPersistent()) == nil)
        #expect(Self.makeHost().controller(for: tab.historyProfileID, dataStore: tab.dataStore) == nil)
        #expect(store.transferTab(tab.id, to: regular) == nil)
        #expect(regular.transferAllTabs(to: store).isEmpty)
        let second = store.newTab()
        #expect(tab.downloads.list !== regular.activeTab.downloads.list)
        #expect(tab.downloads.list === second.downloads.list)
        let download = UUID().uuidString
        tab.downloads.list.started(id: download, progress: Progress(totalUnitCount: 1), cancel: {})
        tab.downloads.list.finished(id: download, state: .completed, destination: URL(fileURLWithPath: "/tmp/trial-example"))
        #expect(second.downloads.list.items.contains { $0.id == download })
        #expect(!regular.activeTab.downloads.list.items.contains { $0.id == download })
        #expect(second.dataStore === tab.dataStore)
        #expect(second.webView.configuration.webExtensionController === tab.webView.configuration.webExtensionController)
        try await PCodeBrowserProfileTrustTests.loadAsUser(second, "<input type=password>", base: "https://example.test/login")
        let bridge = try await second.webView.callAsyncJavaScript(
            "return !!(window.__pcodeBrowser || window.webkit?.messageHandlers?.pcodeFrame);", contentWorld: PCodeInspectorBrowserStore.agentWorld)
        #expect(bridge as? Bool == false)
        #expect((await store.performRPCAction("snapshot", params: [:]))["ok"] as? Bool == false)
        #expect((await second.performAgentAction("screenshot", params: [:]))["ok"] as? Bool == false)
        #expect(store.history.entries(profileID: second.historyProfileID).isEmpty)
        await #expect(throws: PCodeBitwardenSession.Failure.self) { try await trial.load(Data("not the verified archive".utf8)) }
        #expect(prompts.requests.isEmpty)
    }

    @Test func endingTrialDuringConsentRejectsALateAllow() async throws {
        guard #available(macOS 15.4, *) else { return }
        var answer: CheckedContinuation<Bool, Never>?
        let trial = try PCodeBitwardenSession { _ in
            await withCheckedContinuation { answer = $0 }
        }
        defer { trial.close() }
        let controller = try #require(trial.store.webView.configuration.webExtensionController)
        let folder = try Self.makeFakeVault()
        defer { try? FileManager.default.removeItem(at: folder) }
        let loading = Task { try await trial.host.load(folder, into: controller) }
        try await waitUntil { answer != nil }
        let suspended = try #require(answer)
        loading.cancel()
        trial.cancel()
        suspended.resume(returning: true)
        do {
            _ = try await loading.value
            Issue.record("Trial loaded after cancellation")
        } catch is CancellationError {}
        #expect(controller.extensionContexts.isEmpty)
        #expect(!trial.host.isActive)
        #expect(trial.host.decisions.records.isEmpty)
    }

    @Test func desktopRegistrationIsScopedToTheActualAddOnAndBundledProxy() throws {
        typealias Desktop = PCodeBitwardenDesktop
        #expect(!Desktop.verifiedChild(getpid()), "The running test binary is not Bitwarden’s signed helper")
        func allows(_ name: String, _ executable: String, _ addon: String) throws -> Bool {
            let manifest: [String: Any] = ["name": name, "type": "stdio", "path": executable, "allowed_extensions": [addon]]
            return Desktop.authorizesAddon(try JSONSerialization.data(withJSONObject: manifest))
        }
        #expect(try allows(Desktop.name, Desktop.executable.path, Desktop.addonID))
        #expect(try !allows("unrelated", Desktop.executable.path, Desktop.addonID))
        #expect(try !allows(Desktop.name, "/tmp/other", Desktop.addonID))
        #expect(try !allows(Desktop.name, Desktop.executable.path, "untrusted"))
    }

    @Test func desktopFramesHandleFragmentationAndRejectOtherCommands() throws {
        typealias Desktop = PCodeBitwardenDesktop
        var reader = Desktop.Reader()
        let message: [String: Any] = ["type": "bitwarden-ipc-message", "message": ["destination": "DesktopRenderer", "payload": [1, 2] as [UInt8]] as [String: Any]]
        let frame = try #require(Desktop.frame(message))
        #expect(try reader.receive(frame.prefix(2)).isEmpty)
        let frames = try reader.receive(frame.dropFirst(2) + frame)
        #expect(frames.count == 2)
        #expect(Desktop.frame(["command": "unrelated"]) == nil)
        #expect(Desktop.frame(["type": "bitwarden-ipc-message", "message": ["destination": "Unknown", "payload": [0]]]) == nil)
        #expect(throws: CocoaError.self) { try reader.receive(Data([255, 255, 255, 255])) }
    }

    /// Only the publisher build runs here. The other end is an in-memory stand-in:
    /// this test never launches Desktop, sends an unlock request or opens a vault.
    @Test func bitwardenDesktopPermissionFromPopoutOnVirtualDisplay() async throws {
        guard #available(macOS 15.4, *), let path = ProcessInfo.processInfo.environment["PCODE_BITWARDEN_TRIAL_ZIP"] else { return }
        let screen = try #require(PCodeTestDisplay.screen)
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let id = UUID()
        let prompts = PromptCounter(answer: true)
        let session = try PCodeBitwardenSession(profile: id, prompter: prompts.prompter)
        defer { session.close() }
        let link = PCodeBitwardenDesktopLink(verify: { false }) { throw CancellationError() }
        var approvals = 0
        try await session.load(data) { approvals += 1; return link }
        let tab = session.store.activeTab
        let controller = try #require(tab.webView.configuration.webExtensionController)
        let context = try #require(controller.extensionContexts.first)
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = NSHostingView(rootView: PCodeInspectorBrowserView(store: session.store))
        PCodeTestDisplay.show(panel)
        defer { panel.orderOut(nil) }
        try #require(panel.screen == screen)
        tab.open(context.baseURL.appendingPathComponent("popup/index.html").appending(queryItems: [URLQueryItem(name: "uilocation", value: "popout")]))
        try await waitUntil { tab.webView.url?.scheme == "webkit-extension" && !tab.webView.isLoading }
        let request = "return String(await browser.permissions.request({permissions:['nativeMessaging']}))"
        let mixed = await session.host.webExtensionController(controller, promptForPermissions: [.nativeMessaging, .tabs], in: tab, for: context)
        #expect(mixed.0.isEmpty && approvals == 0)
        prompts.answer = false
        let denied = await Self.evaluate(request, in: tab.webView)
        #expect(denied == "false")
        #expect(approvals == 0 && !context.hasPermission(.nativeMessaging) && session.host.desktopLink == nil)
        prompts.answer = true
        let answer = await Self.evaluate(request, in: tab.webView)
        #expect(answer == "true")
        #expect(prompts.requests.filter { $0.kind == .runtime }.count == 2)
        #expect(approvals == 1 && context.hasPermission(.nativeMessaging) && session.host.desktopLink === link)
        let contains = await Self.evaluate("return String(await browser.permissions.contains({permissions:['nativeMessaging']}))", in: tab.webView)
        #expect(contains == "true")
        session.close()
        #expect(session.host.desktopLink == nil)
        let reopened = try PCodeBitwardenSession(profile: id, prompter: prompts.prompter)
        defer { reopened.close() }
        try await reopened.load(data, desktop: link)
        #expect(prompts.requests.filter { $0.kind == .install }.count == 1)
        reopened.close()
        await PCodeBitwardenBrowser.clearStorage(id)
    }

    @Test func bitwardenTrialDesktopTransportOnVirtualDisplay() async throws {
        guard #available(macOS 15.4, *), let path = ProcessInfo.processInfo.environment["PCODE_BITWARDEN_TRIAL_ZIP"] else { return }
        let screen = try #require(PCodeTestDisplay.screen)
        let prompts = PromptCounter(answer: true)
        let trial = try PCodeBitwardenSession(prompter: prompts.prompter)
        defer { trial.close() }
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        let tab = trial.store.activeTab
        panel.contentView = tab.webView
        PCodeTestDisplay.show(panel)
        defer { panel.orderOut(nil) }
        try #require(panel.screen == screen)
        let toExtension = Pipe(), fromExtension = Pipe()
        let response = Data(#"{"command":"connected"}"#.utf8)
        var length = UInt32(response.count)
        let hello = withUnsafeBytes(of: &length) { Data($0) } + response
        var launched = false, stopped = false
        let link = PCodeBitwardenDesktopLink(verify: { true }) {
            launched = true
            try toExtension.fileHandleForWriting.write(contentsOf: hello)
            return .init(input: fromExtension.fileHandleForWriting, output: toExtension.fileHandleForReading, stop: { stopped = true })
        }
        try await trial.load(Data(contentsOf: URL(fileURLWithPath: path)), desktop: link)
        let controller = try #require(tab.webView.configuration.webExtensionController)
        let context = try #require(controller.extensionContexts.first)
        #expect(prompts.requests.first?.items.contains { $0.contains("Bitwarden Desktop") } == true)
        #expect(context.hasPermission(.nativeMessaging))
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<input type=password>", base: "https://example.test/login")
        for _ in 0..<150 where link.state != .connected { try await Task.sleep(for: .milliseconds(100)) }
        try #require(launched)
        try #require(link.state == .connected)
        // The SDK answers the connector's hello with its discovery frame. Only
        // check framing, never print or decode its private payload.
        var fd = pollfd(fd: fromExtension.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        for _ in 0..<50 {
            if Darwin.poll(&fd, 1, 0) > 0 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(fd.revents & Int16(POLLIN) != 0)
        let header = try #require(try fromExtension.fileHandleForReading.read(upToCount: 4))
        try #require(header.count == 4)
        let size = header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        #expect(size > 0 && size <= PCodeBitwardenDesktop.limit)
        trial.close()
        #expect(stopped && trial.host.desktopLink == nil)
    }

    /// Opt-in test with the SHA-256 pinned publisher ZIP. No account or user profile.
    @Test func bitwardenTrialReachesSignInOnVirtualDisplay() async throws {
        guard #available(macOS 15.4, *), let path = ProcessInfo.processInfo.environment["PCODE_BITWARDEN_TRIAL_ZIP"] else { return }
        let screen = try #require(PCodeTestDisplay.screen)
        let prompts = PromptCounter(answer: true)
        let trial = try PCodeBitwardenSession(prompter: prompts.prompter)
        defer { trial.close() }
        let tab = trial.store.activeTab
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = NSHostingView(rootView: PCodeBrowserWindowContent(store: trial.store))
        PCodeTestDisplay.show(panel)
        defer { panel.orderOut(nil) }
        try #require(panel.screen == screen)
        let package = try Data(contentsOf: URL(fileURLWithPath: path))
        try await trial.load(package)
        let controller = try #require(tab.webView.configuration.webExtensionController)
        let context = try #require(controller.extensionContexts.first)
        #expect(!context.isInspectable)
        #expect(trial.host.desktopLink == nil)
        #expect(!context.hasPermission(.nativeMessaging))
        #expect(context.hasAccessToPrivateData)
        #expect(prompts.requests.first?.items.contains { $0.contains("private tabs") } == true)
        let messaging = await trial.host.webExtensionController(controller, promptForPermissions: [.nativeMessaging], in: tab, for: context)
        #expect(messaging.0.isEmpty)
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<input type=password>", base: "https://example.test/login")
        try await Task.sleep(for: .seconds(3))
        trial.store.selectTab(tab.id)
        tab.performExtensionAction(context)
        try await waitUntil { context.action(for: tab)?.popupPopover?.isShown == true }
        try #require(tab.isAgentBlocked(for: .extensionPopover))
        let popup = try #require(context.action(for: tab)?.popupWebView)
        var ready = false
        for _ in 0..<30 {
            let state = await Self.evaluate("""
                const visible = e => e.getClientRects().length && !e.disabled;
                if ([...document.querySelectorAll('input[type=email],input[formcontrolname=email]')].some(visible)) return 'ready';
                const button = [...document.querySelectorAll('button,a')].find(e => visible(e) && /^(log ?in|sign ?in|skip|not now|skip for now)$/i.test(e.innerText.trim()));
                button?.click(); return 'waiting';
                """, in: popup, timeout: 2)
            if state == "ready" { ready = true; break }
            try await Task.sleep(for: .milliseconds(500))
        }
        #expect(ready)
        #expect(tab.isAgentBlocked(for: .extensionPopover))
        #expect(!popup.configuration.websiteDataStore.isPersistent)
        #expect(!popup.isInspectable)
        let seesFixture = await Self.evaluate("""
            const tabs = await browser.tabs.query({active:true, currentWindow:true});
            return tabs.some(t => t.url === 'https://example.test/login') ? 'yes' : 'no';
            """, in: popup)
        #expect(seesFixture == "yes")
        trial.close()
        #expect(!context.isLoaded)
        #expect(tab.isClosed)
        let declined = try PCodeBitwardenSession(prompter: PromptCounter(answer: false).prompter)
        defer { declined.close() }
        do {
            let disabled = PCodeBitwardenDesktopLink(verify: { false }, launch: {
                Issue.record("Rejected pairing attempted to launch a helper")
                throw CocoaError(.userCancelled)
            })
            try await declined.load(package, desktop: disabled)
            Issue.record("Refused trial should not load an extension")
        } catch CocoaError.userCancelled {}
        let otherController = try #require(declined.store.webView.configuration.webExtensionController)
        #expect(otherController !== controller)
        #expect(otherController.extensionContexts.isEmpty)
        #expect(declined.host.desktopLink == nil)
    }

    @Test func newTrialDoesNotInheritExtensionStorageOrSiteCookies() async throws {
        guard #available(macOS 15.4, *) else { return }
        let screen = try #require(PCodeTestDisplay.screen)
        let folder = try Self.makeTabDriver()
        defer { try? FileManager.default.removeItem(at: folder) }
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        defer { panel.orderOut(nil) }
        for _ in 0..<2 {
            let trial = try PCodeBitwardenSession(prompter: PromptCounter(answer: true).prompter)
            defer { trial.close() }
            let tab = trial.store.activeTab
            panel.contentView = tab.webView
            PCodeTestDisplay.show(panel)
            try #require(panel.screen == screen)
            let controller = try #require(tab.webView.configuration.webExtensionController)
            let context = try await trial.host.load(folder, into: controller, identifier: "bitwarden-trial")
            try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<p>Trial</p>", base: "https://example.test/")
            let roundTrip = try await pageJS(tab, """
                if (document.cookie.includes('probe=')) return false;
                document.cookie = 'probe=present; Secure';
                return document.cookie.includes('probe=present');
                """)
            #expect(roundTrip as? Bool == true)
            tab.performExtensionAction(context)
            try await waitUntil { context.action(for: tab)?.popupPopover?.isShown == true }
            let popup = try #require(context.action(for: tab)?.popupWebView)
            let state = await Self.evaluate("""
                if ((await browser.storage.local.get('probe')).probe) return 'retained';
                await browser.storage.local.set({probe: true});
                return (await browser.storage.local.get('probe')).probe ? 'fresh' : 'failed';
                """, in: popup)
            #expect(state == "fresh")
        }
    }

    @Test func trialContentScriptsFillOnlyTheirOwnWindow() async throws {
        guard #available(macOS 15.4, *) else { return }
        let trial = try PCodeBitwardenSession(prompter: PromptCounter(answer: true).prompter)
        defer { trial.close() }
        let tab = trial.store.activeTab
        let controller = try #require(tab.webView.configuration.webExtensionController)
        let folder = try Self.makeFakeVault()
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try await trial.host.load(folder, into: controller)
        let page = """
            <form><input id=user><input id=pass type=password><input id=note>
            <div id=editor></div><div id=plain></div><select id=exp><option>11</option></select></form>
            """
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, page)
        var filled = false
        for _ in 0..<100 where !filled {
            filled = try await pageJS(tab, "return document.body.dataset.filled === '1';") as? Bool == true
            if !filled { try await Task.sleep(for: .milliseconds(50)) }
        }
        #expect(filled)
        let normal = PCodeBrowserTabTests.makeStore()
        defer { normal.teardown() }
        try await PCodeBrowserProfileTrustTests.loadAsUser(normal.activeTab, page)
        #expect(normal.webView.configuration.webExtensionController == nil)
        #expect(try await pageJS(normal.activeTab, "return document.getElementById('pass').value === '';") as? Bool == true)
    }

    @Test func bitwardenMV2LoadsDisposalKeysBeforeSDKAndSuppliesOnlyExecutionWorld() async throws {
        let folder = try Self.makeTabDriver()
        defer { try? FileManager.default.removeItem(at: folder) }
        let manifest = folder.appendingPathComponent("manifest.json")
        let shim = folder.appendingPathComponent(PCodeBrowserExtensionCompat.shimFile)
        func source(_ id: String, version: Int = 2, trial: Bool = true) throws -> String {
            try """
            {"manifest_version": \(version), "name": "Lab", "version": "1", "permissions": ["storage"],
             "browser_specific_settings": {"gecko": {"id": "\(id)"}}}
            """.write(to: manifest, atomically: true, encoding: .utf8)
            try PCodeBrowserExtensionCompat.patch(folder, bitwardenTrial: trial)
            return try String(contentsOf: shim, encoding: .utf8)
        }
        let id = "{446900e4-71c2-419f-a6a7-df9c091e268b}"
        let other = try source("another-addon")
        #expect(try source(id, version: 3) == other)
        #expect(try source(id, trial: false) == other)
        let bitwarden = try source(id)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: config)
        let result = try await view.callAsyncJavaScript("""
            function apply(globalThis, Symbol, console) { \(bitwarden) }
            function unrelated(globalThis, Symbol, console) { \(other) }
            const space = {chrome: {}};
            const symbols = {for: Symbol.for};
            unrelated(space, symbols, {});
            if (symbols.dispose || space.chrome.scripting) return 'unexpected global patch';
            apply(space, symbols, {});
            if (typeof symbols.dispose !== 'symbol' || typeof symbols.asyncDispose !== 'symbol') return 'missing keys';
            let released = false;
            class Ref { [symbols.dispose]() { released = true; } }
            apply(space, symbols, {});
            new Ref()[symbols.dispose]();
            if (!released) return 'SDK cleanup failed';
            const api = space.chrome.scripting;
            if (api.ExecutionWorld.MAIN !== 'MAIN' || api.ExecutionWorld.ISOLATED !== 'ISOLATED' || api.executeScript) return 'bad enum';
            const key = Symbol('native');
            const native = {for: Symbol.for, dispose: key};
            const existing = {chrome: {scripting: {ExecutionWorld: {MAIN: 'existing'}}}};
            apply(existing, native, {});
            return native.dispose === key && existing.chrome.scripting.ExecutionWorld.MAIN === 'existing' ? 'ok' : 'overwrote native';
            """, contentWorld: .page)
        #expect(result as? String == "ok")
    }

    @Test func compatShimPatchesOnlyExtensionsThatAskForNotifications() throws {
        let classic = try Self.makeTabDriver()
        try PCodeBrowserExtensionCompat.patch(classic)
        try PCodeBrowserExtensionCompat.patch(classic)
        let worker = try String(contentsOf: classic.appendingPathComponent("worker.js"), encoding: .utf8)
        #expect(worker.hasPrefix(PCodeBrowserExtensionCompat.scriptMarker + " importScripts(\"/__pcode_compat.js\");\n"))
        #expect(worker.components(separatedBy: PCodeBrowserExtensionCompat.scriptMarker).count == 2, "patched once")
        #expect(FileManager.default.fileExists(atPath: classic.appendingPathComponent("__pcode_compat.js").path))

        let module = try Self.makeTabDriver(module: true)
        try PCodeBrowserExtensionCompat.patch(module)
        let moduleWorker = try String(contentsOf: module.appendingPathComponent("worker.js"), encoding: .utf8)
        #expect(moduleWorker.hasPrefix(PCodeBrowserExtensionCompat.scriptMarker + " import \"/__pcode_compat.js\";\n"))

        // MV2 background page: a script tag at the top of <head>.
        let page = try Self.makeTabDriver()
        try """
        {"manifest_version": 2, "name": "Page", "version": "1", "permissions": ["notifications"],
         "background": {"page": "bg/background.html"}}
        """.write(to: page.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: page.appendingPathComponent("bg"), withIntermediateDirectories: true)
        try "<html><head><script src=\"a.js\"></script></head></html>"
            .write(to: page.appendingPathComponent("bg/background.html"), atomically: true, encoding: .utf8)
        try PCodeBrowserExtensionCompat.patch(page)
        try PCodeBrowserExtensionCompat.patch(page)
        let html = try String(contentsOf: page.appendingPathComponent("bg/background.html"), encoding: .utf8)
        #expect(html == "<html><head>\(PCodeBrowserExtensionCompat.pageMarker)<script src=\"/__pcode_compat.js\"></script><script src=\"a.js\"></script></head></html>")

        // MV2 background scripts array: inline block, idempotent and upgradeable;
        // webNavigation-only permission must not inject chrome.notifications.
        let scriptsExt = try Self.makeTabDriver()
        try """
        {"manifest_version": 2, "name": "Scripts", "version": "1", "permissions": ["webNavigation"],
         "background": {"scripts": ["bg.js"]}}
        """.write(to: scriptsExt.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try "\(PCodeBrowserExtensionCompat.scriptMarker)\nold();\n\(PCodeBrowserExtensionCompat.scriptEndMarker)\n\"use strict\";\nconsole.log(1);\n"
            .write(to: scriptsExt.appendingPathComponent("bg.js"), atomically: true, encoding: .utf8)
        try PCodeBrowserExtensionCompat.patch(scriptsExt)
        try PCodeBrowserExtensionCompat.patch(scriptsExt)
        let bg = try String(contentsOf: scriptsExt.appendingPathComponent("bg.js"), encoding: .utf8)
        #expect(bg.hasPrefix("\(PCodeBrowserExtensionCompat.scriptMarker) \"use strict\";"))
        #expect(bg.hasSuffix("\"use strict\";\nconsole.log(1);\n"))
        #expect(!bg.contains("old();"))
        #expect(!bg.contains("defineMissing(space, 'notifications'"))
        #expect(bg.components(separatedBy: PCodeBrowserExtensionCompat.scriptMarker).count == 2)

        // Scripted extension HTML pages (popups, options) also receive the compat tag;
        // static pages without <script>, sandboxed pages, HTML comments, <header>,
        // non-UTF-8 auxiliary files, and UTF-8 BOM manifests are handled safely.
        let bomManifest = Data([0xEF, 0xBB, 0xBF]) + Data("""
        {"manifest_version": 3, "name": "HTML Edge", "version": "1.0",
         "permissions": ["notifications"],
         "background": {"service_worker": "worker.js"},
         "sandbox": {"pages": ["sandbox.html"]}}
        """.utf8)
        try bomManifest.write(to: classic.appendingPathComponent("manifest.json"))
        try "<html><head><script src=\"popup.js\"></script></head></html>"
            .write(to: classic.appendingPathComponent("page.html"), atomically: true, encoding: .utf8)
        try "<html><head><title>Credits</title></head><body>Plain</body></html>"
            .write(to: classic.appendingPathComponent("credits.html"), atomically: true, encoding: .utf8)
        try "<html><head><script src=\"sandbox.js\"></script></head></html>"
            .write(to: classic.appendingPathComponent("sandbox.html"), atomically: true, encoding: .utf8)
        try "<!-- <head> --><header><script src=\"a.js\"></script></header>"
            .write(to: classic.appendingPathComponent("header-only.html"), atomically: true, encoding: .utf8)
        try Data([0xFF, 0xFE, 0x00, 0x3C]).write(to: classic.appendingPathComponent("bad-utf8.html"))
        try PCodeBrowserExtensionCompat.patch(classic)
        let patchedPopup = try String(contentsOf: classic.appendingPathComponent("page.html"), encoding: .utf8)
        #expect(patchedPopup.contains("\(PCodeBrowserExtensionCompat.pageMarker)<script src=\"/__pcode_compat.js\"></script>"))
        let untouchedCredits = try String(contentsOf: classic.appendingPathComponent("credits.html"), encoding: .utf8)
        #expect(!untouchedCredits.contains(PCodeBrowserExtensionCompat.pageMarker))
        let untouchedSandbox = try String(contentsOf: classic.appendingPathComponent("sandbox.html"), encoding: .utf8)
        #expect(!untouchedSandbox.contains(PCodeBrowserExtensionCompat.pageMarker))
        let headerOnly = try String(contentsOf: classic.appendingPathComponent("header-only.html"), encoding: .utf8)
        #expect(headerOnly.hasPrefix("\(PCodeBrowserExtensionCompat.pageMarker)<script src=\"/__pcode_compat.js\"></script><!-- <head> --><header>"))

        // Manifest with optional_permissions: ["privacy", "notifications"] (no required permissions)
        // is patched for permissions compat without injecting chrome.notifications.
        let optionalPrivacy = try Self.makeTabDriver()
        try """
        {"manifest_version": 3, "name": "OptPrivacy", "version": "1",
         "optional_permissions": ["privacy", "notifications"],
         "background": {"service_worker": "worker.js"}}
        """.write(to: optionalPrivacy.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try PCodeBrowserExtensionCompat.patch(optionalPrivacy)
        let optShim = try String(contentsOf: optionalPrivacy.appendingPathComponent("__pcode_compat.js"), encoding: .utf8)
        #expect(!optShim.contains("defineMissing(space, 'notifications'"))

        // No shimmed permission: untouched. A path outside the folder: refused.
        let fake = try Self.makeFakeVault()
        let before = try Data(contentsOf: fake.appendingPathComponent("manifest.json"))
        try PCodeBrowserExtensionCompat.patch(fake)
        #expect(!FileManager.default.fileExists(atPath: fake.appendingPathComponent("__pcode_compat.js").path))
        #expect(try Data(contentsOf: fake.appendingPathComponent("manifest.json")) == before)
        let escape = try Self.makeTabDriver()
        try """
        {"manifest_version": 3, "name": "Escape", "version": "1", "permissions": ["notifications"],
         "background": {"service_worker": "../outside.js"}}
        """.write(to: escape.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        #expect(throws: (any Error).self) { try PCodeBrowserExtensionCompat.patch(escape) }
    }

    /// `console.error("label", err)` in a patched extension must surface the Error's name,
    /// message and extension-relative frame in `WKWebExtensionContext.errors` (which otherwise
    /// drops every argument after the first), without serializing plain objects.
    @Test func compatShimSurfacesConsoleErrorDetailsAndEnablesInspector() async throws {
        guard #available(macOS 15.4, *) else { return }
        let ext = try Self.makeTabDriver()
        try """
        <!doctype html><html><head><script src="page.js"></script></head><body>Popup</body></html>
        """.write(to: ext.appendingPathComponent("page.html"), atomically: true, encoding: .utf8)
        try """
        const hostile = { get rejection() { throw new Error('boom getter'); } };
        const cyclic = {}; cyclic.rejection = cyclic;
        console.error('Unhandled error in angular', new TypeError('cannot read foo'));
        console.error('Wrapped rejection', hostile, { rejection: new RangeError('bad bounds') });
        console.error('DOM failure', cyclic, new DOMException('denied', 'NotAllowedError'));
        console.error('Plain object ignored', { name: 'Login', message: 'secret-password' });
        """.write(to: ext.appendingPathComponent("page.js"), atomically: true, encoding: .utf8)

        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let host = PCodeBrowserExtensionTests.makeHost()
        settings.extensionHost = host
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore(settings: settings)
        defer { store.teardown() }
        let tab = store.activeTab
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = tab.webView
        PCodeTestDisplay.show(panel)
        defer { panel.orderOut(nil) }
        let controller = try #require(tab.webView.configuration.webExtensionController)
        let context = try await host.load(ext, into: controller, identifier: "err-detail")
        #expect(context.isInspectable)
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<p>Host</p>")

        tab.performExtensionAction(context)
        try await waitUntil { tab.isAgentBlocked(for: .extensionPopover) }
        try await waitUntil {
            context.errors.contains { $0.localizedDescription.contains("Plain object ignored") }
        }
        let messages = context.errors.map(\.localizedDescription)
        #expect(messages.contains { $0.contains("Unhandled error in angular: [page.js:") && $0.contains("TypeError: cannot read foo") })
        #expect(messages.contains { $0.contains("Wrapped rejection: [page.js:") && $0.contains("RangeError: bad bounds") })
        #expect(messages.contains { $0.contains("DOM failure:") && $0.contains("NotAllowedError: denied") })
        #expect(messages.contains { $0.contains("Plain object ignored") })
        #expect(!messages.contains { $0.contains("secret-password") })
        window(for: tab)?.dismissPopup(for: tab)
    }

    /// WebKit throws synchronously from `permissions.contains`/`request`/`remove` for Chrome
    /// permission names it does not implement (such as `privacy`, which Bitwarden checks under
    /// our Chrome UA). The compat shim must turn those into `false` (both callback and Promise
    /// forms) while keeping valid permissions and real invalid-call errors intact.
    @Test func compatShimReturnsFalseForUnsupportedPermissions() async throws {
        guard #available(macOS 15.4, *) else { return }
        let ext = try Self.makeTabDriver()
        try """
        {"manifest_version": 3, "name": "PermShim", "version": "1.0",
         "permissions": ["storage"],
         "action": {"default_popup": "page.html"},
         "background": {"service_worker": "worker.js"}}
        """.write(to: ext.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try """
        <!doctype html><html><head><script src="page.js"></script></head><body id="out">pending</body></html>
        """.write(to: ext.appendingPathComponent("page.html"), atomically: true, encoding: .utf8)
        try """
        (async () => {
          const cb = (fn, arg) => new Promise((resolve, reject) => {
            try { fn(arg, v => resolve({ v, err: chrome.runtime?.lastError?.message || null })); } catch (e) { reject(e); }
          });
          const res = {};
          const { contains: unboundContains } = chrome.permissions;
          const cCb = await cb(unboundContains, { permissions: ['privacy'] });
          res.containsCb = cCb.v;
          res.containsCbErr = cCb.err;
          res.containsChromePromise = await chrome.permissions.contains({ permissions: ['privacy'] });
          res.containsPromise = await browser.permissions.contains({ permissions: ['privacy'] });
          res.containsMixed = await browser.permissions.contains({ permissions: ['storage', 'privacy'] });
          res.containsValid = await browser.permissions.contains({ permissions: ['storage'] });
          const rCb = await cb(chrome.permissions.request.bind(chrome.permissions), { permissions: ['privacy'] });
          res.requestCb = rCb.v;
          res.requestCbErr = rCb.err;
          res.requestChromePromise = await chrome.permissions.request({ permissions: ['privacy'] });
          res.requestPromise = await browser.permissions.request({ permissions: ['privacy'] });
          res.requestMixed = await browser.permissions.request({ permissions: ['storage', 'privacy'] });
          const rmCb = await cb(chrome.permissions.remove.bind(chrome.permissions), { permissions: ['privacy'] });
          res.removeCb = rmCb.v;
          res.removeCbErr = rmCb.err;
          res.removeChromePromise = await chrome.permissions.remove({ permissions: ['privacy'] });
          res.removePromise = await browser.permissions.remove({ permissions: ['privacy'] });
          res.removeMixed = await browser.permissions.remove({ permissions: ['storage', 'privacy'] });
          const realErrCb = await cb(chrome.permissions.remove.bind(chrome.permissions), { permissions: ['storage'] });
          res.realErrValIsUndef = realErrCb.v === undefined;
          res.realErrPresent = typeof realErrCb.err === 'string' && realErrCb.err.length > 0;
          res.invalidThrew = false;
          try { await browser.permissions.contains(); } catch (_) { res.invalidThrew = true; }
          res.badTypeThrew = false;
          try { await browser.permissions.contains({ permissions: [123] }); } catch (_) { res.badTypeThrew = true; }
          res.badCbThrew = false;
          try { await chrome.permissions.contains({ permissions: ['privacy'] }, 123); } catch (_) { res.badCbThrew = true; }
          document.getElementById('out').textContent = JSON.stringify(res);
        })().catch(e => {
          document.getElementById('out').textContent = 'ERR:' + e;
          console.error('perm-test-failed', e);
        });
        """.write(to: ext.appendingPathComponent("page.js"), atomically: true, encoding: .utf8)

        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let host = PCodeBrowserExtensionTests.makeHost()
        settings.extensionHost = host
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore(settings: settings)
        defer { store.teardown() }
        let tab = store.activeTab
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = tab.webView
        PCodeTestDisplay.show(panel)
        defer { panel.orderOut(nil) }
        let controller = try #require(tab.webView.configuration.webExtensionController)
        let context = try await host.load(ext, into: controller, identifier: "perm-shim")
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<p>Host</p>")

        tab.performExtensionAction(context)
        try await waitUntil { tab.isAgentBlocked(for: .extensionPopover) }
        let popupWebView = try #require(context.action(for: nil)?.popupWebView)
        var raw = ""
        for _ in 0..<200 {
            let text = (try? await popupWebView.evaluateJavaScript("document.getElementById('out')?.textContent || ''")) as? String ?? ""
            raw = text
            if text != "pending" && !text.isEmpty { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let data = try #require(raw.data(using: .utf8))
        let parsed = try #require(try? JSONSerialization.jsonObject(with: data) as? [String: Any], "unexpected popup output: \(raw)")
        #expect(parsed["containsCb"] as? Bool == false, "raw=\(raw)")
        #expect(parsed["containsCbErr"] is NSNull, "raw=\(raw)")
        #expect(parsed["containsChromePromise"] as? Bool == false, "raw=\(raw)")
        #expect(parsed["containsPromise"] as? Bool == false, "raw=\(raw)")
        #expect(parsed["containsMixed"] as? Bool == false, "raw=\(raw)")
        #expect(parsed["containsValid"] as? Bool == true, "raw=\(raw)")
        #expect(parsed["requestCb"] as? Bool == false, "raw=\(raw)")
        #expect(parsed["requestCbErr"] is NSNull, "raw=\(raw)")
        #expect(parsed["requestChromePromise"] as? Bool == false, "raw=\(raw)")
        #expect(parsed["requestPromise"] as? Bool == false, "raw=\(raw)")
        #expect(parsed["requestMixed"] as? Bool == false, "raw=\(raw)")
        #expect(parsed["removeCb"] as? Bool == false, "raw=\(raw)")
        #expect(parsed["removeCbErr"] is NSNull, "raw=\(raw)")
        #expect(parsed["removeChromePromise"] as? Bool == false, "raw=\(raw)")
        #expect(parsed["removePromise"] as? Bool == false, "raw=\(raw)")
        #expect(parsed["removeMixed"] as? Bool == false, "raw=\(raw)")
        #expect(parsed["realErrValIsUndef"] as? Bool == true, "raw=\(raw)")
        #expect(parsed["realErrPresent"] as? Bool == true, "raw=\(raw)")
        #expect(parsed["invalidThrew"] as? Bool == true, "raw=\(raw)")
        #expect(parsed["badTypeThrew"] as? Bool == true, "raw=\(raw)")
        #expect(parsed["badCbThrew"] as? Bool == true, "raw=\(raw)")
        #expect(!context.errors.contains { $0.localizedDescription.contains("is not a valid permission") })
        window(for: tab)?.dismissPopup(for: tab)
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
        let env = ProcessInfo.processInfo.environment
        // Opt in with TEST_RUNNER_PCODE_EXTENSION_PROBE_SIGNIN=1 for a fresh Bitwarden
        // build. Verify the login UI without entering or submitting any account data.
        let checkSignIn = env["PCODE_EXTENSION_PROBE_SIGNIN"] == "1"
        var reachedSignIn = false
        defer { #expect(!checkSignIn || reachedSignIn) }
        // PCODE_EXTENSION_PROBE_PERSISTENT=1 uses a persistent controller, as real profiles do.
        let host = env["PCODE_EXTENSION_PROBE_PERSISTENT"] == "1"
            ? PCodeBrowserExtensionHost(
                directory: nil, persistent: true,
                decisions: PCodeBrowserExtensionDecisions(defaults: Self.makeDefaults()),
                prompter: PromptCounter(answer: true).prompter)
            : PCodeBrowserExtensionTests.makeHost()
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        settings.extensionHost = host
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore(settings: settings)
        let tab = store.activeTab
        defer { store.teardown() }
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = tab.webView
        PCodeTestDisplay.show(panel)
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
        // A working background can open an onboarding tab. The extension action would
        // otherwise be a no-op on our inactive tab, leaving the test probing a hidden view.
        if store.activeTab !== tab {
            log("restoring test tab after onboarding")
            store.selectTab(tab.id)
        }
        log("registered=\(context.openTabs.contains(tab)) active=\(context.focusedWindow?.activeTab?(for: context) === tab)")
        let action = context.action(for: tab)
        log("action=\(action?.label ?? "none") popup=\(action?.presentsPopup ?? false)")
        if let action, !action.presentsPopup {
            // Extensions like 1Password leave default_popup unset once initialized with no account
            // and handle action.onClicked by opening an onboarding tab.
            let tabsBefore = store.tabs.count
            tab.performExtensionAction(context)
            try await Task.sleep(nanoseconds: 2_000_000_000)
            let opened = store.tabs.count > tabsBefore ? store.tabs.last : nil
            let loadedState: String
            if let opened {
                loadedState = await Self.evaluate(
                    "return [document.readyState, document.body?.childElementCount, typeof browser?.runtime?.id].join('|');",
                    in: opened.webView
                )
            } else {
                loadedState = "none"
            }
            log("action click tabs \(tabsBefore)->\(store.tabs.count) popupNow=\(action.presentsPopup) openedPath=\(opened?.webView.url?.path ?? "none") gated=\(opened?.isAgentBlocked(for: .extensionPopover) ?? false) state=\(loadedState)")
            if let opened {
                if FileManager.default.fileExists(atPath: copy.appendingPathComponent("build.info").path) {
                    log("opened build.info=\(await Self.evaluate("""
                        try {
                          const r = await fetch(chrome.runtime.getURL('./build.info'));
                          return 'status=' + r.status + ' ok=' + r.ok;
                        } catch (e) { return 'err:' + e; }
                        """, in: opened.webView))")
                }
                if let wasmPath = Self.firstWasmRelativePath(in: copy) {
                    log("opened wasm-probe (\(wasmPath))=\(await Self.evaluate("""
                        try {
                          const res = await fetch('/\(wasmPath)');
                          const ct = res.headers.get('Content-Type');
                          const buf = await res.arrayBuffer();
                          let compiled = 'no';
                          try { await WebAssembly.compile(buf); compiled = 'ok'; } catch (e) { compiled = 'compile-err:' + e; }
                          return 'status=' + res.status + ' type=' + res.type + ' ct=' + ct + ' bytes=' + buf.byteLength + ' compile=' + compiled;
                        } catch (e) {
                          return 'fetch-err:' + e;
                        }
                        """, in: opened.webView))")
                }
            }
        }
        if let action, action.presentsPopup {
            log("action enabled=\(action.isEnabled) anchor=\(tab.webView.visibleRect) attached=\(tab.webView.window != nil)")
            tab.performExtensionAction(context)
            for _ in 0..<100 where !tab.isAgentBlocked(for: .extensionPopover) {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            log("popover gated=\(tab.isAgentBlocked(for: .extensionPopover))")
            guard let popup = action.popupWebView else { log("popup unavailable"); return }
            try await Task.sleep(nanoseconds: 1_000_000_000)
            // Capability flags only, never page text or an extension's account data. Separate
            // calls tell a hung page (nothing answers) from a hung API (only that call stalls).
            log("popup responsive=\(await Self.evaluate("return 'yes';", in: popup))")
            log("popup page=\(await Self.evaluate("""
                return [document.readyState, document.body?.childElementCount, navigator.userAgent,
                        typeof browser, typeof chrome, typeof chrome?.notifications,
                        typeof chrome?.webNavigation?.onCreatedNavigationTarget,
                        typeof chrome?.offscreen, typeof chrome?.sidePanel].join('|');
                """, in: popup))")
            log("popup tabs.query=\(await Self.evaluate("""
                const tabs = await browser.tabs.query({active: true, currentWindow: true});
                return 'found test tab=' + tabs.some(t => t.url === 'https://example.com/login');
                """, in: popup))")
            // Check whether a bundled .wasm file can be fetched/instantiated under the extension's CSP.
            if let wasmPath = Self.firstWasmRelativePath(in: copy) {
                log("popup wasm-probe (\(wasmPath))=\(await Self.evaluate("""
                    try {
                      const res = await fetch('/\(wasmPath)');
                      const ct = res.headers.get('Content-Type');
                      const buf = await res.arrayBuffer();
                      let compiled = 'no';
                      try { await WebAssembly.compile(buf); compiled = 'ok'; } catch (e) { compiled = 'compile-err:' + e; }
                      return 'status=' + res.status + ' type=' + res.type + ' ct=' + ct + ' bytes=' + buf.byteLength + ' compile=' + compiled;
                    } catch (e) {
                      return 'fetch-err:' + e;
                    }
                    """, in: popup))")
            }
            if checkSignIn {
                var lastState = ""
                for _ in 0..<30 {
                    let state = await Self.evaluate("""
                        const visible = e => e.getClientRects().length && !e.disabled;
                        const fields = document.querySelectorAll('input[type=email], input[formcontrolname=email], input[autocomplete=email], input[name=email]');
                        if ([...fields].some(e => visible(e) && !e.readOnly)) return 'ready';
                        const login = [...document.querySelectorAll('button, a')].find(e =>
                            visible(e) && /^(log ?in|sign ?in)( to (bitwarden|your vault))?$/i.test(e.innerText.trim()));
                        if (login) { login.click(); return 'open login'; }
                        const visibleCount = selector => [...document.querySelectorAll(selector)].filter(visible).length;
                        const skip = [...document.querySelectorAll('button, a')].find(e =>
                            visible(e) && /^(skip|not now|skip tutorial|skip for now)$/i.test(e.innerText.trim()));
                        if (skip) { skip.click(); return 'skip onboarding'; }
                        const hints = ['log in', 'sign in', 'unlock', 'error', 'extension', 'email', 'account', 'unsupported',
                            'browser', 'autofill', 'pin', 'webassembly', 'next', 'get started', 'continue', 'default', 'biometric']
                          .filter(word => document.body?.innerText.toLowerCase().includes(word));
                        return `inputs=${visibleCount('input')} buttons=${visibleCount('button,a')} hints=${hints.join(',')}`;
                        """, in: popup, timeout: 2)
                    if state != lastState {
                        log("sign-in UI: \(state)")
                        lastState = state
                    }
                    if state == "ready" {
                        reachedSignIn = true
                        break
                    }
                    try await Task.sleep(nanoseconds: 500_000_000)
                }
                log("sign-in field ready=\(reachedSignIn)")
                #expect(tab.isAgentBlocked(for: .extensionPopover))
            } else if let email = env["PCODE_EXTENSION_PROBE_LOGIN"], !email.isEmpty {
                try await Self.probeLogin(popup, email: email, log: log)
            }
            if env["PCODE_EXTENSION_PROBE_RELOAD"] == "1" {
                // Password managers reload themselves (chrome.runtime.reload) after login or lock,
                // sometimes with their popup still open.
                log("reload call=\(await Self.evaluate("chrome.runtime.reload(); return 'called';", in: popup, timeout: 2))")
                for second in 1...6 {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                    let current = controller.extensionContexts.first
                    let newPopup = current.flatMap { $0.action(for: tab)?.popupWebView }
                    log("reload +\(second)s contexts=\(controller.extensionContexts.count) same=\(current === context) loaded=\(context.isLoaded) gated=\(tab.isAgentBlocked(for: .extensionPopover)) shown=\(window(for: tab)?.isPresentingPopup ?? false) oldPopupURL=\(popup.url?.path ?? "nil") oldAlive=\(await Self.evaluate("return 'yes';", in: popup, timeout: 1)) newPopup=\(newPopup.map { $0 === popup ? "same" : "different" } ?? "nil")")
                }
            }
            log("popup errors=\(context.errors.map(\.localizedDescription))")
            window(for: tab)?.dismissPopup(for: tab)
        }
        // Onboarding and options pages open in extension tabs.
        do {
            try await host.webExtensionController(controller, openOptionsPageFor: context)
            if let options = store.tabs.last, options !== tab {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                log("options tab gated=\(options.isAgentBlocked(for: .extensionPopover)) api=\(await Self.evaluate("return typeof browser?.runtime?.id;", in: options.webView))")
            }
        } catch {
            log("options tab=\(error.localizedDescription)")
        }
        log("final errors=\(context.errors.map(\.localizedDescription))")
        store.selectTab(tab.id)
        let injected = try await tab.webView.callAsyncJavaScript(
            "return Array.from(document.documentElement.querySelectorAll('*')).filter(e => !/^(HTML|HEAD|BODY|FORM|LABEL|INPUT|BUTTON|META|TITLE)$/.test(e.tagName)).map(e => e.tagName.toLowerCase()).join(',');",
            contentWorld: .page
        ) as? String
        log("injected-elements=\(injected ?? "")")
    }

    @available(macOS 15.4, *)
    private func window(for tab: PCodeBrowserTab) -> PCodeBrowserExtensionWindow? {
        tab.extensionWindow as? PCodeBrowserExtensionWindow
    }

    /// Finds the first `.wasm` resource inside an unpacked extension directory, if any.
    private static func firstWasmRelativePath(in root: URL) -> String? {
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return nil }
        let prefix = root.standardizedFileURL.path + "/"
        for case let url as URL in enumerator where url.pathExtension.lowercased() == "wasm" {
            let path = url.standardizedFileURL.path
            if path.hasPrefix(prefix) { return String(path.dropFirst(prefix.count)) }
        }
        return nil
    }

    /// Drives a Bitwarden-style login in the popup with a made-up email and a wrong password,
    /// logging only UI structure (paths, button labels, alert text), never field values.
    @available(macOS 15.4, *)
    private static func probeLogin(_ popup: WKWebView, email: String, log: (String) -> Void) async throws {
        let state = """
            const vis = e => e.offsetParent !== null;
            const inputs = [...document.querySelectorAll('input')].filter(vis)
              .map(i => (i.getAttribute('formcontrolname') || i.name || i.id || '?') + ':' + i.type);
            const buttons = [...document.querySelectorAll('button')].filter(vis)
              .map(b => b.innerText.trim().slice(0, 30)).filter(Boolean);
            const alerts = [...document.querySelectorAll('[role=alert], bit-toast, .toast, bit-callout')]
              .map(a => a.innerText.trim().slice(0, 80)).filter(Boolean);
            return JSON.stringify({hash: location.hash, len: document.body?.innerText.length,
              spin: !!document.querySelector('.bwi-spin, [class*=spinner], .loading'), inputs, buttons, alerts});
            """
        func setValue(_ selector: String, _ value: String) -> String {
            """
            const el = document.querySelector(\(selector.debugDescription));
            if (!el) return 'missing';
            el.focus();
            Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(el, \(value.debugDescription));
            el.dispatchEvent(new Event('input', {bubbles: true}));
            el.dispatchEvent(new Event('change', {bubbles: true}));
            return 'set';
            """
        }
        func click(_ pattern: String) -> String {
            """
            const re = new RegExp(\(pattern.debugDescription), 'i');
            const b = [...document.querySelectorAll('button, a')].find(b => b.offsetParent !== null && re.test(b.innerText.trim()));
            if (!b) return 'no button';
            b.click();
            return 'clicked ' + b.innerText.trim().slice(0, 30);
            """
        }
        func waitFor(_ selector: String, seconds: Int) async -> Bool {
            for _ in 0..<(seconds * 2) {
                if await evaluate("return document.querySelector(\(selector.debugDescription)) ? 'found' : 'no';", in: popup, timeout: 2) == "found" {
                    return true
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            return false
        }
        let emailField = "input[type=email], input[formcontrolname=email]"
        log("login start=\(await evaluate(state, in: popup))")
        if !(await waitFor(emailField, seconds: 3)) {
            log("login open-form=\(await evaluate(click("^log ?in$"), in: popup))")
        }
        guard await waitFor(emailField, seconds: 20) else {
            log("login no email field: \(await evaluate(state, in: popup))")
            return
        }
        log("login email=\(await evaluate(setValue(emailField, email), in: popup))")
        log("login continue=\(await evaluate(click("^continue$"), in: popup))")
        let passwordField = "input[type=password]"
        guard await waitFor(passwordField, seconds: 20) else {
            log("login no password field: \(await evaluate(state, in: popup))")
            return
        }
        log("login password-page=\(await evaluate(state, in: popup))")
        log("login password=\(await evaluate(setValue(passwordField, "not-the-real-password-1"), in: popup))")
        log("login submit=\(await evaluate(click("log in|master password|unlock"), in: popup))")
        for second in stride(from: 2, through: 40, by: 2) {
            try await Task.sleep(nanoseconds: 2_000_000_000)
            log("login +\(second)s alive=\(await evaluate("return 'yes';", in: popup, timeout: 3)) \(await evaluate(state, in: popup, timeout: 3))")
        }
    }

    /// Runs `script` in a page's main world, giving up after `timeout` seconds.
    private static func evaluate(_ script: String, in view: WKWebView, timeout: TimeInterval = 5) async -> String {
        await withCheckedContinuation { done in
            let once = ResumeOnce(done)
            view.callAsyncJavaScript(script, in: nil, in: .page) { result in
                switch result {
                case .success(let value): once.finish("\(value)")
                case .failure(let error): once.finish("error: \((error as NSError).userInfo["WKJavaScriptExceptionMessage"] ?? error.localizedDescription)")
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { once.finish("no answer after \(Int(timeout))s") }
        }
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

    @Test func runtimePermissionCannotOutliveItsRequestingExtension() async throws {
        guard #available(macOS 15.4, *) else { return }
        let host = Self.makeHost()
        let profile = UUID()
        let controller = try #require(host.controller(for: profile, dataStore: .default()))
        let probe = try Self.makePermissionProbe()
        defer { try? FileManager.default.removeItem(at: probe) }
        let old = try await host.load(probe, into: controller, identifier: "probe")
        host.prompter = { request in
            guard request.kind == .runtime else { return false }
            try? controller.unload(old)
            return true
        }
        let answer = await host.webExtensionController(controller, promptForPermissions: [.cookies], in: nil, for: old)
        #expect(answer.0.isEmpty)
        let record = try #require(host.decisions.record("probe", profileID: profile))
        #expect(record.permissions[WKWebExtension.Permission.cookies.rawValue] == nil)
        host.deactivate()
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
