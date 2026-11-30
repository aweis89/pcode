import AppKit
import Foundation
import WebKit

/// One browser tab in the Inspector's Browser pane: a `WKWebView` plus everything tied to the
/// page it shows (navigation state, console buffer, JS bridge calls, screenshot masking,
/// login-form detection, credential injection, popups).
///
/// Pane-wide concerns (the pause / human-handoff gate, the credential picker, which tab is
/// active) live on `PCodeInspectorBrowserStore`.
@MainActor
final class PCodeBrowserTab: NSObject, ObservableObject, Identifiable {
    private static let consoleHandlerName = "pcodeConsole"
    private static let maxConsoleEntries = 200
    private static let navigationTimeoutSeconds: Double = 25

    let id = UUID()
    /// Opaque browser profile this tab belongs to; `nil` means the built-in default. Fixed at creation.
    let profileID: UUID?
    let dataStore: WKWebsiteDataStore
    /// Where committed page visits are recorded (and address-bar suggestions come from).
    let history: PCodeBrowserHistory
    /// Supplies the address bar's search engine.
    let settings: PCodeBrowserSettingsStore

    @Published var currentURLString: String = ""
    @Published var addressBarText: String = ""
    @Published var pageTitle: String = ""
    @Published var isLoading: Bool = false
    @Published var canGoBack: Bool = false
    @Published var canGoForward: Bool = false
    /// True while an agent action runs on this tab (drives the sidebar dot).
    @Published private(set) var isAgentDriving: Bool = false
    @Published private(set) var consoleEntries: [PCodeBrowserConsoleEntry] = []
    @Published var pageHasLoginForm = false

    /// Set by `teardown()`. A closed tab refuses page work instead of rebuilding its WebView.
    private(set) var isClosed = false

    /// Called on every committed main-frame document (any picker or fill status is stale).
    var onDocumentCommitted: (() -> Void)?
    /// Whether to look for a login form after each load (only when a password manager exists).
    var detectsLoginForms: () -> Bool = { false }

    var errorCount: Int {
        consoleEntries.reduce(0) { count, entry in
            count + ((entry.level == "error" || entry.level == "network") ? 1 : 0)
        }
    }

    /// Sidebar title: the page title, else the host, else "New Tab".
    var displayTitle: String {
        if !pageTitle.isEmpty { return pageTitle }
        if !displayHost.isEmpty { return displayHost }
        return "New Tab"
    }

    var displayHost: String {
        URL(string: currentURLString)?.host ?? ""
    }

    private var _webView: WKWebView?
    private var messageProxy: ScriptMessageProxy?
    private var popupWindows: [NSWindow] = []
    private var popupCloseObservers: [ObjectIdentifier: NSObjectProtocol] = [:]
    private var activeNavigation: WKNavigation?
    private var navigationContinuation: CheckedContinuation<Result<Void, Error>, Never>?
    private var navigationTimeoutTask: Task<Void, Never>?
    private var activeAgentActions = 0
    private var screenshotMaskDepth = 0
    private var titleObservation: NSKeyValueObservation?
    /// The last committed http(s) page recorded in `history`, for titles that arrive later.
    private var recordedURL: URL?

    init(
        dataStore: WKWebsiteDataStore = .default(),
        profileID: UUID? = nil,
        history: PCodeBrowserHistory? = nil,
        settings: PCodeBrowserSettingsStore? = nil
    ) {
        self.dataStore = dataStore
        self.profileID = profileID
        self.history = history ?? .shared
        self.settings = settings ?? .shared
        super.init()
    }

    /// The profile history is kept under (`nil` is the built-in default).
    var historyProfileID: UUID { profileID ?? PCodeBrowserProfile.defaultID }

