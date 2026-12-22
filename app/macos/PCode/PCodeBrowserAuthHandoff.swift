import AppKit
import Combine
import OSLog
import WebKit

extension PCodeInspectorBrowserStore {
    /// In a shared profile even a new blank tab could inherit a signed-in
    /// session. Request a new human decision before any navigation or read.
    func requestScopedPage(_ tab: PCodeBrowserTab, action: String, params: [String: Any]) -> [String: Any] {
        guard isAgentAllowed(tab), !tab.isAgentBlocked, !tab.agentActionRevoked,
              let request = PCodeBrowserAuthHandoff.requestID,
              ["navigate", "snapshot", "request_human"].contains(action) else { return PCodeBrowserAuthHandoff.blocked }
        let url = action == "navigate" ? (params["url"] as? String).flatMap(Self.normalizeURL) : tab.committedURL
        guard let url, let origin = PCodeBrowserAuthHandoff.root(url) else {
            return ["ok": false, "error": "Request an HTTPS site for page approval."]
        }
        let handoff = PCodeBrowserAuthHandoff(
            store: self, source: tab, origin: origin, request: request, requested: url, loginDetected: false
        )
        handoff.start()
        return PCodeBrowserAuthHandoff.blocked
    }

    /// Positive authentication evidence interrupts the RPC, never just the next
    /// one. A probe that raced another navigation cannot authorize an action.
    func interceptLogin(_ tab: PCodeBrowserTab, explicit: Bool = false) async -> Bool {
        guard settings.protectsAgentLogin else { return false }
        guard !settings.loginPaused, !tab.isClosed, isAgentAllowed(tab) else { return true }
        let version = tab.agentAccessVersion
        let serial = tab.documentSerial
        let url = tab.committedURL
        let detected: Bool
        if explicit || tab.pageHasLoginForm || !tab.openPopupWindows.isEmpty {
            detected = true
        } else {
            detected = await tab.needsAuthenticationHandoff()
        }
        guard version == tab.agentAccessVersion, !settings.loginPaused, isAgentAllowed(tab),
              serial == tab.documentSerial, tab.committedURL == url else { return true }
        guard detected else { return tab.isLoading || tab._webView?.isLoading == true || tab.pendingNavigationChecks > 0 }
        guard let request = PCodeBrowserAuthHandoff.requestID,
              let origin = PCodeBrowserAuthHandoff.root(url), !tab.isPausedOrWaiting else { return true }
        PCodeBrowserAuthHandoff(store: self, source: tab, origin: origin, request: request).start()
        return true
    }
}

/// One owner, one originating agent tab, one user-reviewed document. The agent
/// never gets an automation handle to the password manager or its website store.
@MainActor
final class PCodeBrowserAuthHandoff: ObservableObject {
    @TaskLocal static var requestID: UUID?
    let request: UUID
    let owner: UUID
    let sourceID: UUID
    let origin: URL
    let suggestedPage: URL?
    /// The address the agent asked for, shown to the person without its query or fragment.
    let requestedAddress: String?
    /// The page showed sign-in fields or an auth route. False for the precautionary pause
    /// before any read in a shared profile, where the user is usually already signed in and
    /// only needs to review the page.
    let loginDetected: Bool
    weak var source: PCodeBrowserTab?
    weak var store: PCodeInspectorBrowserStore?
    private weak var settings: PCodeBrowserSettingsStore?
    weak var destination: PCodeInspectorBrowserStore?
    private weak var approvedTab: PCodeBrowserTab?
    private var approvedSerial = 0
    private var approvedURL: URL?
    private var approvedText: String?
    private var controls: PCodeBrowserSharedPage?
    private(set) var acting = false
    var scoped: Bool {
        guard let source else { return false }
        return source.settings.requiresPageApproval(source.historyProfileID)
    }
    var interactive: Bool { destination?.settings.isReviewBrowser == true }
    var confirmAction: (String) -> Bool = { detail in
        let alert = NSAlert()
        alert.messageText = "Allow this action on your signed-in page?"
        alert.informativeText = detail + "\n\nThis may change your signed-in account. Review the page before allowing."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Allow once")
        return alert.runModal() == .alertSecondButtonReturn
    }

