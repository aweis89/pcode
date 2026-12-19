import AppKit
import Combine
import CryptoKit
import Foundation
import PDFKit
import Security
import WebKit

/// One browser tab in the Inspector's Browser pane: a `WKWebView` plus everything tied to the
/// page it shows (navigation state, console buffer, JS bridge calls, screenshot masking,
/// login-form detection, credential injection, popups, and per-tab pause/handoff state).
///
/// Pane-wide concerns (the credential picker, which tab is active) live on
/// `PCodeInspectorBrowserStore`.
@MainActor
final class PCodeBrowserTab: NSObject, ObservableObject, Identifiable {
    private static let consoleHandlerName = "pcodeConsole"
    /// Subframe bridges register here. Lives only in the agent content world.
    private static let frameHandlerName = "pcodeFrame"
    static let maxRegisteredFrames = 64
    private static let maxConsoleEntries = 200
    static let navigationTimeoutSeconds: Double = 25

    let id = UUID()
    /// Opaque browser profile this tab belongs to; `nil` means the built-in default. Fixed at creation.
    let profileID: UUID?
    let dataStore: WKWebsiteDataStore
    /// Where committed page visits are recorded (and address-bar suggestions come from).
    let history: PCodeBrowserHistory
    /// Supplies the address bar's search engine.
    let settings: PCodeBrowserSettingsStore
    private var _contentBlocker: PCodeBrowserContentBlocker?
    /// Compiles and caches the built-in WebKit ad/tracker content rule list.
    /// Resolved lazily on first web-view use so deferred/placeholder tabs pay zero WebKit setup cost at launch.
    var contentBlocker: PCodeBrowserContentBlocker {
        if let _contentBlocker { return _contentBlocker }
        let shared = PCodeBrowserContentBlocker.shared
        _contentBlocker = shared
        return shared
    }
    /// True while the compiled content-blocker rule list is attached to this tab's web view.
    @Published var isContentBlockingActive: Bool = false
    /// Count of reloads triggered on this tab by content-blocking setting or allowlist toggles.
    var contentBlockingReloadCount = 0

    /// Only the store's lazy initial/replacement blank may be silently discarded.
    private(set) var isPlaceholder: Bool
    func markUsed() { isPlaceholder = false }

    /// Main-frame load failure shown inside the tab until the user retries, navigates away, or returns.
    struct NavigationError: Equatable, Sendable {
        let url: URL?
        let message: String
        let code: Int
        let isProvisional: Bool
    }

    @Published var currentURLString: String = "" {
        didSet { if !currentURLString.isEmpty { markUsed() } }
    }
    @Published var addressBarText: String = "" {
        didSet { if !addressBarText.isEmpty { markUsed() } }
    }
    @Published var pageTitle: String = ""
    @Published var isLoading: Bool = false
    @Published var canGoBack: Bool = false
    @Published var canGoForward: Bool = false
    @Published private(set) var navigationError: NavigationError?
    /// Monotonic counter bumped when a newly created blank tab asks to focus its address bar.
    @Published private(set) var addressFocusRequest: Int = 0
    /// Unconsumed `addressFocusRequest` token, cleared once focus lands or the tab loads/tears down.
    private(set) var pendingAddressFocusToken: Int?

    var hasPendingAddressFocus: Bool { !isClosed && pendingAddressFocusToken != nil }

    func requestAddressFocus() {
        guard !isClosed else { return }
        let next = addressFocusRequest + 1
        pendingAddressFocusToken = next
        addressFocusRequest = next
    }

    func consumeAddressFocusRequest(_ token: Int) {
        if pendingAddressFocusToken == token {
            pendingAddressFocusToken = nil
        }
    }

    func clearAddressFocusRequest() {
        if pendingAddressFocusToken != nil {
            pendingAddressFocusToken = nil
        }
    }

    /// The URL chrome should display for this tab: the attempted URL while showing a load error,
    /// otherwise the live/current page URL.
    var displayedURLString: String {
        if let error = navigationError {
            return error.url?.absoluteString ?? ""
        }
        return currentURLString
    }

    /// True when a provisional navigation failed while a committed non-about page is still loaded underneath.
    var hasPriorCommittedPage: Bool {
        guard !isClosed, let error = navigationError, error.isProvisional, let url = _webView?.url else { return false }
        return !url.absoluteString.isEmpty && url.scheme?.lowercased() != "about"
    }

    func clearNavigationError() {
        if navigationError != nil {
            navigationError = nil
        }
    }

    func dismissNavigationError() {
        guard !isClosed, navigationError != nil else { return }
        navigationError = nil
        if let url = _webView?.url?.absoluteString {
            currentURLString = url
            addressBarText = url
        }
        syncNavigationState()
    }

