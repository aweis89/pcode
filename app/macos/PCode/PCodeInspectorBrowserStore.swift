import AppKit
import Foundation
import WebKit

/// One captured console log, JS error, or failed network request from the side-pane browser.
struct PCodeBrowserConsoleEntry: Identifiable, Equatable, Sendable {
    let id = UUID()
    let timestamp: Date
    let level: String
    let message: String
}

/// Per-pane embedded `WKWebView` controller and agent RPC bridge for the Inspector Browser tab.
///
/// Kept alive on `PCodeSessionPane` so switching between inspector tabs (`Changes`, `Files`,
/// `Browser`, ...) never reloads the page or drops in-flight OAuth/login state.
@MainActor
final class PCodeInspectorBrowserStore: NSObject, ObservableObject {
    static let agentWorld = WKContentWorld.world(name: "pcode.agent.browser")
    private static let consoleHandlerName = "pcodeConsole"
    private static let maxConsoleEntries = 200
    private static let navigationTimeoutSeconds: Double = 25

    @Published var currentURLString: String = ""
    @Published var addressBarText: String = ""
    @Published var pageTitle: String = ""
    @Published var isLoading: Bool = false
    @Published var canGoBack: Bool = false
    @Published var canGoForward: Bool = false
    @Published var isAgentDriving: Bool = false
    @Published var isWaitingForHuman: Bool = false
    @Published var isPausedByUser: Bool = false
    @Published var humanHandoffReason: String?
    @Published private(set) var consoleEntries: [PCodeBrowserConsoleEntry] = []

    var errorCount: Int {
        consoleEntries.reduce(0) { count, entry in
            count + ((entry.level == "error" || entry.level == "network") ? 1 : 0)
        }
    }

    private var _webView: WKWebView?
    private var messageProxy: ScriptMessageProxy?
    private var popupWindows: [NSWindow] = []
    private var navigationContinuation: CheckedContinuation<Result<Void, Error>, Never>?
    private var navigationTimeoutTask: Task<Void, Never>?
    private var humanContinuation: CheckedContinuation<String, Never>?
    private var pauseWaiters: [CheckedContinuation<Bool, Never>] = []

    /// Lazily constructed so sessions that never open the Browser tab pay zero WebKit startup cost.
    var webView: WKWebView {
        if let existing = _webView {
            return existing
        }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.preferences.javaScriptCanOpenWindowsAutomatically = true

        let controller = WKUserContentController()
        let proxy = ScriptMessageProxy { [weak self] body in
            Task { @MainActor [weak self] in
                self?.handleConsoleMessage(body)
            }
        }
        self.messageProxy = proxy
        controller.add(proxy, name: Self.consoleHandlerName)

        // Page-world hook: captures console output, uncaught errors, and failed fetch/XHR status
        // codes without touching cookies, storage, or Authorization headers.
        let consoleScript = WKUserScript(
            source: Self.consoleHookJS,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            in: .page
        )
        controller.addUserScript(consoleScript)

        // Private content-world bridge: page scripts cannot see or tamper with DOM refs or tainting.
        let bridgeScript = WKUserScript(
            source: Self.agentBridgeJS,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            in: Self.agentWorld
        )
        controller.addUserScript(bridgeScript)

        config.userContentController = controller

        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = true
        self._webView = view
        return view
    }