    func makeReviewBrowser(at url: URL) -> PCodeInspectorBrowserStore? {
        guard current, scoped, let source, let store, Self.root(url) == origin,
              Self.reviewableURL(url), source.dataStore.isPersistent,
              source.dataStore === store.settings.dataStore(for: source.historyProfileID),
              let defaults = UserDefaults(suiteName: "page-review-\(UUID())") else { return nil }
        let settings = PCodeBrowserSettingsStore(defaults: defaults, isolatedBitwarden: true, reviewStore: source.dataStore)
        settings.reviewBoundary = self
        return PCodeInspectorBrowserStore(supportsAgent: false, settings: settings, history: source.history)
    }

    func allowsReviewLoad(_ request: URLRequest) -> Bool {
        guard current, request.httpMethod == "GET", request.httpBody == nil, request.httpBodyStream == nil,
              let url = request.url, Self.root(url) == origin else { return false }
        return Self.reviewableURL(url)
    }

    func reviewLoginPage(_ page: PCodeBrowserTab) async -> URL? {
        guard !checking else { return nil }
        checking = true
        defer { checking = false }
        let serial = page.documentSerial
        guard current, let url = page.committedURL, Self.root(url) == origin,
              destination?.activeTab === page, destination?.tabs.count == 1,
              await page.isSafeForSignedInRead(), page.documentSerial == serial, page.committedURL == url,
              current, destination?.activeTab === page, destination?.tabs.count == 1 else {
            problem = "Finish sign-in, close other tabs and popups, and return to \(origin.host ?? "the site") without login fields, frames or sign-in parameters."
            return nil
        }
        problem = nil
        return url
    }

    private func permitsInteraction(_ page: PCodeBrowserTab) -> Bool {
        guard current, scoped, interactive, let source, !source.settings.manualSignIn, let destination,
              destination.activeTab === page, destination.tabs.count == 1, !destination.retired,
              !page.isClosed, !page.isAgentBlocked, page.dataStore === source.dataStore,
              destination.settings.reviewBoundary === self,
              destination.settings.extensionHost == nil, let view = page._webView,
              !page.isExtensionPageWebView, page.openPopupWindows.isEmpty,
              Self.root(page.committedURL) == origin else { return false }
        if #available(macOS 15.4, *) { return view.configuration.webExtensionController == nil }
        return false
    }
    private var accessObservation: AnyCancellable?
    private var waiter: CheckedContinuation<Bool, Never>?
    var onStop: (() -> Void)?
    private var finished = false
    @Published private(set) var sharing = false
    @Published private(set) var checking = false
    @Published private(set) var problem: String?
    @Published private(set) var preview: Preview?
    /// The person said no, rather than a tab, profile or setting change closing the request.
    private(set) var declined = false
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.pcode.terminal", category: "page-approval")

    init(
        store: PCodeInspectorBrowserStore, source: PCodeBrowserTab, origin: URL, request: UUID,
        requested: URL? = nil, loginDetected: Bool = true
    ) {
        self.loginDetected = loginDetected
        self.store = store
        self.source = source
        sourceID = source.id
        settings = store.settings
        self.origin = origin
        suggestedPage = Self.suggestion(requested ?? source.committedURL, origin: origin)
        requestedAddress = Self.displayAddress(requested, origin: origin)
        self.request = request
        owner = store.currentAgentOwnerID
    }