    /// Lazily constructed so sessions that never open the Browser tab pay zero WebKit startup cost.
    var webView: WKWebView {
        if let existing = _webView {
            return existing
        }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore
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
        // codes while stripping query strings, OAuth fragments, userinfo, and Bearer tokens.
        let consoleScript = WKUserScript(
            source: PCodeInspectorBrowserStore.consoleHookJS,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            in: .page
        )
        controller.addUserScript(consoleScript)

        // Private content-world bridge: page scripts cannot see or tamper with DOM refs or tainting.
        let bridgeScript = WKUserScript(
            source: PCodeInspectorBrowserStore.agentBridgeJS,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            in: PCodeInspectorBrowserStore.agentWorld
        )
        controller.addUserScript(bridgeScript)

        config.userContentController = controller

        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = true
        titleObservation = view.observe(\.title, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.titleDidChange() }
        }
        self._webView = view
        return view
    }

    /// Cancel a pending navigation, close popups, and drop WebKit handlers.
    func teardown() {
        resolveNavigation(.failure(BrowserError.cancelled))
        for (_, observer) in popupCloseObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        popupCloseObservers.removeAll()
        for window in popupWindows {
            window.close()
        }
        popupWindows.removeAll()
        titleObservation?.invalidate()
        titleObservation = nil
        if let view = _webView {
            view.stopLoading()
            view.navigationDelegate = nil
            view.uiDelegate = nil
            view.configuration.userContentController.removeScriptMessageHandler(forName: Self.consoleHandlerName)
            view.removeFromSuperview()
            _webView = nil
        }
        messageProxy = nil
        activeAgentActions = 0
        isAgentDriving = false
        screenshotMaskDepth = 0
        isClosed = true
        onDocumentCommitted = nil
    }

    // MARK: - User Chrome Controls

    /// Loads typed address-bar text (`addressBarText` unless given): a URL, or a search with
    /// the configured engine. Returns what it loaded, nil for blank input.
    @discardableResult
    func loadAddressBar(_ text: String? = nil) -> URL? {
        guard let url = settings.destination(for: text ?? addressBarText) else { return nil }
        open(url)
        return url
    }

    /// Loads a URL the user picked (an address-bar suggestion).
    func open(_ url: URL) {
        addressBarText = url.absoluteString
        _ = webView.load(URLRequest(url: url))
    }

    /// The address bar's dropdown for typed `text`: history matches in this tab's profile,
    /// then a search (or open) row.
    func addressSuggestions(for text: String) -> PCodeBrowserAddressSuggestions {
        PCodeBrowserAddressSuggestions(
            query: text,
            history: history.suggestions(
                for: text, profileID: historyProfileID, limit: PCodeBrowserAddressSuggestions.historyLimit),
            engine: settings.searchEngine
        )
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
            resolveNavigation(.failure(BrowserError.cancelled))
        } else {
            webView.reload()
        }
    }

    func clearConsole() {
        consoleEntries.removeAll()
    }

    // MARK: - Agent Actions

    /// Runs one page-level agent action on this tab. The pane gate and auth-wall pause are the
    /// store's job; this only marks the tab as agent-driven while the action runs.
    func performAgentAction(_ action: String, params: [String: Any]) async -> [String: Any] {
        guard !isClosed else { return Self.closedResult }
        activeAgentActions += 1
        isAgentDriving = true
        defer {
            activeAgentActions = max(0, activeAgentActions - 1)
            isAgentDriving = activeAgentActions > 0
        }

        switch action {
        case "navigate":
            guard let raw = params["url"] as? String, let url = PCodeInspectorBrowserStore.normalizeURL(raw) else {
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

    func navigate(to url: URL) async -> [String: Any] {
        let view = webView
        resolveNavigation(.failure(BrowserError.superseded))

        let outcome: Result<Void, Error> = await withCheckedContinuation { cont in
            self.navigationContinuation = cont
            let nav = view.load(URLRequest(url: url))
            self.activeNavigation = nav
            self.navigationTimeoutTask?.cancel()
            self.navigationTimeoutTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(nanoseconds: UInt64(Self.navigationTimeoutSeconds * 1_000_000_000))
                } catch {
                    return
                }
                guard let self, self.activeNavigation === nav else { return }
                self.resolveNavigation(.failure(BrowserError.timeout))
            }
        }

        syncNavigationState()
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
        // If the Browser tab was just opened by this RPC call, give SwiftUI a brief moment to lay out.
        for _ in 0..<6 where view.bounds.width <= 0 || view.bounds.height <= 0 {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        guard view.bounds.width > 0, view.bounds.height > 0 else {
            return ["ok": false, "error": "Browser view is not laid out yet."]
        }

        // Fail closed: never capture an unmasked screenshot if the masking bridge cannot run.
        let maskResult = await evalBridge(
            "window.__pcodeBrowser ? window.__pcodeBrowser.setSensitiveMask(true) : {ok: false, error: 'Browser bridge not ready.'}",
            arguments: [:]
        )
        guard (maskResult["ok"] as? Bool) == true else {
            return [
                "ok": false,
                "error": (maskResult["error"] as? String) ?? "Could not mask sensitive fields before screenshot.",
            ]
        }
        screenshotMaskDepth += 1

        let config = WKSnapshotConfiguration()
        config.afterScreenUpdates = true

        let output: [String: Any]
        do {
            let image = try await view.takeSnapshot(configuration: config)
            if let tiff = image.tiffRepresentation,
               let bitmap = NSBitmapImageRep(data: tiff),
               let png = bitmap.representation(using: .png, properties: [:])
            {
                output = [
                    "ok": true,
                    "url": currentURLString,
                    "title": pageTitle,
                    "png_base64": png.base64EncodedString(),
                ]
            } else {
                output = ["ok": false, "error": "Could not encode screenshot PNG."]
            }
        } catch {
            output = ["ok": false, "error": "Screenshot failed: \(error.localizedDescription)"]
        }

        screenshotMaskDepth = max(0, screenshotMaskDepth - 1)
        if screenshotMaskDepth == 0 {
            _ = await evalBridge(
                "window.__pcodeBrowser ? window.__pcodeBrowser.setSensitiveMask(false) : {ok: true}",
                arguments: [:]
            )
        }
        return output
    }

    // MARK: - Login Forms

    /// Which sign-in fields the page currently shows. Booleans only; never field values.
    struct LoginFormShape: Equatable {
        /// `location.origin` / `location.href` as the loaded document reports them. Unlike
        /// `webView.url`, these don't jump ahead to a navigation that has only started.
        var origin: String = ""
        var href: String = ""
        var username = false
        var password = false
        var otp = false

        var isAuthWall: Bool { password || otp }
        var hasFillableFields: Bool { username || password || otp }

        /// The document's own URL, when it is a real http(s) page.
        var pageURL: URL? {
            guard origin != "null", !origin.isEmpty, let url = URL(string: href),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? "")
            else { return nil }
            return url
        }
    }

    func describeLoginForm() async -> LoginFormShape {
        let raw = await evalBridge(
            "window.__pcodeBrowser ? window.__pcodeBrowser.describeLoginForm() : {ok: false}",
            arguments: [:]
        )
        guard (raw["ok"] as? Bool) == true else { return LoginFormShape() }
        return LoginFormShape(
            origin: (raw["origin"] as? String) ?? "",
            href: (raw["href"] as? String) ?? "",
            username: (raw["username"] as? Bool) ?? false,
            password: (raw["password"] as? Bool) ?? false,
            otp: (raw["otp"] as? Bool) ?? false
        )
    }

    /// Wait for a click-triggered navigation or SPA render to settle before looking for a form.
    func waitForPageToSettle() async {
        try? await Task.sleep(nanoseconds: 300_000_000)
        for _ in 0..<50 where !isClosed && webView.isLoading {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Injects a credential into the loaded page. The bridge refuses unless `location.origin`
    /// still equals `origin`. Secrets go straight into the call and are never stored.
    func injectCredentials(origin: String, secret: PCodeCredentialSecret) async -> [String: Any] {
        await evalBridge(
            "window.__pcodeBrowser ? window.__pcodeBrowser.fillCredentials(origin, username, password, totp) : {ok: false, error: 'Browser bridge not ready.'}",
            arguments: [
                "origin": origin,
                "username": secret.username,
                "password": secret.password,
                "totp": secret.totp,
            ]
        )
    }

    private func refreshLoginFormState() async {
        pageHasLoginForm = await describeLoginForm().hasFillableFields
    }

    private static let closedResult: [String: Any] = ["ok": false, "error": "The browser tab was closed."]

    func evalBridge(_ body: String, arguments: [String: Any]) async -> [String: Any] {
        guard !isClosed else { return Self.closedResult }
        let view = webView
        do {
            let raw = try await view.callAsyncJavaScript(
                "return (\(body));",
                arguments: arguments,
                in: nil,
                contentWorld: PCodeInspectorBrowserStore.agentWorld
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

    /// Records a committed main-frame document in history. Its title usually arrives later
    /// (`titleDidChange`), so a revisit keeps the stored title until then.
    private func recordCommittedPage() {
        guard let url = _webView?.url, PCodeBrowserHistory.key(for: url) != nil else {
            recordedURL = nil
            return
        }
        recordedURL = url
        history.record(url: url, title: nil, profileID: historyProfileID)
    }

    private func titleDidChange() {
        guard let webView = _webView else { return }
        pageTitle = webView.title ?? ""
        updateRecordedTitle()
    }

    private func updateRecordedTitle() {
        guard let url = recordedURL, !pageTitle.isEmpty else { return }
        history.updateTitle(pageTitle, for: url, profileID: historyProfileID)
    }

    func syncNavigationState() {
        guard let webView = _webView else { return }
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

    private func resolveNavigation(_ result: Result<Void, Error>, matching navigation: WKNavigation? = nil) {
        if let navigation, let active = activeNavigation, navigation !== active {
            return
        }
        activeNavigation = nil
        navigationTimeoutTask?.cancel()
        navigationTimeoutTask = nil
        if let cont = navigationContinuation {
            navigationContinuation = nil
            cont.resume(returning: result)
        }
    }

    enum BrowserError: LocalizedError {
        case timeout
        case cancelled
        case superseded
        case contentProcessTerminated

        var errorDescription: String? {
            switch self {
            case .timeout: return "Page load timed out."
            case .cancelled: return "Navigation cancelled."
            case .superseded: return "Navigation superseded by a newer request."
            case .contentProcessTerminated: return "Browser WebContent process terminated."
            }
        }
    }

    /// Breaks the retain cycle between `WKUserContentController` and the tab.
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

extension PCodeBrowserTab: WKNavigationDelegate {
    nonisolated func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        Task { @MainActor in
            self.syncNavigationState()
        }
    }

    nonisolated func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        Task { @MainActor in
            self.syncNavigationState()
            self.recordCommittedPage()
            // A new document: any picker or fill status belongs to the old page.
            self.pageHasLoginForm = false
            self.onDocumentCommitted?()
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            self.syncNavigationState()
            // The title may match the previous page's, in which case it never changed.
            self.updateRecordedTitle()
            self.resolveNavigation(.success(()), matching: navigation)
            if self.detectsLoginForms() {
                await self.refreshLoginFormState()
            }
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in
            self.syncNavigationState()
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                return
            }
            self.resolveNavigation(.failure(error), matching: navigation)
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in
            self.syncNavigationState()
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                return
            }
            self.resolveNavigation(.failure(error), matching: navigation)
        }
    }

    nonisolated func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Task { @MainActor in
            self.resolveNavigation(.failure(BrowserError.contentProcessTerminated))
        }
    }
}

// MARK: - WKUIDelegate (OAuth / target="_blank" popups)

extension PCodeBrowserTab: WKUIDelegate {
    nonisolated func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        MainActor.assumeIsolated {
            // Simple <a target="_blank" href="https://..."> link clicks without window features
            // stay in-pane; script-opened popups (OAuth / window.open) get a child window sharing
            // the same WKWebViewConfiguration and WKWebsiteDataStore.
            if navigationAction.navigationType == .linkActivated,
               navigationAction.targetFrame == nil,
               windowFeatures.width == nil,
               windowFeatures.height == nil,
               let url = navigationAction.request.url,
               let scheme = url.scheme?.lowercased(),
               (scheme == "http" || scheme == "https")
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

            let key = ObjectIdentifier(window)
            let observer = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { [weak self, weak window] _ in
                Task { @MainActor [weak self, weak window] in
                    guard let self, let window else { return }
                    self.removePopupWindow(window)
                }
            }
            self.popupCloseObservers[key] = observer
            return popupWebView
        }
    }

    nonisolated func webViewDidClose(_ webView: WKWebView) {
        Task { @MainActor in
            if let window = self.popupWindows.first(where: { $0.contentView === webView }) {
                self.removePopupWindow(window)
                window.close()
            }
        }
    }

    private func removePopupWindow(_ window: NSWindow) {
        let key = ObjectIdentifier(window)
        if let observer = popupCloseObservers.removeValue(forKey: key) {
            NotificationCenter.default.removeObserver(observer)
        }
        popupWindows.removeAll(where: { $0 === window })
    }
}