    deinit {
        // Weak proxy avoids retain cycles; cleanup continuations if deallocated directly.
        if let webView = _webView {
            webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.consoleHandlerName)
        }
    }

    /// Tear down pending continuations and popups when the owning pane closes.
    func teardown() {
        resolveNavigation(.failure(BrowserError.cancelled))
        if let cont = humanContinuation {
            humanContinuation = nil
            cont.resume(returning: "cancelled")
        }
        let waiters = pauseWaiters
        pauseWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(returning: false)
        }
        for window in popupWindows {
            window.close()
        }
        popupWindows.removeAll()
        isWaitingForHuman = false
        isPausedByUser = false
        isAgentDriving = false
        humanHandoffReason = nil
    }

    // MARK: - User Chrome Controls

    func loadAddressBar() {
        guard let url = Self.normalizeURL(addressBarText) else { return }
        _ = webView.load(URLRequest(url: url))
    }

    func goBack() {
        webView.goBack()
    }

    func goForward() {
        webView.goForward()
    }

    func reloadOrStop() {
        if isLoading {
            webView.stopLoading()
        } else {
            webView.reload()
        }
    }

    func clearConsole() {
        consoleEntries.removeAll()
    }

    func takeControl() {
        isPausedByUser = true
        if humanHandoffReason == nil {
            humanHandoffReason = "Paused by you. Interact with the page, then click Resume Agent."
        }
        setHumanTaintingActive(true)
    }

    func resumeAgent() {
        setHumanTaintingActive(false)
        isWaitingForHuman = false
        isPausedByUser = false
        humanHandoffReason = nil
        if let cont = humanContinuation {
            humanContinuation = nil
            cont.resume(returning: "resumed")
        }
        let waiters = pauseWaiters
        pauseWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(returning: true)
        }
    }

    func cancelHumanHandoff() {
        setHumanTaintingActive(false)
        isWaitingForHuman = false
        isPausedByUser = false
        humanHandoffReason = nil
        if let cont = humanContinuation {
            humanContinuation = nil
            cont.resume(returning: "cancelled")
        }
        let waiters = pauseWaiters
        pauseWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(returning: false)
        }
    }

    // MARK: - Agent RPC Bridge

    func performRPCAction(_ action: String, params: [String: Any]) async -> [String: Any] {
        if action == "open" {
            _ = webView
            return [
                "ok": true,
                "url": currentURLString,
                "title": pageTitle,
            ]
        }

        // If the user clicked Take Control, hold incoming agent actions until they click Resume.
        if action != "request_human" && isPausedByUser {
            let resumed = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                pauseWaiters.append(cont)
            }
            if !resumed {
                return ["ok": false, "error": "Cancelled by user while browser was paused."]
            }
        }

        if action == "request_human" {
            let reason = (params["reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return await requestHumanHandoff(reason: reason?.isEmpty == false ? reason! : "Manual action needed in the browser.")
        }

        isAgentDriving = true
        defer { isAgentDriving = false }

        switch action {
        case "navigate":
            guard let raw = params["url"] as? String, let url = Self.normalizeURL(raw) else {
                return ["ok": false, "error": "Invalid URL."]
            }
            return await navigate(to: url)

        case "snapshot":
            return await takeDOMSnapshot()

        case "screenshot":
            return await takeScreenshot()

        case "click":
            guard let ref = params["ref"] as? String, !ref.isEmpty else {
                return ["ok": false, "error": "Missing element ref."]
            }
            return await evalBridge(
                "window.__pcodeBrowser ? window.__pcodeBrowser.click(ref) : {ok: false, error: 'Browser bridge not ready.'}",
                arguments: ["ref": ref]
            )

        case "type":
            guard let ref = params["ref"] as? String, !ref.isEmpty else {
                return ["ok": false, "error": "Missing element ref."]
            }
            let text = (params["text"] as? String) ?? ""
            let submit = (params["submit"] as? Bool) ?? false
            return await evalBridge(
                "window.__pcodeBrowser ? window.__pcodeBrowser.type(ref, text, submit) : {ok: false, error: 'Browser bridge not ready.'}",
                arguments: ["ref": ref, "text": text, "submit": submit]
            )

        case "scroll":
            let direction = (params["direction"] as? String) ?? "down"
            let amount = (params["amount"] as? Int) ?? 500
            return await evalBridge(
                "window.__pcodeBrowser ? window.__pcodeBrowser.scroll(direction, amount) : {ok: false, error: 'Browser bridge not ready.'}",
                arguments: ["direction": direction, "amount": amount]
            )

        case "console_logs":
            let clear = (params["clear"] as? Bool) ?? false
            let payload: [[String: Any]] = consoleEntries.map { entry in
                ["level": entry.level, "message": entry.message]
            }
            if clear {
                consoleEntries.removeAll()
            }
            return ["ok": true, "entries": payload]

        default:
            return ["ok": false, "error": "Unknown browser action: \(action)"]
        }
    }

    // MARK: - Actions

    private func navigate(to url: URL) async -> [String: Any] {
        let view = webView
        resolveNavigation(.failure(BrowserError.superseded))

        let outcome: Result<Void, Error> = await withCheckedContinuation { cont in
            self.navigationContinuation = cont
            self.navigationTimeoutTask?.cancel()
            self.navigationTimeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(Self.navigationTimeoutSeconds * 1_000_000_000))
                self?.resolveNavigation(.failure(BrowserError.timeout))
            }
            view.load(URLRequest(url: url))
        }

        syncNavigationState(from: view)
        switch outcome {
        case .success:
            let authCheck = await evalBridge(
                "window.__pcodeBrowser ? window.__pcodeBrowser.hasPasswordField() : {ok: true, has_password_field: false}",
                arguments: [:]
            )
            return [
                "ok": true,
                "url": currentURLString,
                "title": pageTitle,
                "has_password_field": (authCheck["has_password_field"] as? Bool) ?? false,
            ]
        case .failure(let error):
            return ["ok": false, "error": error.localizedDescription]
        }
    }

    private func takeDOMSnapshot() async -> [String: Any] {
        var result = await evalBridge(
            "window.__pcodeBrowser ? window.__pcodeBrowser.snapshot() : {ok: false, error: 'Browser bridge not ready.'}",
            arguments: [:]
        )
        if result["url"] == nil {
            result["url"] = currentURLString
        }
        if result["title"] == nil {
            result["title"] = pageTitle
        }
        return result
    }

    private func takeScreenshot() async -> [String: Any] {
        let view = webView
        guard view.bounds.width > 0, view.bounds.height > 0 else {
            return ["ok": false, "error": "Browser view is not laid out yet."]
        }

        // Mask sensitive/tainted inputs before snapshot so passwords or OTPs never reach a vision model.
        _ = await evalBridge(
            "window.__pcodeBrowser ? window.__pcodeBrowser.setSensitiveMask(true) : {ok: true}",
            arguments: [:]
        )
        defer {
            Task { @MainActor [weak self] in
                _ = await self?.evalBridge(
                    "window.__pcodeBrowser ? window.__pcodeBrowser.setSensitiveMask(false) : {ok: true}",
                    arguments: [:]
                )
            }
        }

        let config = WKSnapshotConfiguration()
        config.afterScreenUpdates = true

        do {
            let image = try await view.takeSnapshot(configuration: config)
            guard let tiff = image.tiffRepresentation,
                  let bitmap = NSBitmapImageRep(data: tiff),
                  let png = bitmap.representation(using: .png, properties: [:])
            else {
                return ["ok": false, "error": "Could not encode screenshot PNG."]
            }
            return [
                "ok": true,
                "url": currentURLString,
                "title": pageTitle,
                "png_base64": png.base64EncodedString(),
            ]
        } catch {
            return ["ok": false, "error": "Screenshot failed: \(error.localizedDescription)"]
        }
    }

    private func requestHumanHandoff(reason: String) async -> [String: Any] {
        _ = webView
        if let existing = humanContinuation {
            humanContinuation = nil
            existing.resume(returning: "superseded")
        }
        isWaitingForHuman = true
        humanHandoffReason = reason
        setHumanTaintingActive(true)

        let status = await withCheckedContinuation { (cont: CheckedContinuation<String, Never>) in
            self.humanContinuation = cont
        }
        syncNavigationState(from: webView)
        return [
            "ok": status == "resumed",
            "status": status,
            "url": currentURLString,
            "title": pageTitle,
            "error": status == "resumed" ? NSNull() : "Human handoff \(status).",
        ]
    }

    private func setHumanTaintingActive(_ active: Bool) {
        guard _webView != nil else { return }
        Task { @MainActor [weak self] in
            _ = await self?.evalBridge(
                "window.__pcodeBrowser ? window.__pcodeBrowser.setHumanActive(active) : {ok: true}",
                arguments: ["active": active]
            )
        }
    }

    private func evalBridge(_ body: String, arguments: [String: Any]) async -> [String: Any] {
        let view = webView
        do {
            let raw = try await view.callAsyncJavaScript(
                "return (\(body));",
                arguments: arguments,
                in: nil,
                contentWorld: Self.agentWorld
            )
            if let dict = raw as? [String: Any] {
                return dict
            }
            return ["ok": true, "value": raw ?? NSNull()]
        } catch {
            return ["ok": false, "error": "Browser script error: \(error.localizedDescription)"]
        }
    }

    // MARK: - Helpers

    private func handleConsoleMessage(_ body: Any) {
        guard let dict = body as? [String: Any],
              let message = dict["message"] as? String
        else { return }
        let level = (dict["level"] as? String) ?? "log"
        let trimmed = message.count > 1_000 ? String(message.prefix(1_000)) + "…" : message
        consoleEntries.append(PCodeBrowserConsoleEntry(timestamp: Date(), level: level, message: trimmed))
        if consoleEntries.count > Self.maxConsoleEntries {
            consoleEntries.removeFirst(consoleEntries.count - Self.maxConsoleEntries)
        }
    }

    private func syncNavigationState(from webView: WKWebView) {
        let url = webView.url?.absoluteString ?? ""
        if currentURLString != url {
            currentURLString = url
            addressBarText = url
        }
        pageTitle = webView.title ?? ""
        isLoading = webView.isLoading
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
    }

    private func resolveNavigation(_ result: Result<Void, Error>) {
        navigationTimeoutTask?.cancel()
        navigationTimeoutTask = nil
        if let cont = navigationContinuation {
            navigationContinuation = nil
            cont.resume(returning: result)
        }
    }

    /// Normalize user- or agent-supplied URLs:
    /// - `localhost:3000` / `127.0.0.1:8080` -> `http://...`
    /// - bare hostnames (`example.com/path`) -> `https://...`
    /// - explicit `http://`, `https://`, `about:` preserved.
    static func normalizeURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") || trimmed.hasPrefix("about:") {
            return URL(string: trimmed)
        }
        let lower = trimmed.lowercased()
        let isLocal = lower == "localhost"
            || lower.hasPrefix("localhost:")
            || lower.hasPrefix("localhost/")
            || lower.hasPrefix("127.0.0.1")
            || lower.hasPrefix("[::1]")
        let scheme = isLocal ? "http://" : "https://"
        return URL(string: scheme + trimmed)
    }

    enum BrowserError: LocalizedError {
        case timeout
        case cancelled
        case superseded

        var errorDescription: String? {
            switch self {
            case .timeout: return "Page load timed out."
            case .cancelled: return "Browser closed."
            case .superseded: return "Navigation superseded by a newer request."
            }
        }
    }

    /// Breaks the retain cycle between `WKUserContentController` and `PCodeInspectorBrowserStore`.
    private final class ScriptMessageProxy: NSObject, WKScriptMessageHandler {
        private let onMessage: (Any) -> Void

        init(onMessage: @escaping (Any) -> Void) {
            self.onMessage = onMessage
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            onMessage(message.body)
        }
    }
}