    /// Never replay arbitrary query strings (especially SSO callbacks). Keep the
    /// pagination grammar in sync with the atomic isolated-world auth check.
    static func reviewableURL(_ url: URL) -> Bool {
        guard root(url) != nil, url.fragment == nil else { return false }
        guard let query = url.query else { return true }
        return query.range(of: #"^page=[1-9][0-9]{0,4}$"#, options: .regularExpression) != nil
    }

    /// A shortcut a human may explicitly choose, never an automatic agent GET.
    /// Only known navigation shapes, no arbitrary paths, opaque IDs or callbacks.
    static func suggestion(_ url: URL?, origin: URL) -> URL? {
        guard let url, root(url) == origin, reviewableURL(url),
              let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath,
              path.range(of: #"^/(?:dashboard|home|agenda|calendar(?:/u/[0-9]/r/(?:day|week|month))?|events|availability|issues|projects|pulls|browse/[A-Z]{1,10}-[0-9]{1,9}|[\w.-]{1,40}/[\w.-]{1,50}/(?:issues|pull)/[0-9]{1,10})/?$"#, options: .regularExpression) != nil,
              !path.contains(".."), !path.contains("/./"),
              path.range(of: #"auth|callback|token|secret|reset|sign[-_]?in|login|logout|redirect|confirm|delete|approve|[a-z0-9]{24}"#, options: [.regularExpression, .caseInsensitive]) == nil else { return nil }
        return url
    }

    static func displayAddress(_ url: URL?, origin: URL) -> String? {
        guard let url, root(url) == origin, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.query = nil
        parts.fragment = nil
        guard parts.path.count > 1 else { return nil }
        // The agent picked it, so a huge path mustn't push the buttons away.
        return parts.string.map { $0.count > 200 ? $0.prefix(200) + "…" : $0 }
    }

    static func root(_ url: URL?) -> URL? {
        guard let url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", parts.host?.isEmpty == false,
              parts.user == nil, parts.password == nil else { return nil }
        parts.path = "/"
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }

    var current: Bool {
        guard !finished, let source, let store else { return false }
        return !source.isClosed && store.tab(withID: source.id) === source && store.settings.loginBoundary === self
            && store.profile(for: source).allowAgent && !store.retired
    }

    func start() {
        guard let source, let store, !store.settings.loginPaused else { return }
        let settings = store.settings
        self.settings = settings
        settings.loginEpoch = UUID()
        settings.loginBoundary = self
        // Invalidate calls that have passed their first check but not acquired
        // the action lock yet, including calls queued in another session.
        for tab in settings.browserTabs.allObjects {
            tab.revokeAgentAccess()
            tab.objectWillChange.send()
        }
        source.beginAuthControl(reason: "Sign in with Bitwarden. Browser automation is paused.")
        store.selectTab(source.id)
        accessObservation = settings.observeAgentAccess(source.historyProfileID, expected: true) { [weak self] in self?.stop() }
    }

    func wait() async -> Bool {
        if !current || sharing { return current && sharing }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { waiter = $0 }
        } onCancel: {
            Task { @MainActor [weak self] in self?.stop() }
        }
    }

    func stop(declined: Bool = false) {
        guard !finished else { return }
        finished = true
        self.declined = declined
        // No address or page text: only which way it ended, which the agent's error can't prove.
        Self.logger.notice("ended declined=\(declined) sharing=\(self.sharing) opened=\(self.destination != nil)")
        preview = nil
        accessObservation = nil
        onStop?()
        onStop = nil
        controls = nil
        approvedText = nil
        sharing = false
        if let settings = self.settings ?? source?.settings ?? store?.settings, settings.loginBoundary === self {
            settings.loginEpoch = UUID()
            settings.loginBoundary = nil
            for tab in settings.browserTabs.allObjects { tab.objectWillChange.send() }
        }
        source?.cancelHumanHandoff()
        waiter?.resume(returning: false)
        waiter = nil
    }

    private var reviewEpoch = UUID()

    func pauseReview() {
        // A tab switch can also occur during an async preview or a modal confirmation.
        reviewEpoch = UUID()
        preview = nil
        guard sharing else { return }
        sharing = false
        controls = nil
        approvedText = nil
        store?.settings.loginEpoch = UUID()
    }

    static var blocked: [String: Any] {
        ["ok": false, "blocked": true, "error": "Protected session. Wait for page approval. Only the requesting agent can use reviewed controls."]
    }

    /// The waiting request's result when page approval ends without the page being shared.
    static func ended(declined: Bool) -> [String: Any] {
        let why = declined
            ? "The user closed the page request without allowing it."
            : "The page request closed before the user answered: the tab, profile or browser settings changed, or the request was dismissed."
        return ["ok": false, "status": "cancelled", "error": why + " Agent control is still on, but this browser profile shares website sign-ins with Bitwarden, so the user must allow each page. Ask the user before trying again. If they agree, open the full address again, and tell them to choose Open page and then Allow in the browser pane. Sharing the tab from /browser doesn't allow its pages."]
    }

    private func eligible(_ page: PCodeBrowserTab) async -> Bool {
        if interactive && !permitsInteraction(page) { return false }
        guard store?.settings.manualSignIn == false, current, let destination, destination.activeTab === page,
              destination.settings.isBitwardenIsolated, page.dataStore === destination.settings.bitwardenStore,
              !destination.supportsAgent, destination.tabs.count == 1, !page.isAgentBlocked,
              Self.root(page.committedURL) == origin,
              await page.isSafeForSignedInRead() else { return false }
        return store?.settings.manualSignIn == false && current && self.destination === destination && destination.activeTab === page && destination.tabs.count == 1
            && (!interactive || permitsInteraction(page))
            && Self.root(page.committedURL) == origin
    }

    /// The exact text and controls the person sees next to Allow. Allow shares this and nothing newer.
    struct Preview {
        let id = UUID()
        let text: String
        fileprivate(set) var settled = false
        fileprivate weak var page: PCodeBrowserTab?
        fileprivate let serial: Int
        fileprivate let url: URL
        fileprivate let controls: PCodeBrowserSharedPage?

        @MainActor fileprivate func describes(_ page: PCodeBrowserTab) -> Bool {
            self.page === page && page.documentSerial == serial && page.committedURL == url
        }

        /// References are renumbered on every read, so compare what the page says without them.
        fileprivate var content: String {
            text.replacingOccurrences(of: #"(?m)^@e[0-9]+ "#, with: "", options: .regularExpression)
        }
    }

    /// Keeps a preview ready while the review is on screen, so sharing takes one click. It stops
    /// re-reading once the page settles: what is shown can't change under the pointer.
    func watch(_ page: PCodeBrowserTab, includeOffscreen: Bool) async {
        if !sharing { preview = nil }
        var last: String?
        var reads = 0
        while !Task.isCancelled, !finished {
            if !sharing, !checking, !acting {
                if let preview, !preview.describes(page) { self.preview = nil }
                if preview == nil { reads = 0 }
                if preview?.settled != true {
                    await prepare(page, includeOffscreen: includeOffscreen)
                    let content = preview?.content
                    reads += 1
                    // A page that never stops changing (a clock, a counter) still gets an answer.
                    if content != nil, content == last || reads >= 10 { preview?.settled = true }
                    last = content
                }
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    func refreshPreview() {
        guard !sharing else { return }
        preview = nil
    }

    /// Never expose page HTML, form values, AX refs, URLs from the DOM, or
    /// navigation history. The person reviews exactly what the agent will get.
    func prepare(_ page: PCodeBrowserTab, includeOffscreen: Bool = false) async {
        guard !checking, !sharing, !acting else { return }
        let epoch = reviewEpoch
        checking = true
        defer { checking = false }
        let serial = page.documentSerial
        let url = page.committedURL
        guard await eligible(page), let url else {
            let why = await obstacle(on: page)
            guard !Task.isCancelled else { return }
            preview = nil
            problem = why
            return
        }
        let candidate = interactive ? PCodeBrowserSharedPage(tab: page) : nil
        candidate?.isAuthorized = { [weak self, weak page] in
            guard let self, let page else { return false }
            return self.permitsInteraction(page) && (self.checking || self.sharing)
        }
        let text = if let candidate {
            await candidate.preview(includeOffscreen: includeOffscreen)
        } else {
            await readOnlyPreview(page)
        }
        guard !Task.isCancelled, epoch == reviewEpoch else { return }
        guard let text, !text.isEmpty, await eligible(page), epoch == reviewEpoch,
              page.documentSerial == serial, page.committedURL == url else {
            preview = nil
            problem = "No text to share yet. Wait for the page to finish loading, or scroll to the part you want."
            return
        }
        problem = nil
        preview = Preview(text: text, page: page, serial: serial, url: url, controls: candidate)
    }

    /// The person chose Allow on the preview named by `id`. A replaced preview can't be allowed.
    func allow(_ id: UUID) async {
        guard !checking, !sharing, !acting, let preview, preview.id == id, let page = preview.page else { return }
        let epoch = reviewEpoch
        checking = true
        defer { checking = false }
        guard await eligible(page), epoch == reviewEpoch, preview.describes(page) else {
            self.preview = nil
            problem = "The page changed. Check it again, then choose Allow."
            return
        }
        approvedSerial = preview.serial
        approvedURL = preview.url
        approvedTab = page
        approvedText = preview.text
        controls = preview.controls
        self.preview = nil
        store?.settings.loginEpoch = UUID()
        sharing = true
        waiter?.resume(returning: true)
        waiter = nil
    }

    /// Says what stands in the way of sharing this page, or nil while it's still loading.
    private func obstacle(on page: PCodeBrowserTab) async -> String? {
        let host = origin.host ?? "the requested site"
        if store?.settings.manualSignIn == true { return "Finish signing in to the other tab first." }
        if (destination?.tabs.count ?? 1) > 1 { return "Close the extra tabs, then come back to this one." }
        guard !page.isLoading, let url = page.committedURL else { return nil }
        if Self.root(url) != origin { return "The agent asked for \(host). Go back to that site to share a page." }
        if !Self.reviewableURL(url) { return Self.addressProblem }
        return switch await page.signedInReadObstacle() {
        case "login": "This page has sign-in fields, so it can’t be shared. Sign in first, or go to another page."
        case "address": Self.addressProblem
        case "frame": "This page embeds another page, so it can’t be shared. Go to another page on \(host)."
        case "dialog": "Close the dialog on the page to share it."
        case "field": "This page asks for contact details or a code, so it can’t be shared. Go to another page on \(host)."
        default: "This page can’t be shared yet. Close any popups and let it finish loading."
        }
    }

    private static let addressProblem = "This page’s address can carry sign-in or private details, so it can’t be shared. Go to another page on the site."

    private func readOnlyPreview(_ page: PCodeBrowserTab) async -> String? {
        let response = await page.evalBridge(#"""
        (() => {
          const rows = [];
          const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
          let length = 0;
          while (walker.nextNode() && length < 6000) {
            const node = walker.currentNode, el = node.parentElement;
            if (!el || el.closest('script,style,template,form,button,input,select,textarea,option,label,[contenteditable],[hidden],[aria-hidden=true],[role=textbox]')) continue;
            const range = document.createRange(); range.selectNodeContents(node);
            if (!range.getClientRects().length || getComputedStyle(el).visibility !== 'visible') continue;
            const text = node.textContent.trim().replace(/\s+/g,' ');
            if (text) { rows.push(text); length += text.length; }
          }
          return rows.join('\n').slice(0,6000);
        })()
        """#, arguments: [:], in: nil, timeoutSeconds: 2)
        guard let raw = response["value"] as? String, !raw.isEmpty else { return nil }
        return PCodeInspectorBrowserStore.sanitizeAgentText(raw)
    }

    func result(for caller: PCodeInspectorBrowserStore, action: String, params: [String: Any]) async -> [String: Any] {
        guard sharing, !acting, caller === store, caller.currentAgentOwnerID == owner, let source,
              params["tab_id"] == nil || (params["tab_id"] as? String).flatMap(UUID.init(uuidString:)) == source.id,
              let page = approvedTab, let text = approvedText else { return Self.blocked }
        acting = true
        defer { acting = false }
        guard await eligible(page), sharing, page.documentSerial == approvedSerial, page.committedURL == approvedURL else {
            pauseReview()
            return Self.blocked
        }
        if let controls {
            if action == "snapshot" {
                return ["ok": true, "tab_id": source.id.uuidString, "elements": text, "reviewed_page": true,
                        "message": "Fixed preview. Scroll, request a confirmed click, or request text entry on a [text] ref."]
            }
            guard action == "click" || action == "scroll" || (action == "type" && params["text"] is String) else { return Self.blocked }
            var arguments = params
            for key in ["tab_id", "return_snapshot", "wait_for"] { arguments[key] = nil }
            let ok = await controls.perform(action, params: arguments, confirm: confirmAction)
            if action == "scroll", ok, await eligible(page), sharing,
               page.documentSerial == approvedSerial, page.committedURL == approvedURL {
                return ["ok": true, "tab_id": source.id.uuidString,
                        "message": "Scrolled. Your snapshot stays fixed. Ask for review to share new text or controls."]
            }
            pauseReview()
            guard action != "scroll", ok, current else { return Self.blocked }
            return ["ok": true, "tab_id": source.id.uuidString, "message": "Action performed. Ask the user to review the updated page before the next snapshot."]
        }
        guard action == "snapshot" else { return Self.blocked }
        return ["ok": true, "tab_id": source.id.uuidString, "elements": text, "read_only": true,
                "status": "resumed", "auth_wall": ["status": "resumed"],
                "message": "User-approved page text only. No browser input, navigation or screenshots are authorized."]
    }
}