    func recordNavigationError(_ nsError: NSError, in webView: WKWebView, isProvisional: Bool) {
        guard webView === self._webView, !isClosed else { return }
        // Cancelled loads, policy-interrupted loads (downloads, external app handoffs, swaps),
        // and plugin-handled loads aren't user-facing navigation errors.
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return
        }
        if nsError.domain == "WebKitErrorDomain" && (nsError.code == 102 || nsError.code == 204) {
            return
        }
        markUsed()
        if find.isVisible {
            find.hide(restoreFocus: false)
        }
        let failingURL = (nsError.userInfo[NSURLErrorFailingURLErrorKey] as? URL)
            ?? (nsError.userInfo[NSURLErrorFailingURLStringErrorKey] as? String).flatMap(URL.init(string:))
            ?? webView.url
            ?? URL(string: addressBarText)
        navigationError = NavigationError(
            url: failingURL,
            message: nsError.localizedDescription,
            code: nsError.code,
            isProvisional: isProvisional
        )
        if let failingURL {
            addressBarText = failingURL.absoluteString
        }
        canGoBack = webView.canGoBack || hasPriorCommittedPage
    }
    /// True while a video in this tab's main web view is playing in Picture-in-Picture.
    @Published var isPictureInPictureActive: Bool = false
    /// True while some frame has a started, visible video that could enter Picture-in-Picture
    /// (drives the address-bar PiP button); see `PCodeBrowserVideoWatch`.
    @Published var hasPictureInPictureVideo: Bool = false
    /// Posted (object: the tab) when the user asks PiP to return to the page; the owning
    /// workspace brings the tab on screen so WebKit can put the video back.
    static let pictureInPictureReturnRequest = Notification.Name("PCodeBrowserTabPictureInPictureReturn")
    /// The frames currently reporting such a video, by per-document token.
    var pictureInPictureVideoFrames: [String: WKFrameInfo] = [:]
    /// True while the page plays audio (WebKit's `_isPlayingAudio`); see `PCodeBrowserTab+Audio.swift`.
    @Published var isPlayingAudio: Bool = false
    /// The user muted this tab. Kept across web view rebuilds; never saved.
    @Published var isAudioMuted: Bool = false
    var audioObserver: PCodeBrowserAudioObserver?
    /// True while an agent action runs on this tab (drives the tab/sidebar dot).
    @Published var isAgentDriving: Bool = false
    /// Independent, overlapping reasons why agent access to this tab is blocked.
    /// Releasing one reason never clears another; every active block must clear
    /// before agent reads or actions may proceed.
    enum AgentBlockReason: String, Hashable, CaseIterable, Sendable {
        case humanControl = "human_control"
        case authentication = "authentication"
        case extensionPopover = "extension_popover"
        case permissionPrompt = "permission_prompt"
    }

    struct AgentBlockToken: Hashable, Sendable {
        let id: UUID
        let reason: AgentBlockReason
    }

    struct AgentBlockEntry {
        let token: AgentBlockToken
        let ownerID: UUID?
    }

    /// Overlapping per-tab agent blocks. Every active entry blocks agent reads/actions.
    var agentBlocks: [UUID: AgentBlockEntry] = [:]
    /// Token tracking `isPausedByUser` / `takeControl()`.
    var userPauseBlockToken: AgentBlockToken?
    /// Token tracking `isWaitingForHuman` / `requestHumanHandoff(...)`.
    var handoffBlockToken: AgentBlockToken?
    /// Token tracking `beginAuthControl(...)` / `ensureAuthBlock()` (Fill or auth-wall upgrade).
    var authControlBlockToken: AgentBlockToken?
    /// True when the user explicitly clicked Resume while a non-user block (e.g. popover) remained open.
    var userResumedWhileBlocked = false
    /// Set whenever an `.authentication` block was entered; cleared after post-auth cleanup on resume.
    var needsPostAuthCleanup = false
    /// Monotonic epoch bumped on auth boundaries so in-flight console tasks from auth are dropped.
    var consoleEpoch: UInt64 = 0
    /// Monotonic epoch bumped on every block enter/exit so screenshots discard if a transient block occurred mid-capture.
    var agentBlockEpoch: UInt64 = 0
    /// Serializes post-auth JS bridge resets so the next agent action cannot race ahead of clearing refs.
    var pendingBridgeResetTask: Task<Void, Never>?

    /// Per-tab human-handoff and user-pause state, isolating auth walls to this tab.
    @Published var isWaitingForHuman: Bool = false {
        didSet {
            if !isWaitingForHuman {
                handoff = nil
                if let token = handoffBlockToken {
                    handoffBlockToken = nil
                    agentBlocks.removeValue(forKey: token.id)
                }
            } else if handoffBlockToken == nil {
                let reason: AgentBlockReason = handoff?.kind == .login ? .authentication : .humanControl
                let token = AgentBlockToken(id: UUID(), reason: reason)
                handoffBlockToken = token
                agentBlocks[token.id] = AgentBlockEntry(token: token, ownerID: humanHandoffOwnerID)
                if reason == .authentication {
                    needsPostAuthCleanup = true
                    consoleEpoch &+= 1
                }
            }
            if oldValue != isWaitingForHuman {
                agentBlockEpoch &+= 1
                refreshAgentControl()
            }
        }
    }
    @Published var isPausedByUser: Bool = false {
        didSet {
            if isPausedByUser {
                handoff?.armedAt = nil
                if userPauseBlockToken == nil {
                    let token = AgentBlockToken(id: UUID(), reason: .humanControl)
                    userPauseBlockToken = token
                    agentBlocks[token.id] = AgentBlockEntry(token: token, ownerID: nil)
                }
            } else if let token = userPauseBlockToken {
                userPauseBlockToken = nil
                agentBlocks.removeValue(forKey: token.id)
            }
            if oldValue != isPausedByUser {
                agentBlockEpoch &+= 1
                refreshAgentControl()
            }
        }
    }
    /// What the page overlay draws around the web view: unlike `isAgentDriving`, it stays
    /// `.driving` for a short linger between actions, and shows a pause.
    @Published var agentControl: PCodeBrowserAgentControl = .none
    /// The agent's current or just-finished element/page action, for the overlay's ring and caption.
    @Published var agentMark: PCodeBrowserAgentMark?
    @Published var humanHandoffReason: String?
    @Published var handoff: Handoff?

    struct Handoff {
        enum Kind: String { case manual, login, approval }
        let kind: Kind
        let nextStep: String?
        let highlighted: Bool
        let resumeOnNavigation: Bool
        var stillAllowed: @MainActor () -> Bool = { false }
        // The agent may offer this option. Only the user can arm it, once per request.
        var armedAt: TimeInterval?
        var destination: URL?
        var committedNavigation: WKNavigation?

        init(kind: Kind = .manual, nextStep: String? = nil, highlighted: Bool = false, resumeOnNavigation: Bool = false) {
            self.kind = kind
            self.nextStep = nextStep
            self.highlighted = highlighted
            self.resumeOnNavigation = kind == .manual && resumeOnNavigation
        }

        static func matchesTransition(from source: URL, to target: URL) -> Bool {
            guard let scheme = source.scheme, ["https", "http"].contains(scheme),
                  let host = source.host else { return false }
            // No DOM inspection while the user has control. Fail closed on apparent auth
            // or approval routes even when a manual request was made on a different page.
            let sensitive = #"(?i)(login|log[-_]?in|sign[-_]?in|auth|consent|approv|confirm|verify|challenge|password|mfa|2fa|otp|sso)"#
            guard source.path.range(of: sensitive, options: .regularExpression) == nil,
                  target.path.range(of: sensitive, options: .regularExpression) == nil else { return false }
            return target.scheme == scheme && target.host == host && target.port == source.port
                && target.user == nil && target.password == nil && target.path != source.path
        }
    }
    @Published var consoleEntries: [PCodeBrowserConsoleEntry] = []
    /// A page can log filled values after Resume or a back/forward cache restore.
    /// Keep its top-level host quiet in this tab, including same-document history entries.
    private var credentialHosts: Set<String> = []
    var suppressCredentialDiagnostics: Bool {
        guard let host = committedURL?.host?.lowercased() else { return !credentialHosts.isEmpty }
        return credentialHosts.contains(host)
    }

    func protectCredentialDiagnostics() {
        if let host = committedURL?.host?.lowercased() { credentialHosts.insert(host) }
    }
    /// When the current document committed; used to scope Fix-in-Project problems to this page.
    var documentCommittedAt: Date?
    /// The committed main-frame PDF, shown natively in PDFKit over the web view; nil otherwise.
    @Published var pdfDocument: PDFDocument?
    /// Set by the view showing `pdfDocument`, for selection reads.
    weak var pdfView: PDFView?
    /// Set by the pane: hands selected text to the agent. Nil where no agent can be asked.
    var onAskAgent: ((String) -> Void)?
    /// Bumped on every main-frame commit, so page reads that finish late are dropped.
    var documentSerial = 0
    /// Byte cap for native PDF viewing (overridable in tests).
    var pdfMaxBytes = PCodeBrowserPDF.maxBytes
    /// Main-frame response facts from `decidePolicyFor navigationResponse`, moved on commit.
    var pendingMainFrameResponse: PCodeBrowserPDF.ResponseInfo?
    var committedMainFrameResponse: PCodeBrowserPDF.ResponseInfo?
    var activity = PCodeBrowserDiagnostics() {
        didSet {
            guard activity.networkRevision != publishedNetworkRevision else { return }
            publishedNetworkRevision = activity.networkRevision
            let requests = activity.localRequests
            if requests != networkEntries { networkEntries = requests }
        }
    }
    private var publishedNetworkRevision = 0
    /// Local dev requests from `activity`, published so the drawer's Network tab updates live.
    @Published private(set) var networkEntries: [PCodeBrowserNetworkEntry] = []
    @Published var pageHasLoginForm = false
    /// Active WebAuthn passkey Safari-handoff banner for the current page.
    @Published var passkeyFallbackPrompt: PCodeBrowserPasskey.Prompt?
    /// Page keys that already showed a passkey banner in this document, for per-page rate limiting.
    var passkeyOfferedPageKeys: Set<String> = []
    /// Active print targets keyed by `WKWebView` (or `self` for native PDF) so printing in a
    /// tab and printing in an independent popup don't block each other.
    var activePrintTargets: Set<ObjectIdentifier> = []
    /// Windows currently presenting a print sheet for each target, so teardown / agent dismissal
    /// can close attached print sheets cleanly.
    var activePrintWindows: [ObjectIdentifier: NSWindow] = [:]
    /// Per-webView rate limiter / loop guard for page-initiated `window.print()` calls.
    var pagePrintGuards: [ObjectIdentifier: PCodeBrowserPrint.PagePrintGuard] = [:]
    /// True while any print sheet is active for this tab or its popups.
    var isPrinting: Bool { !activePrintTargets.isEmpty }

    var activeAgentBlockReasons: Set<AgentBlockReason> {
        var reasons = Set(agentBlocks.values.map(\.token.reason))
        if isPausedByUser { reasons.insert(.humanControl) }
        if isWaitingForHuman { reasons.insert(handoff?.kind == .login ? .authentication : .humanControl) }
        return reasons
    }

    var isAgentBlocked: Bool { settings.loginPaused || !agentBlocks.isEmpty || isWaitingForHuman || isPausedByUser }

    func isAgentBlocked(for reason: AgentBlockReason) -> Bool {
        activeAgentBlockReasons.contains(reason)
    }

    func hasAgentBlock(_ token: AgentBlockToken) -> Bool {
        agentBlocks[token.id] != nil
    }

    var isAuthBlocked: Bool { isAgentBlocked(for: .authentication) }

    var isPausedOrWaiting: Bool { isAgentBlocked }

    /// True when this tab itself is paused, waiting for human input, or holding a
    /// local block (handoff, auth control, extension popover, permission prompt, or
    /// a login boundary / Bitwarden sign-in owned by this tab). Unlike `isAgentBlocked`,
    /// another tab's global `settings.loginPaused` does not mark unrelated tabs paused
    /// in the sidebar or browser UI.
    var isLocallyPausedOrWaiting: Bool {
        !agentBlocks.isEmpty || isWaitingForHuman || isPausedByUser
            || settings.loginBoundary?.source === self
            || settings.isManualSignInSource(id)
    }

    /// Whether Reload/Stop has anything to act on: false on a blank New Tab that has never
    /// loaded (typing an address alone doesn't give Reload a page).
    var canReloadOrStop: Bool {
        !isClosed && (isLoading || deferredURL != nil || navigationError != nil
            || !currentURLString.isEmpty || _webView?.url != nil)
    }

    /// True when this tab is an untouched blank placeholder (no URL, navigation, or console state),
    /// so receiving transferred tabs can replace it instead of leaving a stray "New Tab" pill.
    var isPristineBlank: Bool {
        !isClosed
            && !isLoading && _webView?.isLoading != true && _webView?.url == nil
            && currentURLString.isEmpty
            && addressBarText.isEmpty
            && pageTitle.isEmpty
            && navigationError == nil
            && !canGoBack
            && !canGoForward
            && consoleEntries.isEmpty
            && !isLocallyPausedOrWaiting
            && !isAgentDriving
    }

    let downloads = PCodeBrowserDownloads()
    /// Tracks real user input (via AppKit event dispatch) per web view for download auto-save gating.
    var humanInputTracker: PCodeBrowserHumanInputTracker = .shared
    /// Window within which a real user gesture permits download auto-save (H1).
    static let humanInputAutoSaveWindow: TimeInterval = 5.0
    /// Cooldown after the last agent action or native agent input during which downloads prompt (H1 + M1).
    static let agentDownloadCooldown: TimeInterval = 5.0
    /// The find bar over this tab's page (`PCodeBrowserInteractions.swift`).
    let find = PCodeBrowserFindModel()
    var pendingUpload: UploadRequest?

    /// Set by `teardown()`. A closed tab refuses page work instead of rebuilding its WebView.
    private(set) var isClosed = false

    var humanContinuation: CheckedContinuation<String, Never>?
    var humanHandoffOwnerID: UUID?
    var pauseWaiters: [(ownerID: UUID?, cont: CheckedContinuation<Bool, Never>)] = []
    var agentActionLockHeld = false
    private(set) var agentAccessVersion = UUID()
    var agentActionRevoked = false
    var onAgentActionsDrained: (() -> Void)?

    /// Invalidate queued calls even if the user immediately shares this tab again.
    func revokeAgentAccess() {
        agentAccessVersion = UUID()
        guard agentActionLockHeld else { return }
        agentActionRevoked = true
        cancelUpload()
        if navigationContinuation != nil {
            _webView?.stopLoading()
            resolveNavigation(.failure(BrowserError.superseded))
        }
    }
    var agentActionLockWaiters: [CheckedContinuation<Void, Never>] = []
    var agentLastActionEnd: Date?
    /// Timestamps for H1/M1 download cooldown (never cleared by UI overlay linger/pause).
    var lastAgentActivityEndedAt: Date?
    var lastNativeAgentInputAt: Date?
    var agentControlTimer: Task<Void, Never>?
    var agentMarkTimer: Task<Void, Never>?
    var agentMarkSerial = 0

    /// Called on every committed main-frame document (any picker or fill status is stale),
    /// with the URL it committed at.
    var onDocumentCommitted: ((URL?) -> Void)?
    /// The URL of the main-frame document on screen: captured when WebKit commits it, so
    /// unlike `webView.url` it never shows a provisional navigation's URL. Same-document
    /// changes (`pushState`, fragments) keep the origin, which is all trust checks read.
    var committedURL: URL?
    /// Whether to look for a login form after each load (only when a password manager exists).
    var detectsLoginForms: () -> Bool = { false }
    /// Set by the store: opens a new tab of this tab's profile whose web view is built from
    /// the given WebKit configuration, and returns that web view. Unset (a tab outside a
    /// store) or returning nil, new-window requests fall back to in-pane or a popup window.
    var openInNewTab: ((WKWebViewConfiguration) -> WKWebView?)?
    /// Set by the store: the trusted-sites gate for a main-frame navigation to `url`, with the
    /// origin of the frame that started it (what an `about:blank` document inherits). Returns
    /// nil to allow it at once (no agent action running here, or the site is trusted), or a
    /// task that resolves to whether the user allowed it. Evaluated synchronously when
    /// WebKit asks, so "is an agent action running" is answered at that moment.
    var agentNavigationGate: ((_ url: URL, _ initiatorOrigin: URL?) -> Task<Bool, Never>?)?
    /// Set by the store: returns whether a cross-origin frame's origin URL is already approved for
    /// this tab/scope (Allow Once or approved page host) beyond static `settings.trust`.
    var isFrameOriginApproved: ((URL) -> Bool)?
    /// Set by the store: whether an agent action's scope is open on this tab. The scope
    /// outlasts the action itself until the page it set off settles.
    var isInAgentScope: () -> Bool = { false }
    /// Set by the store: verifies store-level agent access is still valid (used to revalidate
    /// screenshots after capture).
    var validateAgentAccess: (@MainActor () -> Bool)?
    /// Optional test hook overriding `WKWebView.takeSnapshot(configuration:)`.
    var screenshotCapturer: (@MainActor (WKWebView, WKSnapshotConfiguration) async throws -> NSImage)?
    /// Trusted-sites prompts still waiting for the user on this tab.
    var pendingNavigationChecks = 0

    var errorCount: Int {
        consoleEntries.reduce(0) { $0 + ($1.isError ? 1 : 0) }
    }

    /// Whether this tab's console drawer is open. Per tab and unsaved, so opening it for one
    /// tab leaves the other split side and other windows alone.
    @Published var isConsoleOpen = false
    /// Whether the open console drawer is filtered to errors only.
    @Published var consoleErrorsOnly = false
    /// Which pane the open drawer shows: Console or Network.
    @Published var drawerShowsNetwork = false
    /// Device viewport emulation (`PCodeBrowserViewport`): per tab and unsaved; nil fills the pane.
    @Published var viewport: PCodeBrowserViewport? {
        didSet { if viewport != oldValue, let view = _webView { applyViewportUserAgent(to: view) } }
    }
    /// The web view's page zoom, mirrored so the viewport frame (sized in points) can grow
    /// with it and keep the page's CSS size at the override. Set through `setPageZoom`.
    @Published var pageZoom: CGFloat = 1

    /// Title shown for a failed load: its host, else a compact address (e.g. filename for `file://`), else nil.
    var navigationErrorTitle: String? {
        guard let error = navigationError else { return nil }
        if !displayHost.isEmpty { return displayHost }
        let raw = error.url?.absoluteString ?? ""
        guard !raw.isEmpty else { return nil }
        let compact = PCodeBrowserAddressDisplay.compact(raw)
        return compact.isEmpty ? raw : compact
    }

    /// Sidebar title: the failed page's address while showing an error, else the page title,
    /// else the file name (untitled PDFs and other documents), else the host, else "New Tab".
    var displayTitle: String {
        if navigationError != nil {
            return navigationErrorTitle ?? "New Tab"
        }
        if !pageTitle.isEmpty { return pageTitle }
        if let fileName = Self.documentFileName(displayedURLString) { return fileName }
        if !displayHost.isEmpty { return displayHost }
        return "New Tab"
    }

    /// Extensions of documents WebKit shows without a page title (PDFs, office files, plain
    /// text). Web pages (`index.html`, `app.php`, `next.js`) aren't listed: an untitled page
    /// still reads better as its host.
    nonisolated static let titlelessDocumentExtensions: Set<String> = [
        "pdf", "epub", "ps", "rtf", "doc", "docx", "odt", "ppt", "pptx", "odp", "key",
        "xls", "xlsx", "ods", "numbers", "pages", "csv", "tsv", "txt", "md", "log",
    ]

    /// The decoded file name when the URL names a titleless document, e.g. `dummy.pdf` for
    /// `https://host/a/dummy.pdf?x=1`, so several untitled PDFs from one host stay
    /// distinguishable; nil for web pages, directories and bare hosts.
    nonisolated static func documentFileName(_ urlString: String) -> String? {
        guard let url = URL(string: urlString), url.scheme != nil, !url.hasDirectoryPath else { return nil }
        let name = url.lastPathComponent
        guard titlelessDocumentExtensions.contains(url.pathExtension.lowercased()) else { return nil }
        return name
    }

    var displayHost: String {
        URL(string: displayedURLString)?.host ?? ""
    }

    var _webView: WKWebView?
    weak var extensionPane: PCodeInspectorBrowserStore?
    weak var extensionWindow: AnyObject?
    var extensionView: WKWebView? { _webView }
    /// Held while the tab shows an extension's own page (`syncExtensionPageBlock`).
    var extensionPageBlock: AgentBlockToken?
    /// The `WKWebExtensionContext` whose configuration built this tab's web view, if any.
    /// Only such a web view gives an extension's pages their extension APIs.
    weak var extensionPageContext: AnyObject?
    /// Explicit flag tracking whether `_webView` was built from an extension context's
    /// `webViewConfiguration`. Survives `extensionPageContext` deallocating on unload/removal
    /// so leaving the page still swaps back to an ordinary web view.
    private(set) var isExtensionPageWebView = false
    /// Whether this tab has built its web view (tests check a closed tab never rebuilds one).
    var hasWebView: Bool { _webView != nil }
    private var messageProxy: ScriptMessageProxy?
    private var frameMessageProxy: ScriptMessageProxy?
    private var passkeyMessageProxy: ScriptMessageProxy?
    private var videoMessageProxy: ScriptMessageProxy?
    var contentBlockingSubscription: AnyCancellable?
    /// Swaps in a recompiled rule list (filter-list update, custom rules edit).
    var contentRuleListSubscription: AnyCancellable?
    var attachedContentRuleList: WKContentRuleList?
    var popupAttachedRuleLists: [ObjectIdentifier: WKContentRuleList] = [:]
    var popupPendingContentBlockingReload: Set<ObjectIdentifier> = []
    var lastDesiredContentBlocking = false
    var pendingContentBlockingReload = false
    /// Cap on how long `hydrate()` waits for the content-blocker rule list on a restored page (M5).
    var contentBlockingHoldTimeout: TimeInterval = 1.0
    /// Subframe documents the bridge registered, keyed by their per-document token.
    var registeredFrames: [String: RegisteredFrame] = [:]
    var frameRegistrationCount = 0
    var popups: [PCodeBrowserPopupWindow] = []
    /// `(sourceOrigin|scheme)` keys the user chose "Always allow" for on this tab.
    var allowedExternalApps: Set<String> = []
    /// External app prompts currently queued or showing, so duplicate triggers don't stack sheets.
    var pendingExternalAppKeys: Set<String> = []
    /// Serializes external-app confirmation sheets so different schemes never stack in AppKit.
    /// Camera/microphone prompts queue on the same chain.
    var lastExternalAppTask: Task<Void, Never>?
    /// Camera/microphone prompts queued or showing, each with every WebKit decision handler
    /// waiting on it, so a page asking repeatedly gets one sheet and one answer.
    var pendingMediaPrompts: [PendingMediaPrompt: MediaPromptWaiters] = [:]
    /// Whether the agent brought the tab's committed page up. Remembered grants don't apply
    /// there (the page asks the human instead), so the agent can't reach the camera by
    /// navigating to an always-allowed site and letting the page ask after its action ends.
    var committedPageByAgent = false
    /// Whether this tab was opened from an agent-committed page or during recent agent activity
    /// (e.g. unsized `window.open` / `target="_blank"`). Stays true until the user explicitly
    /// navigates the tab from chrome, keeping `committedPageByAgent` across initial loads.
    var openedByAgent = false
    /// `origin|devices` the user said Don't Allow to, per web view, until its next page commits.
    var deniedMediaRequests: [ObjectIdentifier: Set<String>] = [:]
    /// Optional test hook overriding the native camera/microphone sheet.
    var mediaPermissionPrompt: (@MainActor (_ origin: String, _ request: PCodeBrowserMediaRequest, _ canAlwaysAllow: Bool) async -> PCodeBrowserMediaChoice)?
    /// Whether macOS lets Pcode know the location, asked once a site may (test hook).
    var locationAuthorization: @MainActor () async -> Bool = { await PCodeBrowserLocationAuthorization.shared.authorize() }
    /// The origin the user allowed notifications for once, on the tab's current page.
    var notificationsAllowedOnPage: String?
    var notificationRateLimiter = PCodeBrowserNotificationRateLimiter()
    /// Hands a page notification to macOS (test hook).
    lazy var deliverWebNotification: @MainActor (PCodeBrowserNotificationContent, String) -> Void = { [weak self] content, origin in
        guard let self else { return }
        PCodeBrowserWebNotificationCenter.shared.post(content, origin: origin, from: self)
    }

    struct PendingMediaPrompt: Hashable {
        let view: ObjectIdentifier
        let key: String
    }

    /// WebKit decision handlers waiting on one prompt. A reference the prompt's task holds,
    /// so they're answered even if the tab goes away without `teardown()`; `answer` runs
    /// each at most once.
    @MainActor final class MediaPromptWaiters {
        private var handlers: [@MainActor @Sendable (WKPermissionDecision) -> Void]
        init(_ first: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void) { handlers = [first] }
        func add(_ handler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void) { handlers.append(handler) }
        func answer(_ decision: WKPermissionDecision) {
            let waiting = handlers
            handlers.removeAll()
            for handler in waiting { handler(decision) }
        }
    }

    /// Choice returned by an external-app confirmation prompt.
    struct ExternalAppChoice: Equatable, Sendable {
        var allow: Bool
        var alwaysAllow: Bool = false
    }

    /// Resolves the macOS application that handles an external URL scheme (`slack://`, etc.).
    var externalURLAppResolver: (URL) -> URL? = { NSWorkspace.shared.urlForApplication(toOpen: $0) }
    /// Opens an external app URL (or "Open in Default Browser" from a popup).
    /// Web links skip Pcode when it's the default browser, so "Open in Default
    /// Browser" doesn't reopen the page here under whichever session is selected.
    var externalURLOpener: (URL) -> Bool = { url in
        if PCodeBrowserLinkTarget.isWebLink(url), PCodeSystemURLHandler.isDefaultBrowser {
            return PCodeSystemURLHandler.openInOtherBrowser(url)
        }
        return NSWorkspace.shared.open(url)
    }
    /// Opens a URL explicitly in Safari (used by the WebAuthn passkey fallback).
    var safariURLOpener: (URL) -> Bool = { PCodeBrowserPasskey.openInSafari($0) }
    /// Optional test hook overriding web-page print sheet presentation.
    var printRequestHandler: (@MainActor (
        _ webView: WKWebView,
        _ frame: AnyObject?,
        _ jobTitle: String?,
        _ finish: @escaping @MainActor (Bool) -> Void
    ) -> Void)?
    /// Optional test hook overriding native-PDF print sheet presentation.
    var printPDFRequestHandler: (@MainActor (
        _ document: PDFDocument,
        _ jobTitle: String?,
        _ finish: @escaping @MainActor (Bool) -> Void
    ) -> Void)?
    /// Optional test hook overriding the native external-app confirmation sheet.
    var externalAppPrompt: (@MainActor (_ url: URL, _ appName: String, _ source: String, _ window: NSWindow?) async -> ExternalAppChoice)?
    /// Resolves a client certificate credential for mTLS challenges (e.g. Okta Device Trust).
    /// Runs off the main thread so Keychain IPC never stalls the UI.
    var clientCertificateResolver: @Sendable (_ host: String, _ distinguishedNames: [Data]?) -> URLCredential? = { host, dns in
        PCodeBrowserTab.defaultClientCertificateCredential(forHost: host, distinguishedNames: dns)
    }

    /// Active popup windows owned by this tab (exposed internally for tests).
    var openPopupWindows: [PCodeBrowserPopupWindow] { popups }
    var openPopupCount: Int { popups.count }
    var activeNavigation: WKNavigation?
    var navigationContinuation: CheckedContinuation<Result<Void, Error>, Never>?
    var navigationTimeoutTask: Task<Void, Never>?
    var activeAgentActions = 0
    var screenshotMaskDepth = 0
    private var titleObservation: NSKeyValueObservation?
    private var extensionAppearance: AnyCancellable?
    private var urlObservation: NSKeyValueObservation?
    /// Keep the destination store with the URL: agent control can change before a title arrives.
    private var recordedPage: (url: URL, store: PCodeBrowserHistory)?
    /// Whether the latest main-frame navigation WebKit asked about was decided while the
    /// agent was acting here. Its commit can land after the action returns, so it's judged
    /// at decision time to keep agent visits out of the user's history.
    var mainFrameNavigationByAgent = false
    /// Whether that navigation was one the user started from the chrome (`pendingUserLoad`).
    var mainFrameNavigationByUser = false

    /// A main-frame load the user started from the pane's chrome (address bar, suggestion,
    /// back/forward, reload) that WebKit hasn't asked about yet. It is never gated and is
    /// recorded in history even while an agent action runs on the tab.
    enum UserLoad {
        case load(URL)
        case backForward
        case reload
    }

    struct OpenDialog {
        let sheet: NSWindow
        let parent: NSWindow
        let webView: ObjectIdentifier?
    }

    /// JS dialogs and file pickers showing now, so they can be ended with a default answer.
    var openDialogs: [OpenDialog] = []
    /// Web views (this tab's and its popups') whose page the user stopped showing dialogs for.
    var suppressedDialogViews: Set<ObjectIdentifier> = []

    var pendingUserLoad: UserLoad?
    /// True while a user-initiated chrome load is still provisional (before commit/failure),
    /// so server redirects (301/302) stay marked as the user's rather than the agent's.
    var userLoadInFlight = false

    /// Whether the agent is acting on this tab right now.
    var agentIsActing: Bool { activeAgentActions > 0 || isInAgentScope() }

    func recordAgentActivityEnd() {
        lastAgentActivityEndedAt = downloads.now()
    }

    func recordNativeAgentInput() {
        let timestamp = downloads.now()
        lastNativeAgentInputAt = timestamp
        lastAgentActivityEndedAt = timestamp
    }

    /// True while the agent is acting or within `window` after the last agent action / native input.
    func hasRecentAgentActivity(within window: TimeInterval = PCodeBrowserTab.agentDownloadCooldown) -> Bool {
        if agentIsActing { return true }
        let currentTime = downloads.now()
        for timestamp in [lastAgentActivityEndedAt, lastNativeAgentInputAt].compactMap({ $0 }) {
            let elapsed = currentTime.timeIntervalSince(timestamp)
            if elapsed >= 0 && elapsed <= window { return true }
        }
        return false
    }

    /// Whether a download starting now was initiated by an agent action rather than the user.
    func isAgentTriggeredDownload(isMainFrame: Bool) -> Bool {
        if isMainFrame {
            return mainFrameNavigationByAgent || (agentIsActing && !mainFrameNavigationByUser)
        }
        return agentIsActing
    }

    /// Decides whether a download starting in `webView` was agent-triggered and whether auto-save
    /// (without a save panel) is permitted. Auto-save requires a recent real human gesture in
    /// `webView`, no recent agent activity (including native-input cooldown), and a user-committed page.
    func downloadPolicy(
        isMainFrame: Bool,
        in webView: WKWebView,
        popup: PCodeBrowserPopupWindow? = nil,
        popupMainFrameByAgent: Bool = false
    ) -> (triggeredByAgent: Bool, allowAutoSave: Bool) {
        let triggeredByAgent: Bool
        if popup != nil {
            triggeredByAgent = (isMainFrame && popupMainFrameByAgent) || hasRecentAgentActivity()
        } else {
            triggeredByAgent = isAgentTriggeredDownload(isMainFrame: isMainFrame) || hasRecentAgentActivity()
        }
        let pageByAgent = popup?.isAgentAssociated ?? committedPageByAgent
        let hasHumanGesture = humanInputTracker.hasRecentInput(
            in: webView,
            within: Self.humanInputAutoSaveWindow,
            now: downloads.now()
        )
        let allowAutoSave = !triggeredByAgent && !pageByAgent && hasHumanGesture
        return (triggeredByAgent, allowAutoSave)
    }

    init(
        dataStore: WKWebsiteDataStore = .default(),
        profileID: UUID? = nil,
        history: PCodeBrowserHistory? = nil,
        settings: PCodeBrowserSettingsStore? = nil,
        contentBlocker: PCodeBrowserContentBlocker? = nil,
        isPlaceholder: Bool = false
    ) {
        self.isPlaceholder = isPlaceholder
        self.dataStore = dataStore
        self.profileID = profileID
        self.history = history ?? .shared
        self.settings = settings ?? .shared
        self._contentBlocker = contentBlocker
        super.init()
        self.settings.browserTabs.add(self)
        self.downloads.list = self.settings.downloadList
        self.downloads.autoSaveEnabled = { [weak self] in
            self?.settings.autoSaveDownloads ?? true
        }
    }

    deinit {
        let tabID = id
        let settings = settings
        let cleanup: @MainActor () -> Void = {
            let ownsManual = settings.isManualSignInSource(tabID)
            let ownsBoundary = settings.loginBoundary?.sourceID == tabID
            guard ownsManual || ownsBoundary else { return }
            if #available(macOS 15.4, *), !settings.isBitwardenIsolated {
                PCodeBitwardenBrowser.shared.end(sourceID: tabID)
            }
            if settings.isManualSignInSource(tabID) {
                settings.setManualSignIn(false, source: tabID)
            }
            if let boundary = settings.loginBoundary, boundary.sourceID == tabID {
                boundary.stop()
            }
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated(cleanup)
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated(cleanup) }
        }
    }

    /// The profile history is kept under (`nil` is the built-in default).
    var historyProfileID: UUID { profileID ?? PCodeBrowserProfile.defaultID }

    /// Appended by WebKit to its default macOS User-Agent so Okta, Slack, and OAuth providers
    /// recognize a standard Safari engine instead of an unsupported embedded WebView.
    nonisolated static let safariUserAgentSuffix: String = {
        let plistURL = URL(fileURLWithPath: "/Applications/Safari.app/Contents/Info.plist")
        if let dict = NSDictionary(contentsOf: plistURL),
           let version = dict["CFBundleShortVersionString"] as? String,
           !version.isEmpty
        {
            return "Version/\(version) Safari/605.1.15"
        }
        return "Version/18.0 Safari/605.1.15"
    }()

    /// True for URLs with a scheme WebKit doesn't render itself (`slack://`, `com.okta.authenticator://`,
    /// `mailto:`, etc.) that should be handed off to macOS instead of failing with `-1002`.
    static func isExternalAppURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), !scheme.isEmpty else { return false }
        if PCodeBrowserExtensions.pageSchemes.contains(scheme) { return false }
        return !WKWebView.handlesURLScheme(scheme)
    }

    /// Looks up a matching client certificate identity in the macOS Keychain for an mTLS
    /// challenge (`NSURLAuthenticationMethodClientCertificate`). Checks macOS identity preferences
    /// first, then falls back to currently valid issuer-DN matching (preferring the latest
    /// expiration date) only when the server sent acceptable issuers.
    nonisolated static func defaultClientCertificateCredential(
        forHost host: String,
        distinguishedNames: [Data]?
    ) -> URLCredential? {
        let cfDNs = (distinguishedNames?.isEmpty == false) ? (distinguishedNames! as CFArray) : nil
        if !host.isEmpty {
            for uri in ["https://\(host)", host] {
                if let preferred = SecIdentityCopyPreferred(uri as CFString, nil, cfDNs) {
                    return URLCredential(identity: preferred, certificates: nil, persistence: .forSession)
                }
            }
        }
        guard let cfDNs else { return nil }
        let query: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecMatchIssuers as String: cfDNs,
            kSecMatchValidOnDate as String: kCFNull as Any,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let identities = result as? [SecIdentity],
              let best = identities.max(by: {
                  (certificateNotAfter($0) ?? .distantPast) < (certificateNotAfter($1) ?? .distantPast)
              })
        else {
            return nil
        }
        return URLCredential(identity: best, certificates: nil, persistence: .forSession)
    }

    nonisolated private static func certificateNotAfter(_ identity: SecIdentity) -> Date? {
        var cert: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &cert) == errSecSuccess, let cert else { return nil }
        let keys = [kSecOIDX509V1ValidityNotAfter] as CFArray
        guard let values = SecCertificateCopyValues(cert, keys, nil) as? [CFString: Any],
              let entry = values[kSecOIDX509V1ValidityNotAfter] as? [CFString: Any],
              let number = entry[kSecPropertyKeyValue] as? NSNumber
        else {
            return nil
        }
        return Date(timeIntervalSinceReferenceDate: number.doubleValue)
    }

    /// Lazily constructed so sessions that never open the Browser tab pay zero WebKit startup cost.
    /// A closed tab never builds a real one again (its profile's data store may be gone):
    /// a stray caller gets an unattached, non-persistent web view.
    var webView: WKWebView {
        if let existing = _webView {
            return existing
        }
        if isClosed {
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            return WKWebView(frame: .zero, configuration: config)
        }
        let view = makeWebView(WKWebViewConfiguration())
        if deferredURL != nil { hydrate() }
        return view
    }

    /// A restored page waiting for its first look: launching with many saved tabs must not
    /// start a WebKit process per tab. The URL shows in the sidebar and address bar and is
    /// saved as usual; the first read of `webView` (shown, or an agent action) loads it.
    var deferredURL: URL?

    /// Shows `url` as this tab's page without building a web view; it loads on first use.
    /// A tab that already has a web view loads it now.
    func openDeferred(_ url: URL) {
        guard !isClosed else { return }
        guard _webView == nil else { return open(url) }
        markUsed()
        clearAddressFocusRequest()
        clearNavigationError()
        unloadedInteractionState = nil
        currentURLString = url.absoluteString
        addressBarText = url.absoluteString
        deferredURL = url
    }

    /// Starts a restored tab's saved page loading, building its web view if needed. No-op otherwise.
    func hydrate() {
        guard deferredURL != nil else { return }
        guard _webView != nil else {
            _ = webView  // builds it and hydrates
            return
        }
        guard !holdForExtensions() else { return }
        loadDeferredURL()
    }

    /// A page whose web view was never built or was unloaded: it loads on first use.
    var isUnloaded: Bool { !isClosed && _webView == nil && deferredURL != nil }

    /// Set when this tab's page opened another tab with `window.open`, or was opened by one.
    /// Rebuilding either web view would cut that link (OAuth and payment popups report back
    /// through it), so such tabs aren't unloaded. Cleared with the web view.
    var hasWindowOpenerLink = false

    /// Back/forward list and scroll position saved by `unload()`, restored by the next load.
    private var unloadedInteractionState: Any?

    /// The page as WebKit shows it now: single-page apps change it with `pushState` without
    /// a navigation, so `currentURLString` can lag behind.
    private var liveURLString: String { _webView?.url?.absoluteString ?? currentURLString }

    /// Whether `unload()` would free this tab's web view now without losing anything
    /// the user or an agent is in the middle of. Never the page on screen (its web view
    /// is in a window), a page that's loading, playing, downloading or uploading, one
    /// with popups open, one an agent holds or that waits on the user, an extension or
    /// local page, or a PDF.
    var canUnload: Bool {
        guard !isClosed, let view = _webView, view.window == nil, deferredURL == nil,
              Self.unloadableURL(liveURLString) != nil, !hasWindowOpenerLink
        else { return false }
        return !isLoading && !view.isLoading && !isPlayingAudio && !isPictureInPictureActive
            && navigationError == nil
            && !agentActionLockHeld && !isAgentDriving && activeAgentActions == 0
            && !isLocallyPausedOrWaiting && !isWaitingForHuman && !isPausedByUser && handoff == nil
            && popups.isEmpty && !downloads.isActive && pendingUpload == nil
            && pendingMediaPrompts.isEmpty && humanContinuation == nil
            && pdfDocument == nil && !isExtensionPageWebView
    }

    /// Only ordinary web pages reload faithfully from their address alone.
    static func unloadableURL(_ string: String) -> URL? {
        guard let url = URL(string: string), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host?.isEmpty == false
        else { return nil }
        return url
    }

    /// Frees this tab's web view (and its WebKit content process) while keeping the tab,
    /// its title and address. The page reloads the next time it's shown or an agent uses it,
    /// like a restored tab. Returns whether it unloaded.
    @discardableResult
    func unload() -> Bool {
        guard canUnload, let url = Self.unloadableURL(liveURLString) else { return false }
        let state = _webView?.interactionState
        objectWillChange.send()
        detachWebView()
        cancelExtensionWait()
        // Extension windows drop the old view (and its observers) and pick up the new one.
        if #available(macOS 15.4, *) { extensionPane?.syncExtensionWindows() }
        unloadedInteractionState = state
        currentURLString = url.absoluteString
        addressBarText = url.absoluteString
        deferredURL = url
        return true
    }

    private func loadDeferredURL() {
        guard let url = deferredURL, let view = _webView, !isClosed else { return }
        deferredURL = nil
        if let state = unloadedInteractionState {
            // An unloaded tab comes back with its history and scroll position.
            unloadedInteractionState = nil
            // WebKit restores session state by going to its current back/forward item.
            pendingUserLoad = .backForward
            view.interactionState = state
            return
        }
        pendingUserLoad = .load(url)
        _ = view.load(URLRequest(url: url))
    }

    /// Set while a restored page waits for its profile's extensions (`holdForExtensions`).
    private(set) var extensionWait: Task<Void, Never>?

    /// A new page replaced the held one, or the tab closed.
    func cancelExtensionWait() {
        extensionWait?.cancel()
        extensionWait = nil
    }

    private func needsContentBlockingHold(for url: URL?) -> Bool {
        guard let url,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              settings.contentBlocking.shouldBlock(url: url),
              contentBlocker.compiledRuleList == nil
        else { return false }
        return true
    }

    /// Content scripts only reach pages loaded after their extension is, and content-blocking
    /// rules only block requests made after the rule list is attached, so the first page of a
    /// restored tab waits for the profile's extensions (at most `loadTimeout`) and for the
    /// content-blocker rule list (at most `contentBlockingHoldTimeout`, ~1s). Returns whether the
    /// load was held; it starts by itself afterwards (unless a new page replaced it).
    private func holdForExtensions() -> Bool {
        if extensionWait != nil { return true }
        let waitForContentBlocking = needsContentBlockingHold(for: deferredURL)
        var extHost: AnyObject?
        if #available(macOS 15.4, *),
           _webView?.configuration.webExtensionController != nil,
           let host = settings.extensionHost as? PCodeBrowserExtensionHost,
           host.isLoading(historyProfileID)
        {
            extHost = host
        }
        guard extHost != nil || waitForContentBlocking else { return false }
        let profileID = historyProfileID
        let blockerTimeout = contentBlockingHoldTimeout
        if waitForContentBlocking {
            contentBlocker.prepareIfNeeded()
        }
        extensionWait = Task { @MainActor [weak self, weak extHost] in
            if #available(macOS 15.4, *), let host = extHost as? PCodeBrowserExtensionHost {
                await host.waitUntilLoaded(profileID)
            }
            if waitForContentBlocking, let self, !Task.isCancelled, !self.isClosed,
               self.needsContentBlockingHold(for: self.deferredURL)
            {
                _ = await self.contentBlocker.waitUntilReady(timeout: blockerTimeout)
                if !Task.isCancelled, !self.isClosed,
                   self.contentBlocker.compiledRuleList != nil || self.contentBlocker.isLoading
                {
                    self.syncContentBlocking(for: self.deferredURL, reloadIfChanged: false)
                }
            }
            guard let self, !Task.isCancelled else { return }
            self.extensionWait = nil
            self.loadDeferredURL()
        }
        return true
    }

    /// Builds this tab's web view from the configuration WebKit handed to an opener's
    /// `createWebViewWith`, so the returned view stays linked to it (`window.open` gets a live
    /// handle and `window.opener` works). Nil if this tab already has a web view or is closed.
    func makeOpenedWebView(_ configuration: WKWebViewConfiguration) -> WKWebView? {
        guard _webView == nil, !isClosed else { return nil }
        return makeWebView(configuration)
    }

    /// Gives the configuration its profile's extension controller, if extensions are on.
    /// Returns whether extensions can run in this tab.
    private func attachWebExtensions(to config: WKWebViewConfiguration) -> Bool {
        guard #available(macOS 15.4, *) else { return false }
        if config.webExtensionController != nil { return true }
        guard let host = settings.extensionHost as? PCodeBrowserExtensionHost,
              let controller = host.controller(for: historyProfileID, dataStore: dataStore, owner: settings)
        else { return false }
        config.webExtensionController = controller
        return true
    }

    /// The extension context whose `webViewConfiguration` must back `url`, or nil for ordinary pages.
    func requiredExtensionContext(for url: URL) -> AnyObject? {
        guard #available(macOS 15.4, *), PCodeBrowserExtensions.isExtensionPage(url) else { return nil }
        let controller = _webView?.configuration.webExtensionController
            ?? (settings.extensionHost as? PCodeBrowserExtensionHost)?.controller(for: historyProfileID, dataStore: dataStore, owner: settings)
        return controller?.extensionContext(for: url)
    }

    /// True when the current web view can't load `url` because it transitions into or out of
    /// an extension's own pages (WebKit requires swapping web views across that boundary).
    func needsWebViewSwap(for url: URL) -> Bool {
        guard _webView != nil else { return false }
        let required = requiredExtensionContext(for: url)
        return required != nil
            ? (!isExtensionPageWebView || extensionPageContext !== required)
            : isExtensionPageWebView
    }

    /// Ensures `_webView` is configured for `url`, swapping between an ordinary web view and
    /// an extension context's `webViewConfiguration` when crossing that boundary.
    func prepareWebView(for url: URL) {
        guard !isClosed, !Self.isExternalAppURL(url), #available(macOS 15.4, *) else { return }
        let required = requiredExtensionContext(for: url)
        let extConfig = (required as? WKWebExtensionContext)?.webViewConfiguration
        let targetContext: AnyObject? = extConfig != nil ? required : nil
        let wantsExtensionView = extConfig != nil
        if _webView != nil {
            let needsSwap = wantsExtensionView
                ? (!isExtensionPageWebView || extensionPageContext !== targetContext)
                : isExtensionPageWebView
            guard needsSwap else {
                if isExtensionPageWebView { syncExtensionPageBlock(for: url) }
                return
            }
            detachWebView()
            extensionPageContext = targetContext
            isExtensionPageWebView = wantsExtensionView
            let config = extConfig ?? WKWebViewConfiguration()
            _ = makeWebView(config)
            if isExtensionPageWebView { syncExtensionPageBlock(for: url) }
            objectWillChange.send()
            (extensionWindow as? PCodeBrowserExtensionWindow)?.reobserve(self)
        } else if let extConfig, let targetContext {
            extensionPageContext = targetContext
            isExtensionPageWebView = true
            _ = makeWebView(extConfig)
            syncExtensionPageBlock(for: url)
        }
    }

    private func makeWebView(_ config: WKWebViewConfiguration) -> WKWebView {
        let isExtensionPageView = isExtensionPageWebView
        // Extension pages (including options and pop-out vaults) always use
        // vault storage. Only ordinary pages may reuse the site's cookies.
        config.websiteDataStore = isExtensionPageView ? settings.bitwardenStore ?? dataStore : dataStore
        // Keep the controller's extension runtime UA on extension-page tabs (so pop-outs and
        // onboarding pages match their background/popup), while ordinary web tabs stay Safari.
        if !isExtensionPageView {
            config.applicationNameForUserAgent = Self.safariUserAgentSuffix
        }
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        // Video players' fullscreen button and the Fullscreen API (`requestFullscreen`).
        config.preferences.isElementFullscreenEnabled = true
        // Native `<video>` PiP controls, right-click "Enter Picture in Picture", and `requestPictureInPicture()`.
        Self.enablePictureInPicture(on: config.preferences)
        // `getDisplayMedia` for screen sharing (Meet, Zoom, Loom).
        Self.enableScreenCapture(on: config.preferences)

        // Extension-page views stay free of Pcode's console/frame handlers and agent bridge
        // scripts, matching extension popups so vault/onboarding pages can't leak console output
        // or fetch metadata into tab diagnostics.
        if !isExtensionPageView && !settings.isBitwardenIsolated {
            let controller = WKUserContentController()
            let proxy = ScriptMessageProxy { [weak self] message in
                // WebKit delivers script messages on the main thread. The handler lives in the page
                // world, which every frame and every popup (they share this configuration) can
                // reach, so only this tab's own top document may log here.
                MainActor.assumeIsolated {
                    guard let self, !self.suppressCredentialDiagnostics, self.acceptsConsoleMessage(from: message), !self.isAuthBlocked else { return }
                    let body = message.body
                    let epoch = self.consoleEpoch
                    // Read now, while WebKit's view of the poster still matches this message.
                    let localDev = self.postsFromLocalDevPage(message)
                    Task { @MainActor [weak self] in
                        guard let self, epoch == self.consoleEpoch, !self.isAuthBlocked else { return }
                        self.handleConsoleMessage(body, localDev: localDev)
                    }
                }
            }
            self.messageProxy = proxy
            controller.add(proxy, name: Self.consoleHandlerName)

            // Registered in the agent world only, so page scripts can't post to it. WebKit delivers
            // script messages on the main thread.
            let frameProxy = ScriptMessageProxy { [weak self] message in
                MainActor.assumeIsolated {
                    self?.handleFrameMessage(message)
                }
            }
            self.frameMessageProxy = frameProxy
            controller.add(frameProxy, contentWorld: PCodeInspectorBrowserStore.agentWorld, name: Self.frameHandlerName)

            // Agent world (pages can't post or tamper), every frame: reports whether a frame has a
            // video worth offering Picture-in-Picture for.
            let videoProxy = ScriptMessageProxy { [weak self] message in
                MainActor.assumeIsolated { self?.handleVideoWatchMessage(message) }
            }
            self.videoMessageProxy = videoProxy
            controller.add(videoProxy, contentWorld: PCodeInspectorBrowserStore.agentWorld, name: PCodeBrowserVideoWatch.handlerName)
            controller.addUserScript(WKUserScript(
                source: PCodeBrowserVideoWatch.scriptJS,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false,
                in: PCodeInspectorBrowserStore.agentWorld
            ))

            let passkeyProxy = ScriptMessageProxy { [weak self] message in
                MainActor.assumeIsolated {
                    _ = self?.handlePasskeyScriptMessage(message)
                }
            }
            self.passkeyMessageProxy = passkeyProxy
            controller.add(passkeyProxy, name: PCodeBrowserPasskey.messageHandlerName)

            // Page-world hook: console output, uncaught errors, validation and fetch/XHR metadata.
            let consoleScript = WKUserScript(
                source: PCodeInspectorBrowserStore.consoleHookJS,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true,
                in: .page
            )
            controller.addUserScript(consoleScript)

            // Page-world passkey fallback observer: watches `navigator.credentials.create/get`
            // with `publicKey` without altering errors or breaking password fallbacks.
            controller.addUserScript(WKUserScript(
                source: PCodeBrowserPasskey.scriptJS,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false,
                in: .page
            ))

            // Extensions can write into fields without any event the bridge could see, so a tab
            // that runs them treats every editable value the agent didn't type as private.
            if attachWebExtensions(to: config) {
                controller.addUserScript(WKUserScript(
                    source: PCodeBrowserExtensions.privateValuesJS,
                    injectionTime: .atDocumentStart,
                    forMainFrameOnly: false,
                    in: PCodeInspectorBrowserStore.agentWorld
                ))
            }

            // Private content-world bridge: page scripts cannot see or tamper with DOM refs or tainting.
            // It also runs in subframes: embedded-login fill, and agent actions Swift routes to a
            // registered frame (`PCodeBrowserAgentReach`).
            controller.addUserScript(WKUserScript(
                source: PCodeBrowserAgentReach.shadowAccessJS,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false,
                in: PCodeInspectorBrowserStore.agentWorld
            ))
            let bridgeScript = WKUserScript(
                source: PCodeInspectorBrowserStore.agentBridgeJS,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false,
                in: PCodeInspectorBrowserStore.agentWorld
            )
            controller.addUserScript(bridgeScript)
            controller.addUserScript(WKUserScript(
                source: PCodeBrowserAgentReach.extensionJS,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false,
                in: PCodeInspectorBrowserStore.agentWorld
            ))

            // The user's page tools (link peek) get their own world, apart from the agent's.
            controller.addUserScript(WKUserScript(
                source: PCodeBrowserSelection.contextLinkTrackerJS,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true,
                in: PCodeBrowserSelection.world
            ))

            // `window.Notification`, which WKWebView doesn't provide on macOS.
            installWebNotifications(in: controller)

            config.userContentController = controller
        } else {
            _ = attachWebExtensions(to: config)
        }
        let view = PCodeBrowserWebView(frame: .zero, configuration: config)
        if isExtensionPageView {
            extensionAppearance = PCodeBrowserExtensions.followAppearance(view, changes: NSApp.publisher(for: \.effectiveAppearance))
        }
        humanInputTracker.installIfNeeded()
        view.browserTab = self
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = true
        view.allowsMagnification = true
        // "Inspect Element" in the context menu and Safari's Develop menu.
        view.isInspectable = !settings.isBitwardenIsolated
        titleObservation = view.observe(\.title, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.titleDidChange() }
        }
        urlObservation = view.observe(\.url, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.dismissPasskeyFallbackIfRouteChanged() }
        }
        self._webView = view
        setPageZoom(view.pageZoom, on: view) // a fresh view starts at 100%
        applyViewportUserAgent(to: view)
        if find.isVisible { find.webView = view }
        startAudioTracking(view)
        if !isExtensionPageView {
            setupContentBlocking()
        }
        if #available(macOS 15.4, *), config.webExtensionController != nil || extensionWindow != nil {
            extensionPane?.syncExtensionWindows()
        }
        return view
    }

    /// Cancel a pending navigation, resolve any handoff/pause waiters, close popups, and drop WebKit handlers.
    func teardown() {
        if #available(macOS 15.4, *), !settings.isBitwardenIsolated {
            PCodeBitwardenBrowser.shared.end(sourceID: id)
        }
        if settings.isManualSignInSource(id) {
            settings.setManualSignIn(false, source: id)
        }
        if settings.loginBoundary?.source === self { settings.loginBoundary?.stop() }
        settings.browserTabs.remove(self)
        resolveNavigation(.failure(BrowserError.cancelled))
        cancelUpload()
        dismissDialogs()
        suppressedDialogViews.removeAll()
        if let cont = humanContinuation {
            humanContinuation = nil
            humanHandoffOwnerID = nil
            cont.resume(returning: "cancelled")
        }
        let waiters = pauseWaiters
        pauseWaiters.removeAll()
        for entry in waiters {
            entry.cont.resume(returning: false)
        }
        agentBlocks.removeAll()
        extensionPageBlock = nil
        userPauseBlockToken = nil
        handoffBlockToken = nil
        userResumedWhileBlocked = false
        needsPostAuthCleanup = false
        pendingBridgeResetTask?.cancel()
        pendingBridgeResetTask = nil
        isWaitingForHuman = false
        isPausedByUser = false
        humanHandoffReason = nil
        let openPopups = popups
        popups.removeAll()
        for popup in openPopups {
            _contentBlocker?.unregister(owner: popup)
            humanInputTracker.clear(for: popup.webView)
            popup.teardown(closeWindow: true)
        }
        lastExternalAppTask?.cancel()
        lastExternalAppTask = nil
        allowedExternalApps.removeAll()
        pendingExternalAppKeys.removeAll()
        let mediaWaiters = Array(pendingMediaPrompts.values)
        pendingMediaPrompts.removeAll()
        deniedMediaRequests.removeAll()
        notificationsAllowedOnPage = nil
        for waiters in mediaWaiters { waiters.answer(.deny) }
        PCodeBrowserWebNotificationCenter.shared.cleanup(tabID: id)
        detachWebView()
        popupAttachedRuleLists.removeAll()
        popupPendingContentBlockingReload.removeAll()
        activePrintTargets.removeAll()
        activePrintWindows.removeAll()
        pagePrintGuards.removeAll()
        printRequestHandler = nil
        printPDFRequestHandler = nil
        activeAgentActions = 0
        isAgentDriving = false
        agentControlTimer?.cancel()
        agentMarkTimer?.cancel()
        agentLastActionEnd = nil
        lastAgentActivityEndedAt = nil
        lastNativeAgentInputAt = nil
        openedByAgent = false
        isFrameOriginApproved = nil
        agentControl = .none
        agentMark = nil
        screenshotMaskDepth = 0
        extensionPageContext = nil
        isExtensionPageWebView = false
        isClosed = true
        downloads.cancelAll()
        onDocumentCommitted = nil
        openInNewTab = nil
        validateAgentAccess = nil
        screenshotCapturer = nil
        pendingUserLoad = nil
        deferredURL = nil
        unloadedInteractionState = nil
        cancelExtensionWait()
        recordedPage = nil
        onAskAgent = nil
        pendingMainFrameResponse = nil
        committedMainFrameResponse = nil
        clearAddressFocusRequest()
        clearNavigationError()
        resetPageTools()
    }

    /// Detaches and cleans up `_webView` without closing the tab (used by teardown and
    /// when swapping web views across extension/ordinary page boundaries).
    private func detachWebView() {
        resolveNavigation(.failure(BrowserError.superseded))
        cancelUpload()
        if #available(macOS 15.4, *) {
            (extensionWindow as? PCodeBrowserExtensionWindow)?.dismissPopup(for: self)
        }
        extensionAppearance = nil
        titleObservation?.invalidate()
        titleObservation = nil
        urlObservation?.invalidate()
        urlObservation = nil
        stopAudioTracking()
        contentBlockingSubscription?.cancel()
        contentBlockingSubscription = nil
        contentRuleListSubscription?.cancel()
        contentRuleListSubscription = nil
        _contentBlocker?.unregister(owner: self)
        pendingContentBlockingReload = false
        let wasExtensionView = isExtensionPageWebView
        if let view = _webView {
            dismissDialogs(from: view)
            suppressedDialogViews.remove(ObjectIdentifier(view))
            pagePrintGuards[ObjectIdentifier(view)] = nil
            deniedMediaRequests[ObjectIdentifier(view)] = nil
            humanInputTracker.clear(for: view)
            view.stopLoading()
            view.navigationDelegate = nil
            view.uiDelegate = nil
            (view as? PCodeBrowserWebView)?.browserTab = nil
            // Dismisses both element fullscreen and Picture-in-Picture (`fullscreenState` stays
            // `.notInFullscreen` while PiP is active). Called after clearing delegates so teardown
            // never triggers re-entrant delegate callbacks.
            view.closeAllMediaPresentations(completionHandler: nil)
            if let ruleList = attachedContentRuleList {
                view.configuration.userContentController.remove(ruleList)
            }
            if messageProxy != nil {
                view.configuration.userContentController.removeScriptMessageHandler(forName: Self.consoleHandlerName)
            }
            if frameMessageProxy != nil {
                view.configuration.userContentController.removeScriptMessageHandler(
                    forName: Self.frameHandlerName,
                    contentWorld: PCodeInspectorBrowserStore.agentWorld
                )
            }
            if passkeyMessageProxy != nil {
                view.configuration.userContentController.removeScriptMessageHandler(
                    forName: PCodeBrowserPasskey.messageHandlerName
                )
            }
            if videoMessageProxy != nil {
                view.configuration.userContentController.removeScriptMessageHandler(
                    forName: PCodeBrowserVideoWatch.handlerName,
                    contentWorld: PCodeInspectorBrowserStore.agentWorld
                )
            }
            if !wasExtensionView {
                view.configuration.userContentController.removeScriptMessageHandler(
                    forName: Self.notificationHandlerName,
                    contentWorld: .page
                )
            }
            view.removeFromSuperview()
            _webView = nil
        }
        find.webView = nil
        committedURL = nil
        pendingMainFrameResponse = nil
        committedMainFrameResponse = nil
        userLoadInFlight = false
        canGoBack = false
        canGoForward = false
        isLoading = false
        clearAddressFocusRequest()
        clearNavigationError()
        resetPageTools()
        extensionPageContext = nil
        isExtensionPageWebView = false
        attachedContentRuleList = nil
        isContentBlockingActive = false
        lastDesiredContentBlocking = false
        isPictureInPictureActive = false
        clearPictureInPictureVideos()
        messageProxy = nil
        frameMessageProxy = nil
        passkeyMessageProxy = nil
        videoMessageProxy = nil
        registeredFrames.removeAll()
        hasWindowOpenerLink = false
    }

    // MARK: - User Chrome Controls

    /// Loads typed address-bar text (`addressBarText` unless given): a URL, or a search with
    /// the configured engine. Returns what it loaded, nil for blank input.
    @discardableResult
    func loadAddressBar(_ text: String? = nil) -> URL? {
        guard !isClosed, let url = settings.destination(for: text ?? addressBarText) else { return nil }
        clearAddressFocusRequest()
        open(url)
        return url
    }

    /// Loads a URL the user picked (an address-bar suggestion).
    func open(_ url: URL) {
        guard !isClosed else { return }
        markUsed()
        clearAddressFocusRequest()
        clearNavigationError()
        deferredURL = nil
        unloadedInteractionState = nil
        cancelExtensionWait()
        if PCodeBrowserExtensions.isExtensionPage(url) {
            syncExtensionPageBlock(for: url)
        }
        prepareWebView(for: url)
        addressBarText = url.absoluteString
        pendingUserLoad = .load(url)
        _ = webView.load(URLRequest(url: url))
    }

    /// The page to hand to the macOS default browser: the loaded `http(s)` page, if any.
    var defaultBrowserURL: URL? {
        guard !isClosed else { return nil }
        if let error = navigationError {
            guard let url = error.url, PCodeBrowserLinkTarget.isWebLink(url) else { return nil }
            return url
        }
        for candidate in [_webView?.url, URL(string: currentURLString)] {
            if let url = candidate, PCodeBrowserLinkTarget.isWebLink(url) {
                return url
            }
        }
        return nil
    }

    /// Opens this tab's page in the macOS default browser (the toolbar's escape hatch).
    @discardableResult
    func openInDefaultBrowser() -> Bool {
        guard let url = defaultBrowserURL else { return false }
        return externalURLOpener(url)
    }

    // MARK: - Helpers

    /// Console posts count only from the main frame of this tab's own web view: not from a
    /// subframe calling the page-world handler, and not from a popup sharing the configuration.
    func acceptsConsoleMessage(from message: WKScriptMessage) -> Bool {
        guard let view = _webView else { return false }
        return message.frameInfo.isMainFrame && message.webView === view
            && !credentialHosts.contains(message.frameInfo.securityOrigin.host.lowercased())
    }

    /// Whether request diagnostics from `message` may be relaxed for local development: both
    /// the posting frame's security origin (as WebKit reports it) and this tab's committed URL
    /// must be loopback. Never decided from anything the page put in the message.
    func postsFromLocalDevPage(_ message: WKScriptMessage) -> Bool {
        guard let view = _webView, message.webView === view else { return false }
        let origin = message.frameInfo.securityOrigin
        return Self.isLocalDevOrigin(protocol: origin.protocol, host: origin.host, pageURL: view.url)
    }

    /// Both the frame's security origin (`protocol`, `host`) and the page URL are loopback.
    static func isLocalDevOrigin(protocol scheme: String, host: String, pageURL: URL?) -> Bool {
        guard PCodeBrowserFixBrief.isLocalDevPage(pageURL), !host.isEmpty,
              !host.contains(where: { "/?#@[] ".contains($0) || $0.isNewline }) else { return false }
        let bracketed = host.contains(":") ? "[\(host)]" : host
        return PCodeBrowserFixBrief.isLocalDevPage(URL(string: "\(scheme)://\(bracketed)/"))
    }

    func diagnostics(_ action: String, params: [String: Any]) -> [String: Any] {
        activity.read(action, params: params)
    }

    private func handleConsoleMessage(_ body: Any, localDev: Bool = false) {
        guard !isAuthBlocked, !suppressCredentialDiagnostics, let dict = body as? [String: Any] else { return }
        if dict["kind"] != nil {
            if let failure = activity.receive(dict, localDev: localDev) {
                let display = PCodeBrowserDiagnostics.consoleDisplaySummary(for: dict)
                appendConsoleEntry(level: "network", message: failure, displayMessage: display)
            }
            return
        }
        guard let message = dict["message"] as? String else { return }
        let level = dict["level"] as? String ?? "log"
        activity.console(level)
        appendConsoleEntry(level: level, message: message)
    }

    func appendConsoleEntry(level: String, message: String, displayMessage: String? = nil) {
        guard !isAuthBlocked, !suppressCredentialDiagnostics else { return }
        let sanitize: (String) -> String = { raw in
            let sanitized = PCodeInspectorBrowserStore.sanitizeAgentText(raw)
            return sanitized.count > 1_000 ? String(sanitized.prefix(1_000)) + "…" : sanitized
        }
        let trimmed = sanitize(message)
        let trimmedDisplay = displayMessage.map(sanitize)
        consoleEntries.append(PCodeBrowserConsoleEntry(
            timestamp: Date(), level: level, message: trimmed, displayMessage: trimmedDisplay
        ))
        if consoleEntries.count > Self.maxConsoleEntries {
            consoleEntries.removeFirst(consoleEntries.count - Self.maxConsoleEntries)
        }
    }

    /// Records a committed main-frame document in the appropriate history.
    /// `url` is the web view's URL when WebKit reported the commit (read then, so a later
    /// navigation can't swap in another page). Its title usually arrives later
    /// (`titleDidChange`), so a revisit keeps the stored title until then.
    func recordCommittedPage(_ url: URL?, byAgent: Bool) {
        guard !settings.isBitwardenIsolated, !isClosed, !byAgent || settings.saveAgentHistory,
              let url, PCodeBrowserHistory.key(for: url) != nil else {
            recordedPage = nil
            return
        }
        let store = byAgent ? history.agentHistory : history
        recordedPage = (url, store)
        store.record(url: url, title: nil, profileID: historyProfileID)
        // The new document's title may already be in (its KVO hop can beat this one).
        updateRecordedTitle()
    }

    private func titleDidChange() {
        guard !isClosed, let webView = _webView else { return }
        pageTitle = webView.title ?? ""
        updateRecordedTitle()
    }

    /// Copies the page's current title onto its history entry. Delegate and KVO hops can
    /// arrive out of order, so it only applies while the web view still shows the recorded
    /// page: the next page's title never lands on the previous entry.
    func updateRecordedTitle() {
        guard !isClosed, let (url, store) = recordedPage, store === history || settings.saveAgentHistory,
              let webView = _webView, let current = webView.url,
              PCodeBrowserHistory.key(for: current) == PCodeBrowserHistory.key(for: url),
              let title = webView.title, !title.isEmpty else { return }
        store.updateTitle(title, for: url, profileID: historyProfileID)
    }

    func syncNavigationState() {
        guard let webView = _webView else { return }
        let url = webView.url?.absoluteString ?? ""
        if currentURLString != url {
            currentURLString = url
            if navigationError == nil {
                addressBarText = url
            }
        }
        pageTitle = webView.title ?? ""
        isLoading = webView.isLoading
        canGoBack = webView.canGoBack || hasPriorCommittedPage
        canGoForward = webView.canGoForward
        dismissPasskeyFallbackIfRouteChanged()
    }

    func resolveNavigation(_ result: Result<Void, Error>, matching navigation: WKNavigation? = nil) {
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
        case blockedByUser(String)

        var errorDescription: String? {
            switch self {
            case .timeout: return "Page load timed out."
            case .cancelled: return "Navigation cancelled."
            case .superseded: return "Navigation superseded by a newer request."
            case .contentProcessTerminated: return "Browser WebContent process terminated."
            case .blockedByUser(let host): return PCodeInspectorBrowserStore.blockedNavigationMessage(host)
            }
        }
    }

    /// Breaks the retain cycle between `WKUserContentController` and the tab.
    private final class ScriptMessageProxy: NSObject, WKScriptMessageHandler {
        private let onMessage: (WKScriptMessage) -> Void

        init(onMessage: @escaping (WKScriptMessage) -> Void) {
            self.onMessage = onMessage
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            onMessage(message)
        }
    }
}