// MARK: - WKNavigationDelegate

extension PCodeInspectorBrowserStore: WKNavigationDelegate {
    nonisolated func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        Task { @MainActor in
            self.syncNavigationState(from: webView)
        }
    }

    nonisolated func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        Task { @MainActor in
            self.syncNavigationState(from: webView)
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            self.syncNavigationState(from: webView)
            self.resolveNavigation(.success(()))
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in
            self.syncNavigationState(from: webView)
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                return
            }
            self.resolveNavigation(.failure(error))
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in
            self.syncNavigationState(from: webView)
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                return
            }
            self.resolveNavigation(.failure(error))
        }
    }
}

// MARK: - WKUIDelegate (OAuth / target="_blank" popups)

extension PCodeInspectorBrowserStore: WKUIDelegate {
    nonisolated func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        MainActor.assumeIsolated {
            // Simple target="_blank" links without window features stay in-pane; OAuth popups
            // (or explicit window.open calls) open a child window sharing the same data store.
            if navigationAction.targetFrame == nil && windowFeatures.width == nil && windowFeatures.height == nil,
               let url = navigationAction.request.url
            {
                webView.load(URLRequest(url: url))
                return nil
            }
            let width = windowFeatures.width?.doubleValue ?? 540
            let height = windowFeatures.height?.doubleValue ?? 680
            let popupWebView = WKWebView(
                frame: NSRect(x: 0, y: 0, width: width, height: height),
                configuration: configuration
            )
            popupWebView.uiDelegate = self
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = "Browser Popup"
            window.contentView = popupWebView
            window.isReleasedWhenClosed = false
            window.center()
            window.makeKeyAndOrderFront(nil)
            self.popupWindows.append(window)
            return popupWebView
        }
    }

    nonisolated func webViewDidClose(_ webView: WKWebView) {
        Task { @MainActor in
            if let idx = self.popupWindows.firstIndex(where: { $0.contentView === webView }) {
                let window = self.popupWindows.remove(at: idx)
                window.close()
            }
        }
    }
}

