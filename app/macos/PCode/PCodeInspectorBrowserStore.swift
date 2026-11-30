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

    // Password-manager fill state. Only item titles and usernames are published; secrets stay in
    // local variables on their way into the page.
    @Published var credentialChoices: [PCodeCredentialItem] = []
    @Published private(set) var isFetchingCredentials = false
    @Published private(set) var fillStatus: String?
    @Published private(set) var pageHasLoginForm = false

    /// Installed password-manager CLIs. Resolved once, on first use.
    private(set) lazy var credentialProviders: [PCodeCredentialProviderKind] = PCodeCredentialService.availableProviders()
    private var pendingFill: (url: URL, origin: String)?
    private var lastFilledItemByHost: [String: PCodeCredentialItem] = [:]
    /// Pages (origin + path) already handed to the user for sign-in, so the agent isn't paused twice.
    private var authWallHandledPages: Set<String> = []

    var errorCount: Int {
        consoleEntries.reduce(0) { count, entry in
            count + ((entry.level == "error" || entry.level == "network") ? 1 : 0)
        }
    }

    private var _webView: WKWebView?
    private var messageProxy: ScriptMessageProxy?
    private var popupWindows: [NSWindow] = []
    private var popupCloseObservers: [ObjectIdentifier: NSObjectProtocol] = [:]
    private var activeNavigation: WKNavigation?
    private var navigationContinuation: CheckedContinuation<Result<Void, Error>, Never>?
    private var navigationTimeoutTask: Task<Void, Never>?
    private var humanContinuation: CheckedContinuation<String, Never>?
    private var pauseWaiters: [CheckedContinuation<Bool, Never>] = []
    private var activeAgentActions = 0
    private var screenshotMaskDepth = 0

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
        // codes while stripping query strings, OAuth fragments, userinfo, and Bearer tokens.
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

    /// Tear down pending continuations, popups, and WebKit handlers when the owning pane closes.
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
        for (_, observer) in popupCloseObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        popupCloseObservers.removeAll()
        for window in popupWindows {
            window.close()
        }
        popupWindows.removeAll()
        if let view = _webView {
            view.stopLoading()
            view.navigationDelegate = nil
            view.uiDelegate = nil
            view.configuration.userContentController.removeScriptMessageHandler(forName: Self.consoleHandlerName)
            _webView = nil
        }
        messageProxy = nil
        activeAgentActions = 0
        screenshotMaskDepth = 0
        credentialChoices = []
        fillStatus = nil
        pendingFill = nil
        lastFilledItemByHost.removeAll()
        authWallHandledPages.removeAll()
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
            resolveNavigation(.failure(BrowserError.cancelled))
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
    }

    func resumeAgent() {
        isWaitingForHuman = false
        isPausedByUser = false
        humanHandoffReason = nil
        clearFillState()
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
        isWaitingForHuman = false
        isPausedByUser = false
        humanHandoffReason = nil
        clearFillState()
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

        if action == "cancel_handoff" {
            cancelHumanHandoff()
            return ["ok": true]
        }

        // Hold incoming agent actions while the user has control or a handoff is active.
        if action != "request_human" && (isPausedByUser || isWaitingForHuman) {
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

        let result = await runAgentAction(action, params: params)
        guard Self.triggersAuthWallCheck(action: action, params: params, result: result) else {
            return result
        }
        return await pauseForAuthWallIfNeeded(after: action, result: result)
    }

    /// Agent actions after which a newly shown sign-in form pauses the agent for the user.
    static func triggersAuthWallCheck(action: String, params: [String: Any], result: [String: Any]) -> Bool {
        guard (result["ok"] as? Bool) == true else { return false }
        switch action {
        case "navigate", "click": return true
        case "type": return (params["submit"] as? Bool) == true
        default: return false
        }
    }

    private func runAgentAction(_ action: String, params: [String: Any]) async -> [String: Any] {
        activeAgentActions += 1
        isAgentDriving = true
        defer {
            activeAgentActions = max(0, activeAgentActions - 1)
            isAgentDriving = activeAgentActions > 0
        }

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

    private func requestHumanHandoff(reason: String) async -> [String: Any] {
        _ = webView
        if let existing = humanContinuation {
            humanContinuation = nil
            existing.resume(returning: "superseded")
        }
        isWaitingForHuman = true
        humanHandoffReason = reason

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

    // MARK: - Auth Wall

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

    private func describeLoginForm() async -> LoginFormShape {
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

    /// Origin + path, so `/login?next=a` and `/login?next=b` count as the same sign-in page.
    static func authWallKey(for url: URL) -> String {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.query = nil
        components?.fragment = nil
        components?.user = nil
        components?.password = nil
        return components?.string ?? url.absoluteString
    }

    /// Wait for a click-triggered navigation or SPA render to settle before looking for a form.
    private func waitForPageToSettle() async {
        try? await Task.sleep(nanoseconds: 300_000_000)
        for _ in 0..<50 where webView.isLoading {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Hands the browser to the user when the agent lands on a sign-in page it hasn't seen yet.
    private func pauseForAuthWallIfNeeded(after action: String, result: [String: Any]) async -> [String: Any] {
        if action != "navigate" {
            await waitForPageToSettle()
        }
        let form = await describeLoginForm()
        guard form.isAuthWall, let url = form.pageURL else { return result }
        let key = Self.authWallKey(for: url)
        guard !authWallHandledPages.contains(key) else { return result }
        pageHasLoginForm = true

        let host = url.host ?? "this page"
        let status: String
        if isPausedByUser || isWaitingForHuman {
            // The user already has the page (Take Control, Fill, or another handoff): wait for
            // that pause to end instead of replacing its banner.
            let resumed = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                pauseWaiters.append(cont)
            }
            status = resumed ? "resumed" : "cancelled"
        } else {
            let fillHint = credentialProviders.isEmpty ? "" : " (or click Fill)"
            let handoff = await requestHumanHandoff(
                reason: "Sign-in required on \(host). Sign in here\(fillHint), then click Resume Agent."
            )
            status = (handoff["status"] as? String) ?? "cancelled"
        }
        // Only a completed handoff counts; after a cancel the agent is paused again next time.
        if status == "resumed" {
            authWallHandledPages.insert(key)
        }
        syncNavigationState(from: webView)
        var merged = result
        merged["auth_wall"] = ["status": status, "host": host]
        merged["url"] = currentURLString
        merged["title"] = pageTitle
        merged["has_password_field"] = await describeLoginForm().isAuthWall
        if status != "resumed" {
            merged["ok"] = false
            merged["error"] = "The user did not complete sign-in on \(host) (handoff \(status))."
        }
        return merged
    }

    // MARK: - Password Manager Fill (user-initiated only)

    /// Toolbar / banner "Fill" button. Pauses the agent, then lists matching logins.
    /// Fill only makes sense on a loaded http(s) page; the toolbar button is disabled otherwise.
    var canFill: Bool {
        let lower = currentURLString.lowercased()
        return !isFetchingCredentials && (lower.hasPrefix("http://") || lower.hasPrefix("https://"))
    }

    func beginFill() {
        guard canFill else { return }
        if !isPausedByUser && !isWaitingForHuman {
            takeControl()
            humanHandoffReason = "Agent paused while you fill credentials. Submit the form, then click Resume Agent."
        }
        credentialChoices = []
        isFetchingCredentials = true
        fillStatus = "Looking up logins…"
        Task { @MainActor [weak self] in
            await self?.lookUpCredentials()
            self?.isFetchingCredentials = false
        }
    }

    func chooseCredential(_ item: PCodeCredentialItem) {
        credentialChoices = []
        guard let pending = pendingFill, !isFetchingCredentials else { return }
        isFetchingCredentials = true
        Task { @MainActor [weak self] in
            await self?.fill(item, pending: pending)
            self?.isFetchingCredentials = false
        }
    }

    func dismissCredentialChoices() {
        credentialChoices = []
        if fillStatus?.hasPrefix("Choose") == true {
            fillStatus = nil
        }
    }

    private func clearFillState() {
        credentialChoices = []
        fillStatus = nil
        pendingFill = nil
    }

    private func lookUpCredentials() async {
        // Match against the document actually loaded, never `webView.url`: a page can start a
        // navigation to another site and cancel it, leaving `webView.url` pointing elsewhere.
        let form = await describeLoginForm()
        guard let pageURL = form.pageURL else {
            fillStatus = "Open a sign-in page first."
            return
        }
        guard form.hasFillableFields else {
            fillStatus = "No sign-in fields found on this page."
            return
        }
        pageHasLoginForm = true
        let pending = (url: pageURL, origin: form.origin)
        pendingFill = pending
        let host = pageURL.host?.lowercased() ?? ""

        // OTP step of a login we just filled: reuse that item instead of asking again.
        if form.otp && !form.password, let remembered = lastFilledItemByHost[host] {
            await fill(remembered, pending: pending)
            return
        }

        var items: [PCodeCredentialItem] = []
        var errors: [String] = []
        for provider in credentialProviders {
            do {
                items += try await listItemsUnlockingIfNeeded(provider, pageURL: pageURL)
            } catch {
                errors.append(error.localizedDescription)
            }
        }
        switch items.count {
        case 0:
            fillStatus = errors.first ?? "No saved logins match \(host)."
        case 1:
            await fill(items[0], pending: pending)
        default:
            credentialChoices = items
            fillStatus = "Choose a login for \(host)."
        }
    }

    private func listItemsUnlockingIfNeeded(
        _ provider: PCodeCredentialProviderKind,
        pageURL: URL
    ) async throws -> [PCodeCredentialItem] {
        do {
            return try await PCodeCredentialService.shared.listItems(provider, pageURL: pageURL)
        } catch PCodeCredentialError.bitwardenLocked {
            // Touch ID first, if a session key was saved. A stale key (after `bw lock`) is dropped.
            if let session = await PCodeBitwardenTouchID.unlockWithTouchID() {
                await PCodeCredentialService.shared.useBitwardenSession(session)
                do {
                    return try await PCodeCredentialService.shared.listItems(provider, pageURL: pageURL)
                } catch PCodeCredentialError.bitwardenLocked {
                    PCodeBitwardenTouchID.forget()
                }
            }
            guard let answer = PCodeBitwardenUnlockPrompt.askForPassword() else {
                throw PCodeCredentialError.bitwardenLocked
            }
            let session = try await PCodeCredentialService.shared.unlockBitwarden(password: answer.password)
            switch answer.rememberWithTouchID {
            case true?:
                if !PCodeBitwardenTouchID.remember(session: session) {
                    fillStatus = "Couldn't save Bitwarden Touch ID unlock to the Keychain; you'll be asked for the password next time."
                }
            case false?:
                PCodeBitwardenTouchID.forget()
            case nil:
                break
            }
            return try await PCodeCredentialService.shared.listItems(provider, pageURL: pageURL)
        }
    }

    /// Context-menu action on the Fill button.
    func forgetBitwardenTouchID() {
        PCodeBitwardenTouchID.forget()
        fillStatus = "Bitwarden Touch ID unlock removed. Next fill asks for the master password."
    }

    private func fill(_ item: PCodeCredentialItem, pending: (url: URL, origin: String)) async {
        // The page may have redirected since the user clicked Fill; re-check against the
        // document that is loaded now (see lookUpCredentials for why not `webView.url`).
        let form = await describeLoginForm()
        guard let current = form.pageURL,
              form.origin == pending.origin,
              PCodeCredentialMatcher.matchesAny(item.urls, pageURL: current)
        else {
            fillStatus = "The page changed before filling. Click Fill again."
            return
        }
        fillStatus = "Filling from \(item.provider.displayName)…"
        let secret: PCodeCredentialSecret
        do {
            secret = try await PCodeCredentialService.shared.fetchSecret(item, pageURL: current, includeTOTP: form.otp)
        } catch {
            fillStatus = error.localizedDescription
            return
        }
        // The bridge refuses unless `location.origin` still equals the origin the user filled for.
        let result = await evalBridge(
            "window.__pcodeBrowser ? window.__pcodeBrowser.fillCredentials(origin, username, password, totp) : {ok: false, error: 'Browser bridge not ready.'}",
            arguments: [
                "origin": pending.origin,
                "username": secret.username,
                "password": secret.password,
                "totp": secret.totp,
            ]
        )
        guard (result["ok"] as? Bool) == true else {
            fillStatus = (result["error"] as? String) ?? "Could not fill this form."
            return
        }
        lastFilledItemByHost[current.host?.lowercased() ?? ""] = item
        let filled = (result["filled"] as? [String]) ?? []
        let what = filled.isEmpty ? "credentials" : filled.joined(separator: ", ")
        fillStatus = "Filled \(what) from \(item.provider.displayName). Submit the form, then click Resume Agent."
    }

    private func refreshLoginFormState() async {
        pageHasLoginForm = await describeLoginForm().hasFillableFields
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

    /// Normalize user- or agent-supplied URLs:
    /// - `localhost:3000` / `127.0.0.1:8080` -> `http://...`
    /// - bare hostnames (`example.com/path`) -> `https://...`
    /// - explicit `http://`, `https://`, `about:` (case-insensitive) preserved.
    static func normalizeURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("about:") {
            return URL(string: trimmed)
        }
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
            // A new document: any picker or fill status belongs to the old page.
            self.credentialChoices = []
            self.fillStatus = nil
            self.pendingFill = nil
            self.pageHasLoginForm = false
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            self.syncNavigationState(from: webView)
            self.resolveNavigation(.success(()), matching: navigation)
            if !self.credentialProviders.isEmpty {
                await self.refreshLoginFormState()
            }
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in
            self.syncNavigationState(from: webView)
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                return
            }
            self.resolveNavigation(.failure(error), matching: navigation)
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in
            self.syncNavigationState(from: webView)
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

extension PCodeInspectorBrowserStore: WKUIDelegate {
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

// MARK: - Injected JavaScript

extension PCodeInspectorBrowserStore {
    /// Page-world console and failed-request capture.
    /// Strips query strings, OAuth fragments, URL userinfo, and Bearer/Authorization tokens.
    static let consoleHookJS = #"""
    (function() {
      if (window.__pcodeConsoleHooked) return;
      window.__pcodeConsoleHooked = true;
      var secretTokenRe = /\b(Bearer\s+[A-Za-z0-9._\-~+/]+=*|Basic\s+[A-Za-z0-9+/]+=*)/gi;
      function scrubText(s) {
        return String(s || '').replace(secretTokenRe, '[REDACTED_TOKEN]');
      }
      function scrubUrl(raw) {
        try {
          var u = new URL(String(raw || ''), window.location.href);
          return u.origin + u.pathname;
        } catch (_) {
          return String(raw || '').split(/[?#]/)[0];
        }
      }
      function emit(level, message) {
        try {
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.pcodeConsole) {
            window.webkit.messageHandlers.pcodeConsole.postMessage({
              level: String(level || 'log'),
              message: scrubText(message)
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
        emit('error', (e.message || 'Script error') + (e.filename ? ' (' + scrubUrl(e.filename) + ':' + e.lineno + ')' : ''));
      });
      window.addEventListener('unhandledrejection', function(e) {
        var reason = e.reason;
        emit('error', 'Unhandled rejection: ' + (reason && reason.message ? reason.message : String(reason)));
      });
      if (typeof window.fetch === 'function') {
        var origFetch = window.fetch;
        window.fetch = function(input, init) {
          var url = typeof input === 'string' ? input : (input && input.url ? input.url : '');
          var cleanUrl = scrubUrl(url);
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
          this.__pcodeUrl = scrubUrl(url);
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
      var savedMasks = [];
      var sensitiveRe = /(passw|passcode|otp|totp|2fa|mfa|pin|cvv|cvc|card.?num|secret|token|verification.?code|security.?code|auth.?code)/i;

      function isSensitive(el) {
        if (!el || el.nodeType !== 1) return false;
        if (tainted.has(el)) return true;
        var tag = (el.tagName || '').toLowerCase();
        var isEditable = tag === 'input' || tag === 'textarea' || el.isContentEditable;
        if (!isEditable) return false;
        var copied = filledValues();
        if (copied.length && copied.indexOf(String(el.value || el.textContent || '')) !== -1) {
          tainted.add(el);
          return true;
        }
        var type = (el.getAttribute('type') || '').toLowerCase();
        if (type === 'password') {
          tainted.add(el);
          return true;
        }
        var ac = (el.getAttribute('autocomplete') || '').toLowerCase();
        if (ac.indexOf('password') !== -1 || ac.indexOf('one-time-code') !== -1 || ac.indexOf('cc-') !== -1) {
          tainted.add(el);
          return true;
        }
        var hints = [
          el.getAttribute('name') || '',
          el.getAttribute('id') || '',
          el.getAttribute('aria-label') || '',
          el.getAttribute('placeholder') || ''
        ].join(' ');
        if (sensitiveRe.test(hints)) {
          tainted.add(el);
          return true;
        }
        return false;
      }

      // Unconditionally taint any element the user types into directly (e.isTrusted),
      // surviving page navigations and "Show password" type toggles.
      function onTrustedEdit(e) {
        if (e.isTrusted && e.target && e.target.nodeType === 1) {
          tainted.add(e.target);
        }
      }
      document.addEventListener('input', onTrustedEdit, true);
      document.addEventListener('change', onTrustedEdit, true);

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
        var tag = (el.tagName || '').toLowerCase();
        // Never read innerText/textContent from inputs, textareas, or sensitive/tainted elements.
        if (tag === 'input' || tag === 'textarea' || isSensitive(el)) {
          return '';
        }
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

      function collectMaskTargets() {
        var targets = [];
        var all = document.querySelectorAll('input, textarea, [contenteditable="true"], iframe');
        for (var i = 0; i < all.length; i++) {
          var el = all[i];
          if (!isVisible(el)) continue;
          var tag = (el.tagName || '').toLowerCase();
          if (tag === 'iframe') {
            // Mask cross-origin iframes (e.g., Stripe/Auth0/Okta login/payment embeds) during capture.
            var sameOrigin = false;
            try { sameOrigin = !!el.contentDocument; } catch (_) { sameOrigin = false; }
            if (!sameOrigin) targets.push(el);
          } else if (isSensitive(el)) {
            targets.push(el);
          }
        }
        return targets;
      }

      // ---- Sign-in form detection and password-manager fill ----
      // Letter boundaries rather than \b so `otp_code` matches but `footprint` / `hotpot` don't.
      // No `security code`: that is a card's CVV, not a sign-in code.
      var otpHintRe = /(^|[^a-z])(otp|totp|2fa|mfa|passcode)([^a-z]|$)|one.?time|verification.?code|auth.?code/i;
      var cardHintRe = /(card|cvv|cvc|ccv|expir)/i;
      var userHintRe = /(user|email|e-mail|login|account|identifier)/i;
      var filledRefs = [];

      // Values the password manager wrote, read live from the filled elements so nothing is
      // kept here. Used to redact copies a page makes ("show password" swaps, username chips).
      function filledValues() {
        var out = [];
        filledRefs = filledRefs.filter(function(ref) { return !!ref.deref(); });
        filledRefs.forEach(function(ref) {
          var v = String(ref.deref().value || '');
          if (v.length >= 3 && out.indexOf(v) === -1) out.push(v);
        });
        return out;
      }
      function isSearchLike(el) {
        var name = (el.getAttribute('name') || '').toLowerCase();
        return name === 'q' || (el.getAttribute('role') || '') === 'searchbox' || /search/i.test(hintsOf(el));
      }
      function isCardField(el) {
        return autocompleteOf(el).indexOf('cc-') !== -1 || cardHintRe.test(hintsOf(el));
      }
      var textLikeTypes = { text: 1, email: 1, tel: 1, number: 1 };

      function inputType(el) {
        return (el.getAttribute('type') || 'text').toLowerCase();
      }
      function autocompleteOf(el) {
        return (el.getAttribute('autocomplete') || '').toLowerCase();
      }
      function hintsOf(el) {
        return [
          el.getAttribute('name') || '',
          el.getAttribute('id') || '',
          el.getAttribute('aria-label') || '',
          el.getAttribute('placeholder') || ''
        ].join(' ');
      }
      function isTextLike(el) {
        return !!textLikeTypes[inputType(el)];
      }
      function isBefore(a, b) {
        return !!(a.compareDocumentPosition(b) & Node.DOCUMENT_POSITION_FOLLOWING);
      }

      // Finds the username, current-password, and OTP fields a password manager should fill.
      // Signup/change-password forms (only `new-password` fields) yield no password field.
      function findLoginFields() {
        var inputs = Array.prototype.filter.call(document.querySelectorAll('input'), function(el) {
          return !el.disabled && !el.readOnly && isVisible(el);
        });
        var hasNewPassword = inputs.some(function(el) {
          return inputType(el) === 'password' && autocompleteOf(el).indexOf('new-password') !== -1;
        });
        var currentPasswords = inputs.filter(function(el) {
          return inputType(el) === 'password' && autocompleteOf(el).indexOf('new-password') === -1;
        });
        var explicitCurrent = currentPasswords.filter(function(el) {
          return autocompleteOf(el).indexOf('current-password') !== -1;
        })[0] || null;
        // Password + confirm without autocomplete hints is a signup, not a sign-in.
        if (!explicitCurrent && currentPasswords.length >= 2) {
          hasNewPassword = true;
          currentPasswords = [];
        }
        var password = explicitCurrent || currentPasswords[0] || null;

        var otp = null;
        var otpBoxes = [];
        for (var i = 0; i < inputs.length && !otp; i++) {
          var el = inputs[i];
          if (el === password || !isTextLike(el) || isCardField(el)) continue;
          if (autocompleteOf(el).indexOf('one-time-code') !== -1 || otpHintRe.test(hintsOf(el))) otp = el;
        }
        var singles = inputs.filter(function(el) { return isTextLike(el) && el.maxLength === 1 && !isCardField(el); });
        if (otp && otp.maxLength === 1) {
          otpBoxes = singles.filter(function(el) {
            return el.parentElement === otp.parentElement
              || (el.parentElement && otp.parentElement && el.parentElement.parentElement === otp.parentElement.parentElement);
          });
        } else if (!otp && singles.length >= 4 && singles.length <= 8) {
          otp = singles[0];
          otpBoxes = singles;
        }

        var username = null;
        var candidates = inputs.filter(function(el) {
          var t = inputType(el);
          return (t === 'text' || t === 'email' || t === 'tel') && el !== otp && otpBoxes.indexOf(el) === -1
            && !otpHintRe.test(hintsOf(el)) && autocompleteOf(el).indexOf('one-time-code') === -1
            && !isSearchLike(el) && !isCardField(el);
        });
        function looksLikeUsername(el) {
          var ac = autocompleteOf(el);
          return ac.indexOf('username') !== -1 || ac.indexOf('email') !== -1 || inputType(el) === 'email'
            || userHintRe.test(hintsOf(el));
        }
        if (password) {
          var before = candidates.filter(function(el) {
            return isBefore(el, password) && (!password.form || el.form === password.form);
          });
          // Without a <form> to scope it, the nearest text box is too often unrelated.
          username = before.filter(looksLikeUsername).pop() || (password.form ? before.pop() : null) || null;
        } else if (!otp && !hasNewPassword) {
          // Username-first flows (Google, Microsoft, Okta): only an explicit username/email field.
          username = candidates.filter(looksLikeUsername)[0] || null;
        }

        if (password) tainted.add(password);
        if (otp) tainted.add(otp);
        otpBoxes.forEach(function(el) { tainted.add(el); });
        return { username: username, password: password, otp: otp, otpBoxes: otpBoxes };
      }

      window.__pcodeBrowser = {
        describeLoginForm: function() {
          var f = findLoginFields();
          return {
            ok: true,
            origin: window.location.origin,
            href: window.location.href,
            username: !!f.username,
            password: !!f.password,
            otp: !!f.otp
          };
        },
        // Called only from the native Fill button. Every target is tainted before its value is
        // written, and nothing read back from the page is returned.
        fillCredentials: function(expectedOrigin, username, password, totp) {
          if (window.location.origin !== expectedOrigin) {
            return { ok: false, error: 'The page changed before filling. Click Fill again.' };
          }
          var f = findLoginFields();
          var filled = [];
          if (f.username && username) {
            tainted.add(f.username);
            filledRefs.push(new WeakRef(f.username));
            setNativeValue(f.username, String(username));
            filled.push('username');
          }
          if (f.password && password) {
            tainted.add(f.password);
            filledRefs.push(new WeakRef(f.password));
            setNativeValue(f.password, String(password));
            filled.push('password');
          }
          if (f.otp && totp) {
            var code = String(totp);
            if (f.otpBoxes.length > 1) {
              for (var i = 0; i < f.otpBoxes.length; i++) {
                tainted.add(f.otpBoxes[i]);
                setNativeValue(f.otpBoxes[i], code.charAt(i));
              }
            } else {
              tainted.add(f.otp);
              setNativeValue(f.otp, code);
            }
            filled.push('one-time code');
          }
          if (filled.length === 0) {
            return { ok: false, error: 'This login has nothing to fill on this page.' };
          }
          return { ok: true, filled: filled };
        },
        hasPasswordField: function() {
          var inputs = document.querySelectorAll('input[type="password"], input[autocomplete*="password"], input[autocomplete*="one-time-code"]');
          for (var i = 0; i < inputs.length; i++) {
            if (isVisible(inputs[i])) {
              tainted.add(inputs[i]);
              return { ok: true, has_password_field: true };
            }
          }
          return { ok: true, has_password_field: false };
        },
        setSensitiveMask: function(mask) {
          if (mask) {
            if (savedMasks.length > 0) return { ok: true };
            var targets = collectMaskTargets();
            for (var i = 0; i < targets.length; i++) {
              var el = targets[i];
              savedMasks.push({
                el: el,
                filter: [el.style.getPropertyValue('filter'), el.style.getPropertyPriority('filter')],
                color: [el.style.getPropertyValue('color'), el.style.getPropertyPriority('color')],
                fill: [el.style.getPropertyValue('-webkit-text-fill-color'), el.style.getPropertyPriority('-webkit-text-fill-color')],
                shadow: [el.style.getPropertyValue('text-shadow'), el.style.getPropertyPriority('text-shadow')]
              });
              el.style.setProperty('filter', 'blur(12px)', 'important');
              el.style.setProperty('color', 'transparent', 'important');
              el.style.setProperty('-webkit-text-fill-color', 'transparent', 'important');
              el.style.setProperty('text-shadow', 'none', 'important');
            }
          } else {
            for (var j = 0; j < savedMasks.length; j++) {
              var item = savedMasks[j];
              item.el.style.setProperty('filter', item.filter[0], item.filter[1]);
              item.el.style.setProperty('color', item.color[0], item.color[1]);
              item.el.style.setProperty('-webkit-text-fill-color', item.fill[0], item.fill[1]);
              item.el.style.setProperty('text-shadow', item.shadow[0], item.shadow[1]);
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
          var hiddenEditables = [];
          for (var i = 0; i < nodes.length && idx <= 120; i++) {
            var el = nodes[i];
            if (!isVisible(el)) continue;
            var ref = '@e' + idx++;
            refs.set(ref, el);
            var tag = el.tagName.toLowerCase();
            var role = el.getAttribute('role') || (tag === 'input' ? 'input:' + (el.type || 'text') : tag);
            var sensitive = isSensitive(el);
            var lbl = labelFor(el);
            var valPart = '';
            if (tag === 'input' || tag === 'textarea' || tag === 'select' || el.isContentEditable) {
              if (sensitive) {
                valPart = ' value=[REDACTED]';
                if (el.isContentEditable) {
                  hiddenEditables.push({ el: el, vis: el.style.visibility });
                  el.style.visibility = 'hidden';
                }
              } else if (el.type === 'checkbox' || el.type === 'radio') {
                valPart = el.checked ? ' checked' : ' unchecked';
              } else if (tag !== 'div' && el.value) {
                valPart = ' value=' + JSON.stringify(String(el.value).slice(0, 60));
              }
            }
            lines.push(ref + ' [' + role + '] ' + (lbl ? JSON.stringify(lbl) : '""') + valPart);
          }
          var bodyText = '';
          try {
            bodyText = (document.body && document.body.innerText ? document.body.innerText : '')
              .replace(/\n{3,}/g, '\n\n')
              .trim();
            // Redact before truncating so a value cut at the boundary can't leak a prefix.
            filledValues().forEach(function(v) {
              bodyText = bodyText.split(v).join('[REDACTED]');
            });
            bodyText = bodyText.slice(0, 4000);
          } finally {
            for (var k = 0; k < hiddenEditables.length; k++) {
              hiddenEditables[k].el.style.visibility = hiddenEditables[k].vis;
            }
          }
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
          var tag = (el.tagName || '').toLowerCase();
          if (tag !== 'input' && tag !== 'textarea' && !el.isContentEditable) {
            return { ok: false, error: 'Element ' + ref + ' (' + tag + ') is not a text input.' };
          }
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