// MARK: - Injected JavaScript

extension PCodeInspectorBrowserStore {
    /// Page-world console and failed-request capture. Never reads cookies, storage, or auth headers.
    static let consoleHookJS = #"""
    (function() {
      if (window.__pcodeConsoleHooked) return;
      window.__pcodeConsoleHooked = true;
      function emit(level, message) {
        try {
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.pcodeConsole) {
            window.webkit.messageHandlers.pcodeConsole.postMessage({
              level: String(level || 'log'),
              message: String(message || '')
            });
          }
        } catch (_) {}
      }
      function fmt(args) {
        return Array.prototype.slice.call(args).map(function(a) {
          if (typeof a === 'string') return a;
          if (a instanceof Error) return a.stack || a.message || String(a);
          try { return JSON.stringify(a); } catch (_) { return String(a); }
        }).join(' ');
      }
      ['log', 'info', 'warn', 'error'].forEach(function(level) {
        var orig = console[level];
        console[level] = function() {
          emit(level, fmt(arguments));
          if (orig) return orig.apply(console, arguments);
        };
      });
      window.addEventListener('error', function(e) {
        emit('error', (e.message || 'Script error') + (e.filename ? ' (' + e.filename + ':' + e.lineno + ')' : ''));
      });
      window.addEventListener('unhandledrejection', function(e) {
        var reason = e.reason;
        emit('error', 'Unhandled rejection: ' + (reason && reason.message ? reason.message : String(reason)));
      });
      if (typeof window.fetch === 'function') {
        var origFetch = window.fetch;
        window.fetch = function(input, init) {
          var url = typeof input === 'string' ? input : (input && input.url ? input.url : '');
          var cleanUrl = url.split('?')[0];
          return origFetch.apply(this, arguments).then(function(resp) {
            if (resp && resp.status >= 400) {
              emit('network', 'fetch ' + resp.status + ' ' + cleanUrl);
            }
            return resp;
          }, function(err) {
            emit('network', 'fetch failed ' + cleanUrl + ': ' + (err && err.message ? err.message : String(err)));
            throw err;
          });
        };
      }
      if (typeof XMLHttpRequest !== 'undefined') {
        var origOpen = XMLHttpRequest.prototype.open;
        var origSend = XMLHttpRequest.prototype.send;
        XMLHttpRequest.prototype.open = function(method, url) {
          this.__pcodeUrl = String(url || '').split('?')[0];
          return origOpen.apply(this, arguments);
        };
        XMLHttpRequest.prototype.send = function() {
          var xhr = this;
          xhr.addEventListener('loadend', function() {
            if (xhr.status === 0 || xhr.status >= 400) {
              emit('network', 'xhr ' + xhr.status + ' ' + (xhr.__pcodeUrl || ''));
            }
          });
          return origSend.apply(this, arguments);
        };
      }
    })();
    """#

    /// Private-world agent bridge: ref-based snapshots, click/type/scroll, and zero-knowledge field tainting.
    static let agentBridgeJS = #"""
    (function() {
      if (window.__pcodeBrowser) return;
      var refs = new Map();
      var tainted = new WeakSet();
      var humanActive = false;
      var savedMasks = [];
      var sensitiveRe = /(passw|otp|totp|2fa|mfa|pin|cvv|cvc|card.?num|secret|token)/i;

      function isSensitive(el) {
        if (!el || el.nodeType !== 1) return false;
        if (tainted.has(el)) return true;
        var tag = (el.tagName || '').toLowerCase();
        if (tag !== 'input' && tag !== 'textarea') return false;
        var type = (el.getAttribute('type') || '').toLowerCase();
        if (type === 'password') return true;
        var ac = (el.getAttribute('autocomplete') || '').toLowerCase();
        if (ac.indexOf('password') !== -1 || ac.indexOf('one-time-code') !== -1 || ac.indexOf('cc-') !== -1) {
          return true;
        }
        var nameId = (el.getAttribute('name') || '') + ' ' + (el.getAttribute('id') || '');
        if (sensitiveRe.test(nameId)) return true;
        return false;
      }

      document.addEventListener('input', function(e) {
        if (humanActive && e.target && e.target.nodeType === 1) {
          tainted.add(e.target);
        }
      }, true);

      function isVisible(el) {
        if (!el || !el.getBoundingClientRect) return false;
        var style = window.getComputedStyle(el);
        if (!style || style.display === 'none' || style.visibility === 'hidden' || style.opacity === '0') {
          return false;
        }
        var r = el.getBoundingClientRect();
        return r.width > 0 && r.height > 0;
      }

      function labelFor(el) {
        var aria = el.getAttribute('aria-label');
        if (aria) return aria.trim();
        if (el.id) {
          var lbl = document.querySelector('label[for="' + CSS.escape(el.id) + '"]');
          if (lbl && lbl.innerText) return lbl.innerText.trim();
        }
        var placeholder = el.getAttribute('placeholder');
        if (placeholder) return placeholder.trim();
        var text = (el.innerText || el.textContent || '').replace(/\s+/g, ' ').trim();
        return text.slice(0, 80);
      }

      function resolveRef(raw) {
        var key = String(raw || '').trim();
        if (!key.startsWith('@')) key = '@' + key;
        return refs.get(key) || null;
      }

      function setNativeValue(el, value) {
        var proto = el.tagName === 'TEXTAREA'
          ? window.HTMLTextAreaElement.prototype
          : window.HTMLInputElement.prototype;
        var desc = Object.getOwnPropertyDescriptor(proto, 'value');
        if (desc && desc.set) {
          desc.set.call(el, value);
        } else {
          el.value = value;
        }
        el.dispatchEvent(new Event('input', { bubbles: true }));
        el.dispatchEvent(new Event('change', { bubbles: true }));
      }

      window.__pcodeBrowser = {
        setHumanActive: function(active) {
          humanActive = !!active;
          return { ok: true };
        },
        hasPasswordField: function() {
          var inputs = document.querySelectorAll('input[type="password"], input[autocomplete*="password"], input[autocomplete*="one-time-code"]');
          for (var i = 0; i < inputs.length; i++) {
            if (isVisible(inputs[i])) return { ok: true, has_password_field: true };
          }
          return { ok: true, has_password_field: false };
        },
        setSensitiveMask: function(mask) {
          if (mask) {
            savedMasks = [];
            var all = document.querySelectorAll('input, textarea');
            for (var i = 0; i < all.length; i++) {
              var el = all[i];
              if (isSensitive(el) && isVisible(el)) {
                savedMasks.push({
                  el: el,
                  filter: el.style.filter,
                  color: el.style.color,
                  textShadow: el.style.textShadow
                });
                el.style.filter = 'blur(8px)';
                el.style.color = 'transparent';
                el.style.textShadow = 'none';
              }
            }
          } else {
            for (var j = 0; j < savedMasks.length; j++) {
              var item = savedMasks[j];
              item.el.style.filter = item.filter;
              item.el.style.color = item.color;
              item.el.style.textShadow = item.textShadow;
            }
            savedMasks = [];
          }
          return { ok: true };
        },
        snapshot: function() {
          refs.clear();
          var selector = 'a[href], button, input, textarea, select, [role="button"], [role="link"], [role="textbox"], [role="checkbox"], [role="tab"], [contenteditable="true"]';
          var nodes = document.querySelectorAll(selector);
          var lines = [];
          var idx = 1;
          for (var i = 0; i < nodes.length && idx <= 120; i++) {
            var el = nodes[i];
            if (!isVisible(el)) continue;
            var ref = '@e' + idx++;
            refs.set(ref, el);
            var tag = el.tagName.toLowerCase();
            var role = el.getAttribute('role') || (tag === 'input' ? 'input:' + (el.type || 'text') : tag);
            var lbl = labelFor(el);
            var valPart = '';
            if (tag === 'input' || tag === 'textarea' || tag === 'select') {
              if (isSensitive(el)) {
                valPart = ' value=[REDACTED]';
              } else if (el.type === 'checkbox' || el.type === 'radio') {
                valPart = el.checked ? ' checked' : ' unchecked';
              } else if (el.value) {
                valPart = ' value=' + JSON.stringify(String(el.value).slice(0, 60));
              }
            }
            lines.push(ref + ' [' + role + '] ' + (lbl ? JSON.stringify(lbl) : '""') + valPart);
          }
          var bodyText = (document.body && document.body.innerText ? document.body.innerText : '')
            .replace(/\n{3,}/g, '\n\n')
            .trim()
            .slice(0, 4000);
          return {
            ok: true,
            url: window.location.href,
            title: document.title || '',
            elements: lines.join('\n'),
            text: bodyText
          };
        },
        click: function(ref) {
          var el = resolveRef(ref);
          if (!el) return { ok: false, error: 'Unknown ref ' + ref + '. Run browser_snapshot first.' };
          el.scrollIntoView({ block: 'center', inline: 'center' });
          el.focus();
          el.click();
          return { ok: true, message: 'Clicked ' + ref + ' (' + el.tagName.toLowerCase() + ').' };
        },
        type: function(ref, text, submit) {
          var el = resolveRef(ref);
          if (!el) return { ok: false, error: 'Unknown ref ' + ref + '. Run browser_snapshot first.' };
          if (isSensitive(el)) {
            return {
              ok: false,
              error: 'Refused to type into a password or sensitive field (' + ref + '). Call browser_request_human so the user can fill it safely.'
            };
          }
          el.scrollIntoView({ block: 'center', inline: 'center' });
          el.focus();
          if (el.isContentEditable) {
            el.textContent = String(text);
            el.dispatchEvent(new Event('input', { bubbles: true }));
          } else {
            setNativeValue(el, String(text));
          }
          if (submit) {
            el.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', bubbles: true }));
            el.dispatchEvent(new KeyboardEvent('keyup', { key: 'Enter', code: 'Enter', bubbles: true }));
            if (el.form) {
              if (typeof el.form.requestSubmit === 'function') {
                el.form.requestSubmit();
              } else {
                el.form.submit();
              }
            }
          }
          return { ok: true, message: 'Typed into ' + ref + (submit ? ' and submitted.' : '.') };
        },
        scroll: function(direction, amount) {
          var dir = String(direction || 'down').toLowerCase();
          var px = Number(amount) || 500;
          if (dir === 'top') {
            window.scrollTo({ top: 0, behavior: 'instant' });
          } else if (dir === 'bottom') {
            window.scrollTo({ top: document.documentElement.scrollHeight, behavior: 'instant' });
          } else if (dir === 'up') {
            window.scrollBy({ top: -px, behavior: 'instant' });
          } else {
            window.scrollBy({ top: px, behavior: 'instant' });
          }
          return { ok: true, message: 'Scrolled ' + dir + ' (y=' + Math.round(window.scrollY) + ').' };
        }
      };
    })();
    """#
}
