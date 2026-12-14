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
    private static let maxRegisteredFrames = 64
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
    /// Compiles and caches the built-in WebKit ad/tracker content rule list.
    let contentBlocker: PCodeBrowserContentBlocker
    /// True while the compiled content-blocker rule list is attached to this tab's web view.
    @Published private(set) var isContentBlockingActive: Bool = false
    /// Count of reloads triggered on this tab by content-blocking setting or allowlist toggles.
    private(set) var contentBlockingReloadCount = 0

    /// Only the store's lazy initial/replacement blank may be silently discarded.
    private(set) var isPlaceholder: Bool
    func markUsed() { isPlaceholder = false }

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
    /// True while a video in this tab's main web view is playing in Picture-in-Picture.
    @Published private(set) var isPictureInPictureActive: Bool = false
    /// True while an agent action runs on this tab (drives the tab/sidebar dot).
    @Published private(set) var isAgentDriving: Bool = false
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

    private struct AgentBlockEntry {
        let token: AgentBlockToken
        let ownerID: UUID?
    }

    /// Overlapping per-tab agent blocks. Every active entry blocks agent reads/actions.
    private var agentBlocks: [UUID: AgentBlockEntry] = [:]
    /// Token tracking `isPausedByUser` / `takeControl()`.
    private var userPauseBlockToken: AgentBlockToken?
    /// Token tracking `isWaitingForHuman` / `requestHumanHandoff(...)`.
    private var handoffBlockToken: AgentBlockToken?
    /// Token tracking `beginAuthControl(...)` / `ensureAuthBlock()` (Fill or auth-wall upgrade).
    private var authControlBlockToken: AgentBlockToken?
    /// True when the user explicitly clicked Resume while a non-user block (e.g. popover) remained open.
    private var userResumedWhileBlocked = false
    /// Set whenever an `.authentication` block was entered; cleared after post-auth cleanup on resume.
    private var needsPostAuthCleanup = false
    /// Monotonic epoch bumped on auth boundaries so in-flight console tasks from auth are dropped.
    private var consoleEpoch: UInt64 = 0
    /// Monotonic epoch bumped on every block enter/exit so screenshots discard if a transient block occurred mid-capture.
    private var agentBlockEpoch: UInt64 = 0
    /// Serializes post-auth JS bridge resets so the next agent action cannot race ahead of clearing refs.
    private var pendingBridgeResetTask: Task<Void, Never>?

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
    @Published private(set) var agentControl: PCodeBrowserAgentControl = .none
    /// The agent's current or just-finished element/page action, for the overlay's ring and caption.
    @Published private(set) var agentMark: PCodeBrowserAgentMark?
    @Published var humanHandoffReason: String?
    @Published private(set) var handoff: Handoff?

    struct Handoff {
        enum Kind: String { case manual, login, approval }
        let kind: Kind
        let nextStep: String?
        let highlighted: Bool
        let resumeOnNavigation: Bool
        var stillAllowed: @MainActor () -> Bool = { false }
        // The agent may offer this option. Only the user can arm it, once per request.
        fileprivate var armedAt: TimeInterval?
        fileprivate var destination: URL?
        fileprivate var committedNavigation: WKNavigation?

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
    @Published private(set) var consoleEntries: [PCodeBrowserConsoleEntry] = []
    /// The committed main-frame PDF, shown natively in PDFKit over the web view; nil otherwise.
    @Published private(set) var pdfDocument: PDFDocument?
    /// Set by the view showing `pdfDocument`, for selection reads.
    weak var pdfView: PDFView?
    /// Set by the pane: hands selected text to the agent. Nil where no agent can be asked.
    var onAskAgent: ((String) -> Void)?
    /// Bumped on every main-frame commit, so page reads that finish late are dropped.
    private var documentSerial = 0
    /// Byte cap for native PDF viewing (overridable in tests).
    var pdfMaxBytes = PCodeBrowserPDF.maxBytes
    /// Main-frame response facts from `decidePolicyFor navigationResponse`, moved on commit.
    private var pendingMainFrameResponse: PCodeBrowserPDF.ResponseInfo?
    private var committedMainFrameResponse: PCodeBrowserPDF.ResponseInfo?
    private var activity = PCodeBrowserDiagnostics()
    @Published var pageHasLoginForm = false

    var activeAgentBlockReasons: Set<AgentBlockReason> {
        var reasons = Set(agentBlocks.values.map(\.token.reason))
        if isPausedByUser { reasons.insert(.humanControl) }
        if isWaitingForHuman { reasons.insert(handoff?.kind == .login ? .authentication : .humanControl) }
        return reasons
    }

    var isAgentBlocked: Bool { !agentBlocks.isEmpty || isWaitingForHuman || isPausedByUser }

    func isAgentBlocked(for reason: AgentBlockReason) -> Bool {
        activeAgentBlockReasons.contains(reason)
    }

    var isAuthBlocked: Bool { isAgentBlocked(for: .authentication) }

    var isPausedOrWaiting: Bool { isAgentBlocked }

    /// True when this tab is an untouched blank placeholder (no URL, navigation, or console state),
    /// so receiving transferred tabs can replace it instead of leaving a stray "New Tab" pill.
    var isPristineBlank: Bool {
        !isClosed
            && !isLoading && _webView?.isLoading != true && _webView?.url == nil
            && currentURLString.isEmpty
            && addressBarText.isEmpty
            && pageTitle.isEmpty
            && !canGoBack
            && !canGoForward
            && consoleEntries.isEmpty
            && !isPausedOrWaiting
            && !isAgentDriving
    }

    let downloads = PCodeBrowserDownloads()
    /// The find bar over this tab's page (`PCodeBrowserInteractions.swift`).
    let find = PCodeBrowserFindModel()
    private var pendingUpload: UploadRequest?

    /// Set by `teardown()`. A closed tab refuses page work instead of rebuilding its WebView.
    private(set) var isClosed = false

    private var humanContinuation: CheckedContinuation<String, Never>?
    private var humanHandoffOwnerID: UUID?
    private var pauseWaiters: [(ownerID: UUID?, cont: CheckedContinuation<Bool, Never>)] = []
    private(set) var agentActionLockHeld = false
    private(set) var agentAccessVersion = UUID()
    private(set) var agentActionRevoked = false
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
    private var agentActionLockWaiters: [CheckedContinuation<Void, Never>] = []
    private var agentLastActionEnd: Date?
    private var agentControlTimer: Task<Void, Never>?
    private var agentMarkTimer: Task<Void, Never>?
    private var agentMarkSerial = 0

    /// Called on every committed main-frame document (any picker or fill status is stale),
    /// with the URL it committed at.
    var onDocumentCommitted: ((URL?) -> Void)?
    /// The URL of the main-frame document on screen: captured when WebKit commits it, so
    /// unlike `webView.url` it never shows a provisional navigation's URL. Same-document
    /// changes (`pushState`, fragments) keep the origin, which is all trust checks read.
    private(set) var committedURL: URL?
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
    /// Set by the store: whether an agent action's scope is open on this tab. The scope
    /// outlasts the action itself until the page it set off settles.
    var isInAgentScope: () -> Bool = { false }
    /// Set by the store: verifies store-level agent access is still valid (used to revalidate
    /// screenshots after capture).
    var validateAgentAccess: (@MainActor () -> Bool)?
    /// Optional test hook overriding `WKWebView.takeSnapshot(configuration:)`.
    var screenshotCapturer: (@MainActor (WKWebView, WKSnapshotConfiguration) async throws -> NSImage)?
    /// Trusted-sites prompts still waiting for the user on this tab.
    private(set) var pendingNavigationChecks = 0

    var errorCount: Int {
        consoleEntries.reduce(0) { $0 + ($1.isError ? 1 : 0) }
    }

    /// Whether this tab's console drawer is open. Per tab and unsaved, so opening it for one
    /// tab leaves the other split side and other windows alone.
    @Published var isConsoleOpen = false
    /// Whether the open console drawer is filtered to errors only.
    @Published var consoleErrorsOnly = false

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
    weak var extensionPane: PCodeInspectorBrowserStore?
    weak var extensionWindow: AnyObject?
    var extensionView: WKWebView? { _webView }
    /// Whether this tab has built its web view (tests check a closed tab never rebuilds one).
    var hasWebView: Bool { _webView != nil }
    private var messageProxy: ScriptMessageProxy?
    private var frameMessageProxy: ScriptMessageProxy?
    private var contentBlockingSubscription: AnyCancellable?
    private var attachedContentRuleList: WKContentRuleList?
    private var popupAttachedRuleLists: [ObjectIdentifier: WKContentRuleList] = [:]
    private var lastDesiredContentBlocking = false
    private var pendingContentBlockingReload = false
    /// Subframe documents the bridge registered, keyed by their per-document token.
    private var registeredFrames: [String: RegisteredFrame] = [:]
    private var frameRegistrationCount = 0
    private var popups: [PCodeBrowserPopupWindow] = []
    /// `(sourceOrigin|scheme)` keys the user chose "Always allow" for on this tab.
    private var allowedExternalApps: Set<String> = []
    /// External app prompts currently queued or showing, so duplicate triggers don't stack sheets.
    private var pendingExternalAppKeys: Set<String> = []
    /// Serializes external-app confirmation sheets so different schemes never stack in AppKit.
    /// Camera/microphone prompts queue on the same chain.
    private var lastExternalAppTask: Task<Void, Never>?
    /// Camera/microphone prompts queued or showing, each with every WebKit decision handler
    /// waiting on it, so a page asking repeatedly gets one sheet and one answer.
    private var pendingMediaPrompts: [PendingMediaPrompt: MediaPromptWaiters] = [:]
    /// Whether the agent brought the tab's committed page up. Remembered grants don't apply
    /// there (the page asks the human instead), so the agent can't reach the camera by
    /// navigating to an always-allowed site and letting the page ask after its action ends.
    private var committedPageByAgent = false
    /// `origin|devices` the user said Don't Allow to, per web view, until its next page commits.
    private var deniedMediaRequests: [ObjectIdentifier: Set<String>] = [:]
    /// Optional test hook overriding the native camera/microphone sheet.
    var mediaPermissionPrompt: (@MainActor (_ origin: String, _ request: PCodeBrowserMediaRequest, _ canAlwaysAllow: Bool) async -> PCodeBrowserMediaChoice)?

    private struct PendingMediaPrompt: Hashable {
        let view: ObjectIdentifier
        let key: String
    }

    /// WebKit decision handlers waiting on one prompt. A reference the prompt's task holds,
    /// so they're answered even if the tab goes away without `teardown()`; `answer` runs
    /// each at most once.
    @MainActor private final class MediaPromptWaiters {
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
    var externalURLOpener: (URL) -> Bool = { NSWorkspace.shared.open($0) }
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
    private var activeNavigation: WKNavigation?
    private var navigationContinuation: CheckedContinuation<Result<Void, Error>, Never>?
    private var navigationTimeoutTask: Task<Void, Never>?
    private var activeAgentActions = 0
    private var screenshotMaskDepth = 0
    private var titleObservation: NSKeyValueObservation?
    /// The last committed http(s) page recorded in `history`, for titles that arrive later.
    private var recordedURL: URL?
    /// Whether the latest main-frame navigation WebKit asked about was decided while the
    /// agent was acting here. Its commit can land after the action returns, so it's judged
    /// at decision time; history only keeps pages the user went to.
    private var mainFrameNavigationByAgent = false
    /// Whether that navigation was one the user started from the chrome (`pendingUserLoad`).
    private var mainFrameNavigationByUser = false

    /// A main-frame load the user started from the pane's chrome (address bar, suggestion,
    /// back/forward, reload) that WebKit hasn't asked about yet. It is never gated and is
    /// recorded in history even while an agent action runs on the tab.
    private enum UserLoad {
        case load(URL)
        case backForward
        case reload
    }

    private struct OpenDialog {
        let sheet: NSWindow
        let parent: NSWindow
        let webView: ObjectIdentifier?
    }

    /// JS dialogs and file pickers showing now, so they can be ended with a default answer.
    private var openDialogs: [OpenDialog] = []
    /// Web views (this tab's and its popups') whose page the user stopped showing dialogs for.
    private var suppressedDialogViews: Set<ObjectIdentifier> = []

    private var pendingUserLoad: UserLoad?
    /// True while a user-initiated chrome load is still provisional (before commit/failure),
    /// so server redirects (301/302) stay marked as the user's rather than the agent's.
    private var userLoadInFlight = false

    /// Whether the agent is acting on this tab right now.
    fileprivate var agentIsActing: Bool { activeAgentActions > 0 || isInAgentScope() }

    /// Whether a download starting now was initiated by an agent action rather than the user.
    private func isAgentTriggeredDownload(isMainFrame: Bool) -> Bool {
        if isMainFrame {
            return mainFrameNavigationByAgent || (agentIsActing && !mainFrameNavigationByUser)
        }
        return agentIsActing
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
        self.contentBlocker = contentBlocker ?? .shared
        super.init()
        self.downloads.autoSaveEnabled = { [weak self] in
            self?.settings.autoSaveDownloads ?? true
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
    private(set) var deferredURL: URL?

    /// Shows `url` as this tab's page without building a web view; it loads on first use.
    /// A tab that already has a web view loads it now.
    func openDeferred(_ url: URL) {
        guard !isClosed else { return }
        guard _webView == nil else { return open(url) }
        markUsed()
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

    private func loadDeferredURL() {
        guard let url = deferredURL, let view = _webView, !isClosed else { return }
        deferredURL = nil
        pendingUserLoad = .load(url)
        _ = view.load(URLRequest(url: url))
    }

    /// Set while a restored page waits for its profile's extensions (`holdForExtensions`).
    private(set) var extensionWait: Task<Void, Never>?

    /// A new page replaced the held one, or the tab closed.
    private func cancelExtensionWait() {
        extensionWait?.cancel()
        extensionWait = nil
    }

    /// Content scripts only reach pages loaded after their extension is, so the first page of
    /// a restored tab waits for the profile's extensions, at most `loadTimeout`. Returns whether
    /// the load was held; it starts by itself afterwards (unless a new page replaced it).
    private func holdForExtensions() -> Bool {
        if extensionWait != nil { return true }
        guard #available(macOS 15.4, *),
              _webView?.configuration.webExtensionController != nil,
              let host = settings.extensionHost as? PCodeBrowserExtensionHost,
              host.isLoading(historyProfileID) else { return false }
        let profileID = historyProfileID
        extensionWait = Task { @MainActor [weak self, weak host] in
            await host?.waitUntilLoaded(profileID)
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
        guard #available(macOS 15.4, *),
              let host = settings.extensionHost as? PCodeBrowserExtensionHost,
              let controller = host.controller(for: historyProfileID, dataStore: dataStore)
        else { return false }
        config.webExtensionController = controller
        return true
    }

    private func makeWebView(_ config: WKWebViewConfiguration) -> WKWebView {
        config.websiteDataStore = dataStore
        config.applicationNameForUserAgent = Self.safariUserAgentSuffix
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        // Video players' fullscreen button and the Fullscreen API (`requestFullscreen`).
        config.preferences.isElementFullscreenEnabled = true
        // Native `<video>` PiP controls, right-click "Enter Picture in Picture", and `requestPictureInPicture()`.
        Self.enablePictureInPicture(on: config.preferences)

        let controller = WKUserContentController()
        let proxy = ScriptMessageProxy { [weak self] message in
            // WebKit delivers script messages on the main thread. The handler lives in the page
            // world, which every frame and every popup (they share this configuration) can
            // reach, so only this tab's own top document may log here.
            MainActor.assumeIsolated {
                guard let self, self.acceptsConsoleMessage(from: message), !self.isAuthBlocked else { return }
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

        // Page-world hook: console output, uncaught errors, validation and fetch/XHR metadata.
        let consoleScript = WKUserScript(
            source: PCodeInspectorBrowserStore.consoleHookJS,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            in: .page
        )
        controller.addUserScript(consoleScript)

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
        // It also runs in subframes, for embedded-login fill only (agent actions stay main-frame).
        let bridgeScript = WKUserScript(
            source: PCodeInspectorBrowserStore.agentBridgeJS,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false,
            in: PCodeInspectorBrowserStore.agentWorld
        )
        controller.addUserScript(bridgeScript)

        // The user's page tools (link peek) get their own world, apart from the agent's.
        controller.addUserScript(WKUserScript(
            source: PCodeBrowserSelection.contextLinkTrackerJS,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            in: PCodeBrowserSelection.world
        ))

        config.userContentController = controller

        let view = PCodeBrowserWebView(frame: .zero, configuration: config)
        view.browserTab = self
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = true
        view.allowsMagnification = true
        // "Inspect Element" in the context menu and Safari's Develop menu.
        view.isInspectable = true
        titleObservation = view.observe(\.title, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.titleDidChange() }
        }
        self._webView = view
        setupContentBlocking()
        if #available(macOS 15.4, *), config.webExtensionController != nil {
            extensionPane?.syncExtensionWindows()
        }
        return view
    }

    /// Cancel a pending navigation, resolve any handoff/pause waiters, close popups, and drop WebKit handlers.
    func teardown() {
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
            popup.teardown(closeWindow: true)
        }
        lastExternalAppTask?.cancel()
        lastExternalAppTask = nil
        allowedExternalApps.removeAll()
        pendingExternalAppKeys.removeAll()
        let mediaWaiters = Array(pendingMediaPrompts.values)
        pendingMediaPrompts.removeAll()
        deniedMediaRequests.removeAll()
        for waiters in mediaWaiters { waiters.answer(.deny) }
        titleObservation?.invalidate()
        titleObservation = nil
        contentBlockingSubscription?.cancel()
        contentBlockingSubscription = nil
        contentBlocker.unregister(owner: self)
        pendingContentBlockingReload = false
        if let view = _webView {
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
            view.configuration.userContentController.removeScriptMessageHandler(forName: Self.consoleHandlerName)
            view.configuration.userContentController.removeScriptMessageHandler(
                forName: Self.frameHandlerName,
                contentWorld: PCodeInspectorBrowserStore.agentWorld
            )
            view.removeFromSuperview()
            _webView = nil
        }
        attachedContentRuleList = nil
        popupAttachedRuleLists.removeAll()
        isContentBlockingActive = false
        lastDesiredContentBlocking = false
        isPictureInPictureActive = false
        messageProxy = nil
        frameMessageProxy = nil
        registeredFrames.removeAll()
        activeAgentActions = 0
        isAgentDriving = false
        agentControlTimer?.cancel()
        agentMarkTimer?.cancel()
        agentLastActionEnd = nil
        agentControl = .none
        agentMark = nil
        screenshotMaskDepth = 0
        isClosed = true
        downloads.cancelAll()
        onDocumentCommitted = nil
        openInNewTab = nil
        validateAgentAccess = nil
        screenshotCapturer = nil
        pendingUserLoad = nil
        deferredURL = nil
        cancelExtensionWait()
        recordedURL = nil
        onAskAgent = nil
        pendingMainFrameResponse = nil
        committedMainFrameResponse = nil
        resetPageTools()
    }

    // MARK: - PDF and Ask Agent

    /// Whether "Ask Agent About Selection" can go anywhere from this tab.
    var canAskAgent: Bool { !isClosed && onAskAgent != nil }

    /// A new document (or a closed tab): the PDF overlay belongs to the old one.
    private func resetPageTools() {
        documentSerial += 1
        if pdfDocument != nil { pdfDocument = nil }
        if pdfView != nil { pdfView = nil }
    }

    /// The text the user selected on screen: in the PDF or the page.
    func selectedText() async -> String? {
        guard !isClosed else { return nil }
        if pdfDocument != nil {
            return PCodeBrowserSelection.normalized(pdfView?.currentSelection?.string)
        }
        guard let view = _webView else { return nil }
        let raw = await PCodeBrowserSelection.run(PCodeBrowserSelection.selectedTextJS, in: view)
        return PCodeBrowserSelection.normalized(raw as? String)
    }

    /// Sends the current selection to the agent. False when there is none or no agent to ask.
    @discardableResult
    func askAgentAboutSelection() async -> Bool {
        guard canAskAgent else { return false }
        return askAgent(about: await selectedText())
    }

    /// Sends `text` (already selected by the caller) to the agent.
    @discardableResult
    func askAgent(about text: String?) -> Bool {
        guard canAskAgent, let onAskAgent, let text = PCodeBrowserSelection.normalized(text) else { return false }
        onAskAgent(text)
        return true
    }

    // MARK: Picture-in-Picture

    /// Enables macOS Picture-in-Picture on `preferences`. `WKWebViewConfiguration.allowsPictureInPictureMediaPlayback`
    /// is iOS-only in the public SDK; on macOS WebKit gates HTML5 video PiP behind the private
    /// `WKPreferences._allowsPictureInPictureMediaPlayback` preference, which defaults to `false`.
    static func enablePictureInPicture(on preferences: WKPreferences) {
        let selector = NSSelectorFromString("_setAllowsPictureInPictureMediaPlayback:")
        guard preferences.responds(to: selector),
              let imp = preferences.method(for: selector)
        else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, ObjCBool) -> Void
        unsafeBitCast(imp, to: Setter.self)(preferences, selector, true)
    }

    static func allowsPictureInPicture(on preferences: WKPreferences) -> Bool {
        let selector = NSSelectorFromString("_allowsPictureInPictureMediaPlayback")
        guard preferences.responds(to: selector),
              let imp = preferences.method(for: selector)
        else { return false }
        typealias Getter = @convention(c) (AnyObject, Selector) -> ObjCBool
        return unsafeBitCast(imp, to: Getter.self)(preferences, selector).boolValue
    }

    private static func canToggleNativePictureInPicture(in view: WKWebView) -> Bool {
        let selector = NSSelectorFromString("_canTogglePictureInPicture")
        guard view.responds(to: selector),
              let imp = view.method(for: selector)
        else { return false }
        typealias Getter = @convention(c) (AnyObject, Selector) -> ObjCBool
        return unsafeBitCast(imp, to: Getter.self)(view, selector).boolValue
    }

    private static func toggleNativePictureInPicture(in view: WKWebView) {
        let selector = NSSelectorFromString("_togglePictureInPicture")
        guard view.responds(to: selector),
              let imp = view.method(for: selector)
        else { return }
        typealias Action = @convention(c) (AnyObject, Selector) -> Void
        unsafeBitCast(imp, to: Action.self)(view, selector)
    }

    private static let togglePictureInPictureJS = """
        return await (async () => {
          const videos = [];
          const docs = [];
          const visited = new Set();
          const walk = (root) => {
            if (!root || visited.has(root)) return;
            visited.add(root);
            if (root.nodeType === 9) docs.push(root);
            const elements = root.querySelectorAll ? root.querySelectorAll('*') : [];
            for (const el of elements) {
              const name = el.localName;
              if (name === 'video') videos.push(el);
              if (el.shadowRoot) walk(el.shadowRoot);
              if (name === 'iframe') {
                try {
                  if (el.contentDocument) walk(el.contentDocument);
                } catch (_) {}
              }
            }
          };
          walk(document);
          for (const doc of docs) {
            if (doc.pictureInPictureElement && typeof doc.exitPictureInPicture === 'function') {
              try {
                await doc.exitPictureInPicture();
                return true;
              } catch (_) {}
            }
          }
          for (const v of videos) {
            if (v.webkitPresentationMode === 'picture-in-picture'
                && typeof v.webkitSetPresentationMode === 'function') {
              try {
                v.webkitSetPresentationMode('inline');
                return true;
              } catch (_) {}
            }
          }
          const metrics = (v) => {
            const r = v.getBoundingClientRect();
            const rendered = Math.max(0, r.width) * Math.max(0, r.height);
            const win = v.ownerDocument && v.ownerDocument.defaultView;
            const style = win ? win.getComputedStyle(v) : null;
            const visible = rendered > 0
              && (!style || (style.display !== 'none'
                && style.visibility !== 'hidden'
                && parseFloat(style.opacity || '1') > 0));
            return {
              playing: (!v.paused && !v.ended) ? 1 : 0,
              visible: visible ? 1 : 0,
              area: visible ? rendered : (v.videoWidth * v.videoHeight),
            };
          };
          const candidates = videos
            .filter((v) => v.readyState >= 1 && v.videoWidth > 0 && v.videoHeight > 0 && !v.disablePictureInPicture)
            .map((v) => ({ v, m: metrics(v) }))
            .sort((a, b) => {
              if (a.m.playing !== b.m.playing) return b.m.playing - a.m.playing;
              if (a.m.visible !== b.m.visible) return b.m.visible - a.m.visible;
              return b.m.area - a.m.area;
            })
            .map((entry) => entry.v);
          for (const v of candidates) {
            if (typeof v.requestPictureInPicture === 'function') {
              try {
                await v.requestPictureInPicture();
                return true;
              } catch (_) {
                continue;
              }
            }
            if (typeof v.webkitSupportsPresentationMode === 'function'
                && v.webkitSupportsPresentationMode('picture-in-picture')
                && typeof v.webkitSetPresentationMode === 'function') {
              try {
                v.webkitSetPresentationMode('picture-in-picture');
                return true;
              } catch (_) {}
            }
          }
          return false;
        })();
        """

    /// Toggles Picture-in-Picture on this tab's active video (exiting if active, or entering on
    /// WebKit's active media element / best video element). Returns false when no video can enter PiP.
    @discardableResult
    func togglePictureInPicture() async -> Bool {
        guard let view = loadedWebView, pdfDocument == nil else { return false }
        if isPictureInPictureActive {
            view.closeAllMediaPresentations(completionHandler: nil)
            return true
        }
        if Self.canToggleNativePictureInPicture(in: view) {
            Self.toggleNativePictureInPicture(in: view)
            return true
        }
        return (await PCodeBrowserSelection.run(Self.togglePictureInPictureJS, in: view) as? Bool) ?? false
    }

    /// After a main-frame load: when it is a PDF, read its cached bytes and show them in PDFKit.
    /// Anything that can't be shown natively (too large, uncached, locked, unreadable) stays in WebKit.
    private func loadNativePDFIfNeeded(_ view: WKWebView) async {
        guard !isClosed, pdfDocument == nil, view === _webView, let url = view.url else { return }
        let maxBytes = pdfMaxBytes
        if let response = committedMainFrameResponse {
            guard response.isPDF else { return }
            if response.expectedContentLength > Int64(maxBytes) { return }
        }
        let serial = documentSerial
        let data: Data?
        if url.isFileURL {
            data = await PCodeBrowserPDF.localData(at: url, maxBytes: maxBytes)
        } else {
            let raw = await PCodeBrowserSelection.run(
                PCodeBrowserPDF.loadJS, in: view, arguments: ["maxBytes": maxBytes])
            data = (raw as? String).flatMap { PCodeBrowserPDF.decodeBase64($0, maxBytes: maxBytes) }
        }
        guard serial == documentSerial, !isClosed, view.url == url, let data,
              let document = PCodeBrowserPDF.document(from: data, maxBytes: maxBytes)
        else { return }
        pdfDocument = document
    }

    // MARK: - User Chrome Controls

    /// Loads typed address-bar text (`addressBarText` unless given): a URL, or a search with
    /// the configured engine. Returns what it loaded, nil for blank input.
    @discardableResult
    func loadAddressBar(_ text: String? = nil) -> URL? {
        guard !isClosed, let url = settings.destination(for: text ?? addressBarText) else { return nil }
        open(url)
        return url
    }

    /// Loads a URL the user picked (an address-bar suggestion).
    func open(_ url: URL) {
        guard !isClosed else { return }
        markUsed()
        deferredURL = nil
        cancelExtensionWait()
        addressBarText = url.absoluteString
        pendingUserLoad = .load(url)
        _ = webView.load(URLRequest(url: url))
    }

    /// The page to hand to the macOS default browser: the loaded `http(s)` page, if any.
    var defaultBrowserURL: URL? {
        guard !isClosed, let url = _webView?.url ?? URL(string: currentURLString),
              PCodeBrowserLinkTarget.isWebLink(url)
        else { return nil }
        return url
    }

    /// Opens this tab's page in the macOS default browser (the toolbar's escape hatch).
    @discardableResult
    func openInDefaultBrowser() -> Bool {
        guard let url = defaultBrowserURL else { return false }
        return externalURLOpener(url)
    }

    // MARK: - Content Blocking

    /// Current page URL used for content-blocking allowlist and loopback checks.
    var contentBlockingURL: URL? {
        committedURL ?? _webView?.url ?? URL(string: currentURLString)
    }

    /// The toggleable site host for the page currently shown in this tab, or nil for blank,
    /// non-http(s), or loopback pages.
    var contentBlockingSiteHost: String? {
        guard !isClosed else { return nil }
        return PCodeBrowserContentBlocking.siteHost(for: contentBlockingURL)
    }

    /// True when the current page's site is on the per-site content-blocking allowlist.
    var isContentBlockingDisabledForCurrentSite: Bool {
        guard contentBlockingSiteHost != nil else { return false }
        return settings.contentBlocking.isAllowlisted(url: contentBlockingURL)
    }

    /// Toggles per-site content blocking for the current page (adds/removes its site on the
    /// allowlist, which updates and reloads any affected tabs).
    @discardableResult
    func toggleContentBlockingForCurrentSite() -> Bool {
        guard !isClosed, let url = contentBlockingURL, PCodeBrowserContentBlocking.siteHost(for: url) != nil else {
            return false
        }
        return settings.setContentBlockingDisabled(!isContentBlockingDisabledForCurrentSite, forSite: url)
    }

    private func setupContentBlocking() {
        syncContentBlocking(for: contentBlockingURL, policy: settings.contentBlocking, reloadIfChanged: false)
        contentBlockingSubscription = settings.$settings
            .map(\.contentBlocking)
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] next in
                MainActor.assumeIsolated {
                    guard let self, !self.isClosed else { return }
                    self.syncContentBlocking(for: self.contentBlockingURL, policy: next, reloadIfChanged: true)
                    for popup in self.popups {
                        self.syncPopupContentBlocking(popup, for: popup.webView.url, policy: next, reloadIfChanged: true)
                    }
                }
            }
    }

    /// Attaches or detaches the compiled content-blocker rule list on this tab's
    /// `WKUserContentController` to match `policy` (defaulting to `settings.contentBlocking`)
    /// and `url`. When `reloadIfChanged` is true (settings/allowlist toggle) and the tab's
    /// effective blocking state changed while showing a loaded page, reloads the tab.
    func syncContentBlocking(
        for url: URL?,
        policy: PCodeBrowserContentBlocking? = nil,
        reloadIfChanged: Bool
    ) {
        guard !isClosed, let view = _webView else { return }
        let effectivePolicy = policy ?? settings.contentBlocking
        let desired = effectivePolicy.shouldBlock(url: url)
        let changed = desired != lastDesiredContentBlocking
        lastDesiredContentBlocking = desired

        if desired {
            if let ruleList = contentBlocker.compiledRuleList {
                pendingContentBlockingReload = false
                if attachedContentRuleList !== ruleList {
                    if let previous = attachedContentRuleList {
                        view.configuration.userContentController.remove(previous)
                    }
                    view.configuration.userContentController.add(ruleList)
                    attachedContentRuleList = ruleList
                    isContentBlockingActive = true
                }
                if changed && reloadIfChanged {
                    reloadForContentBlockingChange(view)
                }
            } else {
                if changed && reloadIfChanged {
                    pendingContentBlockingReload = true
                }
                contentBlocker.register(owner: self) { [weak self] _ in
                    self?.applyContentBlockingAfterCompile()
                }
            }
        } else {
            pendingContentBlockingReload = false
            contentBlocker.unregister(owner: self)
            let wasAttached = attachedContentRuleList != nil
            if let ruleList = attachedContentRuleList {
                view.configuration.userContentController.remove(ruleList)
                attachedContentRuleList = nil
            }
            if isContentBlockingActive {
                isContentBlockingActive = false
            }
            if wasAttached && changed && reloadIfChanged {
                reloadForContentBlockingChange(view)
            }
        }
    }

    private func applyContentBlockingAfterCompile() {
        guard !isClosed, let view = _webView, let ruleList = contentBlocker.compiledRuleList else { return }
        let targetURL = (view.isLoading ? view.url : nil) ?? contentBlockingURL
        let desired = settings.contentBlocking.shouldBlock(url: targetURL)
        lastDesiredContentBlocking = desired
        let shouldReload = pendingContentBlockingReload
        pendingContentBlockingReload = false

        if desired {
            if attachedContentRuleList !== ruleList {
                if let previous = attachedContentRuleList {
                    view.configuration.userContentController.remove(previous)
                }
                view.configuration.userContentController.add(ruleList)
                attachedContentRuleList = ruleList
                isContentBlockingActive = true
            }
            if shouldReload {
                reloadForContentBlockingChange(view)
            }
        } else if let previous = attachedContentRuleList {
            view.configuration.userContentController.remove(previous)
            attachedContentRuleList = nil
            isContentBlockingActive = false
        }
        for popup in popups {
            syncPopupContentBlocking(popup, for: popup.webView.url, reloadIfChanged: false)
        }
    }

    /// Keeps a popup window's isolated `WKUserContentController` in sync with content-blocking rules.
    func syncPopupContentBlocking(
        _ popup: PCodeBrowserPopupWindow,
        for url: URL?,
        policy: PCodeBrowserContentBlocking? = nil,
        reloadIfChanged: Bool
    ) {
        guard !isClosed else { return }
        let effectivePolicy = policy ?? settings.contentBlocking
        let desired = effectivePolicy.shouldBlock(url: url)
        let key = ObjectIdentifier(popup.webView)
        let controller = popup.webView.configuration.userContentController
        let previous = popupAttachedRuleLists[key]

        if desired {
            if let ruleList = contentBlocker.compiledRuleList {
                if previous !== ruleList {
                    if let previous { controller.remove(previous) }
                    controller.add(ruleList)
                    popupAttachedRuleLists[key] = ruleList
                    if reloadIfChanged, let loaded = popup.webView.url, loaded.scheme?.lowercased() != "about" {
                        popup.webView.reload()
                    }
                }
            } else {
                contentBlocker.register(owner: self) { [weak self] _ in
                    self?.applyContentBlockingAfterCompile()
                }
            }
        } else if let previous {
            controller.remove(previous)
            popupAttachedRuleLists.removeValue(forKey: key)
            if reloadIfChanged, let loaded = popup.webView.url, loaded.scheme?.lowercased() != "about" {
                popup.webView.reload()
            }
        }
    }

    private func reloadForContentBlockingChange(_ view: WKWebView) {
        let loadedURL = committedURL ?? view.url
        guard let loadedURL, loadedURL.scheme?.lowercased() != "about" else { return }
        contentBlockingReloadCount += 1
        pendingUserLoad = .reload
        view.reload()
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
        guard !isClosed, webView.canGoBack else { return }
        pendingUserLoad = .backForward
        webView.goBack()
    }

    func goForward() {
        guard !isClosed, webView.canGoForward else { return }
        pendingUserLoad = .backForward
        webView.goForward()
    }

    func reloadOrStop() {
        guard !isClosed else { return }
        if deferredURL != nil { return hydrate() }
        if isLoading {
            userLoadInFlight = false
            webView.stopLoading()
            resolveNavigation(.failure(BrowserError.cancelled))
        } else {
            pendingUserLoad = .reload
            webView.reload()
        }
    }

    /// Whether WebKit's main-frame `navigationAction` is the load the user just started from
    /// the pane's chrome. Consumes the mark only when it matches, so an unrelated in-flight
    /// agent navigation can't steal it.
    private func takeUserLoad(_ navigationAction: WKNavigationAction) -> Bool {
        guard let pending = pendingUserLoad else { return false }
        let matched: Bool
        switch (pending, navigationAction.navigationType) {
        case (.backForward, .backForward), (.reload, .reload):
            matched = true
        case (.load(let url), .other):
            // WebKit canonicalizes the URL (a trailing slash, case), so match on the site.
            if let requested = navigationAction.request.url {
                matched = PCodeInspectorBrowserStore.trustKey(for: requested)
                    == PCodeInspectorBrowserStore.trustKey(for: url)
            } else {
                matched = false
            }
        default:
            matched = false
        }
        if matched {
            pendingUserLoad = nil
        }
        return matched
    }

    func clearConsole() {
        consoleEntries.removeAll()
    }

    /// When the current document committed; used to scope Fix-in-Project problems to this page.
    private(set) var documentCommittedAt: Date?

    // MARK: - Per-Tab Pause & Human Handoff

    /// Serializes agent page actions on this tab across concurrent callers/sessions so
    /// `@eN` DOM refs, navigations, and screenshot masking cannot interleave.
    func withAgentActionLock<T>(_ body: () async -> T) async -> T {
        if agentActionLockHeld {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                agentActionLockWaiters.append(cont)
            }
        }
        agentActionLockHeld = true
        defer {
            agentActionRevoked = false
            if !agentActionLockWaiters.isEmpty {
                let next = agentActionLockWaiters.removeFirst()
                next.resume()
            } else {
                agentActionLockHeld = false
                let drained = onAgentActionsDrained
                onAgentActionsDrained = nil
                drained?()
            }
        }
        return await body()
    }

    /// Begins an independent agent block for `reason` and returns a token that releases only
    /// this entry when passed to `endAgentBlock(_:)`. Releasing one reason never clears others.
    @discardableResult
    func beginAgentBlock(_ reason: AgentBlockReason, ownerID: UUID? = nil) -> AgentBlockToken {
        let token = AgentBlockToken(id: UUID(), reason: reason)
        guard !isClosed else { return token }
        agentBlocks[token.id] = AgentBlockEntry(token: token, ownerID: ownerID)
        agentBlockEpoch &+= 1
        userResumedWhileBlocked = false
        if reason == .authentication {
            needsPostAuthCleanup = true
            consoleEpoch &+= 1
            handoff?.armedAt = nil
        } else if reason == .humanControl {
            handoff?.armedAt = nil
        }
        refreshAgentControl()
        objectWillChange.send()
        return token
    }

    /// Releases only the block represented by `token`; all other active blocks remain in force.
    func endAgentBlock(_ token: AgentBlockToken) {
        guard let removed = agentBlocks.removeValue(forKey: token.id) else { return }
        agentBlockEpoch &+= 1
        if userPauseBlockToken == token {
            userPauseBlockToken = nil
            isPausedByUser = false
        }
        if handoffBlockToken == token {
            handoffBlockToken = nil
        }
        if authControlBlockToken == token {
            authControlBlockToken = nil
        }
        if removed.token.reason == .authentication, !isAuthBlocked {
            performPostAuthCleanup()
        }
        drainPauseWaitersIfUnblocked()
        refreshAgentControl()
        objectWillChange.send()
    }

    private func drainPauseWaitersIfUnblocked() {
        guard !isAgentBlocked, userResumedWhileBlocked else { return }
        userResumedWhileBlocked = false
        let waiters = pauseWaiters
        pauseWaiters.removeAll()
        for entry in waiters {
            entry.cont.resume(returning: true)
        }
    }

    /// Whether an incoming RPC action from `ownerID` must be refused immediately rather than
    /// waiting for a same-session user pause to resume.
    func shouldRefuseImmediately(for ownerID: UUID, action: String, isSecondarySession: Bool) -> Bool {
        guard isAgentBlocked else { return false }
        if isAuthBlocked || isAgentBlocked(for: .extensionPopover) || isAgentBlocked(for: .permissionPrompt) {
            return true
        }
        if isSecondarySession {
            return true
        }
        if let handoffOwner = humanHandoffOwnerID, handoffOwner != ownerID {
            return true
        }
        if agentBlocks.values.contains(where: { $0.ownerID != nil && $0.ownerID != ownerID }) {
            return true
        }
        return false
    }

    func agentBlockedResult(for action: String? = nil) -> [String: Any] {
        let reasons = activeAgentBlockReasons.map(\.rawValue).sorted()
        let reasonList = reasons.isEmpty ? "paused" : reasons.joined(separator: ", ")
        let verb = action.map { "Refused `\($0)`: " } ?? ""
        return [
            "ok": false,
            "blocked": true,
            "block_reasons": reasons,
            "error": "\(verb)Tab is blocked for agent access (\(reasonList)).",
        ]
    }

    private func performPostAuthCleanup() {
        needsPostAuthCleanup = false
        consoleEpoch &+= 1
        clearConsole()
        activity.clear()
        scheduleBridgeStateReset()
    }

    private func scheduleBridgeStateReset() {
        guard !isClosed, _webView != nil else { return }
        let previous = pendingBridgeResetTask
        pendingBridgeResetTask = Task { @MainActor [weak self] in
            await previous?.value
            guard let self, !self.isClosed else { return }
            _ = await self.evalBridge(
                "window.__pcodeBrowser && window.__pcodeBrowser.resetAgentState ? window.__pcodeBrowser.resetAgentState() : {ok: true}",
                arguments: [:]
            )
        }
    }

    func awaitPendingBridgeStateReset() async {
        while let task = pendingBridgeResetTask {
            await task.value
            if pendingBridgeResetTask == task {
                pendingBridgeResetTask = nil
                break
            }
        }
    }

    func takeControl(reason: String? = nil) {
        guard !isClosed else { return }
        userResumedWhileBlocked = false
        isPausedByUser = true
        if let reason {
            humanHandoffReason = reason
        } else if humanHandoffReason == nil {
            humanHandoffReason = "Paused by you. Interact with the page, then click Resume Agent."
        }
    }

    /// Upgrades an existing pause or handoff to hold an `.authentication` block without
    /// altering the active banner text. Released automatically when the pause/handoff exits.
    func ensureAuthBlock() {
        guard !isClosed, authControlBlockToken == nil else { return }
        authControlBlockToken = beginAgentBlock(.authentication)
    }

    /// Pauses for credential fill: holds an `.authentication` block so console output during
    /// fill is suppressed and post-auth cleanup runs when exited, and enters user-control pause
    /// when no active handoff banner is already shown (or when `preserveHandoff` is false).
    func beginAuthControl(reason: String, preserveHandoff: Bool = false) {
        guard !isClosed else { return }
        if !preserveHandoff || !isWaitingForHuman {
            takeControl(reason: reason)
        }
        ensureAuthBlock()
    }

    func resumeAgent() {
        let wasAuth = isAuthBlocked || needsPostAuthCleanup
        let hadBlocks = isAgentBlocked
        isWaitingForHuman = false
        isPausedByUser = false
        humanHandoffReason = nil
        // Explicit Resume clears human-control and auth blocks, but never clears independent
        // non-user blocks such as an open extension popover or permission prompt.
        agentBlocks = agentBlocks.filter { _, entry in
            entry.token.reason != .humanControl && entry.token.reason != .authentication
        }
        userPauseBlockToken = nil
        handoffBlockToken = nil
        authControlBlockToken = nil
        if hadBlocks { agentBlockEpoch &+= 1 }
        if wasAuth {
            performPostAuthCleanup()
        }
        if let cont = humanContinuation {
            humanContinuation = nil
            humanHandoffOwnerID = nil
            cont.resume(returning: "resumed")
        }
        userResumedWhileBlocked = true
        drainPauseWaitersIfUnblocked()
        refreshAgentControl()
        objectWillChange.send()
    }

    /// Fail-closed reset of all pause/handoff state when a tab leaves a store (e.g., detaching
    /// to Global Browser): any lingering handoff/waiter is cancelled, never resumed.
    func clearPauseState() {
        if #available(macOS 15.4, *) {
            (extensionWindow as? PCodeBrowserExtensionWindow)?.dismissPopup(for: self)
        }
        let wasAuth = isAuthBlocked || needsPostAuthCleanup
        let hadBlocks = isAgentBlocked
        agentBlocks.removeAll()
        userPauseBlockToken = nil
        handoffBlockToken = nil
        authControlBlockToken = nil
        userResumedWhileBlocked = false
        needsPostAuthCleanup = false
        isWaitingForHuman = false
        isPausedByUser = false
        humanHandoffReason = nil
        if hadBlocks { agentBlockEpoch &+= 1 }
        if wasAuth {
            performPostAuthCleanup()
        }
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
        refreshAgentControl()
        objectWillChange.send()
    }

    func cancelHumanHandoff() {
        let wasAuth = isAuthBlocked || needsPostAuthCleanup
        let wasWaitingForHuman = isWaitingForHuman
        isWaitingForHuman = false
        // Rejecting an agent-initiated handoff must not silently clear an explicit user pause
        // or independent blocks held by other owners (e.g. extension popover, permission prompt).
        if !wasWaitingForHuman {
            isPausedByUser = false
            humanHandoffReason = nil
        } else if !isPausedByUser {
            humanHandoffReason = nil
        } else {
            humanHandoffReason = "Paused by you. Interact with the page, then click Resume Agent."
        }
        if !isWaitingForHuman, !isPausedByUser, let token = authControlBlockToken {
            authControlBlockToken = nil
            if agentBlocks.removeValue(forKey: token.id) != nil {
                agentBlockEpoch &+= 1
            }
        }
        if wasAuth && !isAuthBlocked {
            performPostAuthCleanup()
        }
        if let cont = humanContinuation {
            humanContinuation = nil
            humanHandoffOwnerID = nil
            cont.resume(returning: "cancelled")
        }
        if !isAgentBlocked {
            userResumedWhileBlocked = false
            let waiters = pauseWaiters
            pauseWaiters.removeAll()
            for entry in waiters {
                entry.cont.resume(returning: false)
            }
        }
        refreshAgentControl()
        objectWillChange.send()
    }

    /// Cancels only the handoff and pause waiters belonging to `ownerID` (e.g., when a
    /// session disables `/browser off` or closes), never clearing `isPausedByUser` or
    /// another session's handoff or independent block on a shared pinned tab.
    func cancelOwnedHandoffs(ownerID: UUID) {
        let wasAuth = isAuthBlocked || needsPostAuthCleanup
        let beforeCount = agentBlocks.count
        if humanHandoffOwnerID == ownerID {
            isWaitingForHuman = false
            humanHandoffOwnerID = nil
            if !isPausedByUser {
                humanHandoffReason = nil
            }
            if let cont = humanContinuation {
                humanContinuation = nil
                cont.resume(returning: "cancelled")
            }
        }
        agentBlocks = agentBlocks.filter { _, entry in entry.ownerID != ownerID }
        if !isWaitingForHuman, !isPausedByUser, let token = authControlBlockToken {
            authControlBlockToken = nil
            agentBlocks.removeValue(forKey: token.id)
        }
        if agentBlocks.count != beforeCount { agentBlockEpoch &+= 1 }
        if wasAuth && !isAuthBlocked {
            performPostAuthCleanup()
        }
        var remaining: [(ownerID: UUID?, cont: CheckedContinuation<Bool, Never>)] = []
        var cancelled: [CheckedContinuation<Bool, Never>] = []
        for entry in pauseWaiters {
            if entry.ownerID == ownerID {
                cancelled.append(entry.cont)
            } else {
                remaining.append(entry)
            }
        }
        pauseWaiters = remaining
        for cont in cancelled {
            cont.resume(returning: false)
        }
        drainPauseWaitersIfUnblocked()
        refreshAgentControl()
        objectWillChange.send()
    }

    /// Suspends until this tab is resumed (`true`) or cancelled/closed (`false`).
    func waitForResume(ownerID: UUID? = nil) async -> Bool {
        guard !isClosed else { return false }
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            pauseWaiters.append((ownerID: ownerID, cont: cont))
        }
    }

    /// Suspends until the user resumes (`"resumed"`), cancels (`"cancelled"`), or another
    /// handoff supersedes this one (`"superseded"`).
    func requestHumanHandoff(reason: String, ownerID: UUID? = nil, details: Handoff = Handoff()) async -> String {
        guard !isClosed else { return "cancelled" }
        _ = webView
        if let existing = humanContinuation {
            humanContinuation = nil
            humanHandoffOwnerID = nil
            existing.resume(returning: "superseded")
        }
        if let oldToken = handoffBlockToken {
            handoffBlockToken = nil
            agentBlocks.removeValue(forKey: oldToken.id)
        }
        userResumedWhileBlocked = false
        let blockReason: AgentBlockReason = details.kind == .login ? .authentication : .humanControl
        let token = AgentBlockToken(id: UUID(), reason: blockReason)
        handoffBlockToken = token
        agentBlocks[token.id] = AgentBlockEntry(token: token, ownerID: ownerID)
        agentBlockEpoch &+= 1
        if blockReason == .authentication {
            needsPostAuthCleanup = true
            consoleEpoch &+= 1
        }
        handoff = details
        isWaitingForHuman = true
        humanHandoffOwnerID = ownerID
        humanHandoffReason = reason
        refreshAgentControl()
        objectWillChange.send()
        return await withCheckedContinuation { (cont: CheckedContinuation<String, Never>) in
            self.humanContinuation = cont
        }
    }

    var canOfferNavigationResume: Bool {
        isWaitingForHuman && !isPausedByUser && !isAuthBlocked
            && !isAgentBlocked(for: .extensionPopover) && !isAgentBlocked(for: .permissionPrompt)
            && agentBlocks.keys.allSatisfy { $0 == handoffBlockToken?.id }
            && !pageHasLoginForm && handoff?.resumeOnNavigation == true
    }

    var resumeOnNavigation: Bool {
        get { canOfferNavigationResume && handoff?.armedAt != nil }
        set {
            let arm = canOfferNavigationResume && newValue && !webView.isLoading
            handoff?.armedAt = arm ? ProcessInfo.processInfo.systemUptime : nil
            handoff?.destination = nil
            handoff?.committedNavigation = nil
        }
    }

    // WebKit can classify synthetic activations as links or submissions. Require a recent
    // native interaction in the page after opt-in, not just the reported navigation type.
    private var recentPageInput: Bool {
        guard let armedAt = handoff?.armedAt, let event = NSApp.currentEvent,
              let window = webView.window, event.window === window, event.timestamp > armedAt,
              ProcessInfo.processInfo.systemUptime - event.timestamp < 1 else { return false }
        switch event.type {
        case .leftMouseUp, .leftMouseDown:
            return webView.bounds.contains(webView.convert(event.locationInWindow, from: nil))
        case .keyDown, .keyUp:
            return (window.firstResponder as? NSView)?.isDescendant(of: webView) == true
        default:
            return false
        }
    }

    private func expectHandoffNavigation(_ action: WKNavigationAction) {
        guard resumeOnNavigation else { return }
        guard recentPageInput, action.sourceFrame.isMainFrame, action.targetFrame?.isMainFrame == true,
              action.navigationType == .linkActivated || action.navigationType == .formSubmitted,
              !action.shouldPerformDownload, let source = committedURL, let target = action.request.url,
              Handoff.matchesTransition(from: source, to: target) else {
            resumeOnNavigation = false
            return
        }
        handoff?.destination = target
    }

    // MARK: - Agent Actions

    /// Runs one page-level agent action on this tab. Refuses immediately while any access-gate
    /// block is active, and flushes any pending post-auth bridge state reset first.
    func performAgentAction(_ action: String, params: [String: Any]) async -> [String: Any] {
        guard !isClosed, !agentActionRevoked else { return Self.closedResult }
        guard !isAgentBlocked else { return agentBlockedResult(for: action) }
        await awaitPendingBridgeStateReset()
        guard !isClosed, !agentActionRevoked else { return Self.closedResult }
        guard !isAgentBlocked else { return agentBlockedResult(for: action) }
        // A restored background tab loads its saved page first (`navigate` replaces it instead).
        if deferredURL != nil, action != "navigate" {
            hydrate()
            await waitForPageToSettle()
            guard !isClosed, !agentActionRevoked else { return Self.closedResult }
            guard !isAgentBlocked else { return agentBlockedResult(for: action) }
        }
        markUsed()
        activeAgentActions += 1
        isAgentDriving = true
        refreshAgentControl()
        let markSerial = await beginAgentMark(action, params: params)
        activity.action(action)
        defer {
            activeAgentActions = max(0, activeAgentActions - 1)
            isAgentDriving = activeAgentActions > 0
            agentLastActionEnd = Date()
            refreshAgentControl()
            endAgentMark(markSerial)
        }
        guard !isClosed, !agentActionRevoked else { return Self.closedResult }
        guard !isAgentBlocked else { return agentBlockedResult(for: action) }

        switch action {
        case "navigate":
            guard let raw = params["url"] as? String, let url = PCodeInspectorBrowserStore.normalizeURL(raw) else {
                return ["ok": false, "error": "Invalid URL."]
            }
            return await navigate(to: url)

        case "snapshot":
            return await takeDOMSnapshot(params)

        case "screenshot":
            return await takeScreenshot(annotate: params["annotate"] as? Bool == true)

        case "network", "timeline":
            return diagnostics(action, params: params)

        case "downloads", "upload":
            return await transferAction(action, params: params)

        case "press", "select", "check", "hover", "drag", "scroll_to", "fill_form", "click_at":
            return await evalBridge(
                "window.__pcodeBrowser.interact(action, params)",
                arguments: ["action": action, "params": params]
            )

        case "history":
            // Do not set pendingUserLoad: this navigation belongs to the agent trust scope.
            let navigation: WKNavigation?
            switch params["direction"] as? String {
            case "back": navigation = webView.goBack()
            case "forward": navigation = webView.goForward()
            case "reload": navigation = webView.reload()
            default: navigation = nil
            }
            guard navigation != nil else { return ["ok": false, "error": "No such history entry."] }
            return ["ok": true, "message": "History navigation requested."]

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
                ["level": entry.level, "message": PCodeInspectorBrowserStore.sanitizeAgentText(entry.message)]
            }
            if clear {
                consoleEntries.removeAll()
            }
            return ["ok": true, "entries": payload]

        default:
            return ["ok": false, "error": "Unknown browser action: \(action)"]
        }
    }

    // MARK: - Agent Overlay

    /// Recomputes `agentControl`, and schedules the drop of a lingering "driving" border.
    private func refreshAgentControl() {
        agentControlTimer?.cancel()
        agentControlTimer = nil
        guard !isClosed else {
            agentControl = .none
            return
        }
        if isPausedOrWaiting {
            // The user holds the page; after they resume, the border returns with the next action.
            agentLastActionEnd = nil
        }
        let now = Date()
        let next = PCodeBrowserAgentOverlay.controlState(
            paused: isPausedOrWaiting,
            acting: activeAgentActions > 0,
            lastActionEnd: agentLastActionEnd,
            now: now
        )
        if agentControl != next { agentControl = next }
        guard next == .driving, activeAgentActions == 0,
              let remaining = PCodeBrowserAgentOverlay.lingerRemaining(lastActionEnd: agentLastActionEnd, now: now)
        else { return }
        agentControlTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000) + 1_000_000)
            guard !Task.isCancelled else { return }
            self?.refreshAgentControl()
        }
    }

    /// The user took the page back (their own navigation): drop a lingering border at once.
    private func endAgentControlLinger() {
        guard activeAgentActions == 0, agentLastActionEnd != nil else { return }
        agentLastActionEnd = nil
        refreshAgentControl()
    }

    /// Publishes the overlay mark for an action that's starting, and returns its serial (nil when
    /// the action shows none: reads like snapshot, or an element the page can't place).
    private func beginAgentMark(_ action: String, params: [String: Any]) async -> Int? {
        let kind: PCodeBrowserAgentMark.Kind
        var caption: String
        var rect: CGRect?
        switch action {
        case "navigate":
            guard let raw = params["url"] as? String, let url = PCodeInspectorBrowserStore.normalizeURL(raw) else {
                return nil
            }
            kind = .navigate
            caption = PCodeBrowserAgentOverlay.navigateCaption(url: url)
        case "scroll":
            kind = .scroll
            caption = PCodeBrowserAgentOverlay.scrollCaption(direction: (params["direction"] as? String) ?? "down")
        case "click", "type":
            guard let ref = params["ref"] as? String, !ref.isEmpty else { return nil }
            kind = action == "click" ? .click : .type
            // Brings the element into view and measures it, before the action itself runs. Short
            // deadline: the overlay must never hold up the action it shows. It reports no element
            // for a type the bridge will refuse (a sensitive or non-text field).
            let peek = await evalBridge(
                "window.__pcodeBrowser && window.__pcodeBrowser.peek ? window.__pcodeBrowser.peek(ref, kind) : {ok: false}",
                arguments: ["ref": ref, "kind": action],
                in: nil,
                timeoutSeconds: 0.5
            )
            guard (peek["ok"] as? Bool) == true, !isClosed else { return nil }
            caption = PCodeBrowserAgentOverlay.elementCaption(
                kind: kind,
                label: (peek["label"] as? String) ?? "",
                tag: (peek["tag"] as? String) ?? "",
                role: (peek["role"] as? String) ?? "",
                submit: (params["submit"] as? Bool) ?? false
            )
            // Pinch magnification scales and pans the page under the view, which the CSS rect
            // doesn't account for: show the caption without a misplaced ring.
            if let view = _webView, view.magnification == 1 {
                rect = PCodeBrowserAgentOverlay.viewRect(
                    cssX: Self.number(peek["x"]),
                    cssY: Self.number(peek["y"]),
                    width: Self.number(peek["width"]),
                    height: Self.number(peek["height"]),
                    zoom: Double(view.pageZoom),
                    viewSize: view.bounds.size
                )
            }
        default:
            return nil
        }
        agentMarkTimer?.cancel()
        agentMarkSerial += 1
        agentMark = PCodeBrowserAgentMark(serial: agentMarkSerial, kind: kind, caption: caption, rect: rect)
        return agentMarkSerial
    }

    /// Lets the action's mark fade a beat after the action returns (if no newer one replaced it).
    private func endAgentMark(_ serial: Int?) {
        guard let serial, agentMark?.serial == serial else { return }
        agentMarkTimer?.cancel()
        agentMarkTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(PCodeBrowserAgentOverlay.markHold * 1_000_000_000))
            guard !Task.isCancelled, let self, self.agentMark?.serial == serial else { return }
            self.agentMark = nil
        }
    }

    private static func number(_ value: Any?) -> Double {
        (value as? NSNumber)?.doubleValue ?? .nan
    }

    func navigate(to url: URL) async -> [String: Any] {
        markUsed()
        // A restored tab's saved page is replaced, not loaded first; kept if this load fails.
        let replacedURL = deferredURL
        deferredURL = nil
        cancelExtensionWait()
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
                // A trusted-sites prompt (say, for a redirect) waits for the user, not the clock.
                while let self, self.activeNavigation === nav, self.pendingNavigationChecks > 0 {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
                guard let self, self.activeNavigation === nav else { return }
                self.resolveNavigation(.failure(BrowserError.timeout))
            }
        }

        syncNavigationState()
        if case .failure = outcome, let replacedURL, committedURL == nil, !isClosed {
            currentURLString = replacedURL.absoluteString
            addressBarText = replacedURL.absoluteString
            deferredURL = replacedURL
        }
        if isAgentBlocked {
            return agentBlockedResult(for: "navigate")
        }
        switch outcome {
        case .success:
            let checkEpoch = agentBlockEpoch
            let authCheck = await evalBridge(
                "window.__pcodeBrowser ? window.__pcodeBrowser.hasPasswordField() : {ok: true, has_password_field: false}",
                arguments: [:]
            )
            if isAgentBlocked || agentBlockEpoch != checkEpoch {
                return isAgentBlocked
                    ? agentBlockedResult(for: "navigate")
                    : ["ok": false, "blocked": true, "error": "Refused `navigate`: Tab was blocked for agent access during navigation."]
            }
            return [
                "ok": true,
                "url": PCodeInspectorBrowserStore.agentFacingURL(currentURLString),
                "title": PCodeInspectorBrowserStore.sanitizeAgentText(pageTitle),
                "has_password_field": (authCheck["has_password_field"] as? Bool) ?? false,
            ]
        case .failure(let error):
            return ["ok": false, "error": PCodeInspectorBrowserStore.sanitizeAgentText(error.localizedDescription)]
        }
    }

    private func takeDOMSnapshot(_ params: [String: Any]) async -> [String: Any] {
        guard !isAgentBlocked else { return agentBlockedResult(for: "snapshot") }
        let blockEpochBefore = agentBlockEpoch
        var result = await evalBridge(
            "window.__pcodeBrowser ? window.__pcodeBrowser.snapshot(params) : {ok: false, error: 'Browser bridge not ready.'}",
            arguments: ["params": params]
        )
        if isAgentBlocked || agentBlockEpoch != blockEpochBefore {
            return isAgentBlocked
                ? agentBlockedResult(for: "snapshot")
                : ["ok": false, "blocked": true, "error": "Refused `snapshot`: Tab was blocked for agent access during snapshot."]
        }
        // Never send form or link destinations through the RPC. Workflow replay uses
        // only a digest to detect same-label replacements on the same page.
        if let targets = result.removeValue(forKey: "destinations") as? [String: String] {
            result["target_ids"] = targets.mapValues { Data(SHA256.hash(data: Data($0.utf8))).base64EncodedString() }
        }
        let rawURL = (result["url"] as? String) ?? currentURLString
        result["url"] = PCodeInspectorBrowserStore.agentFacingURL(rawURL)
        let rawTitle = (result["title"] as? String) ?? pageTitle
        result["title"] = PCodeInspectorBrowserStore.sanitizeAgentText(rawTitle)
        if let err = result["error"] as? String {
            result["error"] = PCodeInspectorBrowserStore.sanitizeAgentText(err)
        }
        return result
    }

    /// A PNG of `rect` (web-view points) with sensitive fields masked exactly as for the
    /// agent's screenshots; nil when masking or capture fails (never an unmasked image).
    func maskedSnapshotPNG(of rect: CGRect) async -> Data? {
        guard !isClosed, rect.width >= 1, rect.height >= 1 else { return nil }
        let result = await takeScreenshot(annotate: false, rect: rect)
        guard result["ok"] as? Bool == true, let encoded = result["png_base64"] as? String else { return nil }
        return Data(base64Encoded: encoded)
    }

    private struct ScreenshotValidationSnapshot {
        let accessVersion: UUID
        let blockEpoch: UInt64
        let documentSerial: Int
        let committedURL: URL?
        let webViewURL: URL?
        let boundsSize: CGSize
        let pageZoom: CGFloat
        let magnification: CGFloat
        let windowID: ObjectIdentifier?
    }

    private func captureValidationSnapshot(for view: WKWebView) -> ScreenshotValidationSnapshot {
        ScreenshotValidationSnapshot(
            accessVersion: agentAccessVersion,
            blockEpoch: agentBlockEpoch,
            documentSerial: documentSerial,
            committedURL: committedURL,
            webViewURL: view.url,
            boundsSize: view.bounds.size,
            pageZoom: view.pageZoom,
            magnification: view.magnification,
            windowID: view.window.map(ObjectIdentifier.init)
        )
    }

    private func isScreenshotStillValid(_ start: ScreenshotValidationSnapshot, for view: WKWebView) -> Bool {
        guard !isClosed, !agentActionRevoked, !isAgentBlocked,
              validateAgentAccess?() ?? true,
              _webView === view,
              agentAccessVersion == start.accessVersion,
              agentBlockEpoch == start.blockEpoch,
              documentSerial == start.documentSerial,
              committedURL == start.committedURL,
              view.url == start.webViewURL,
              view.bounds.size == start.boundsSize,
              view.pageZoom == start.pageZoom,
              view.magnification == start.magnification,
              view.window.map(ObjectIdentifier.init) == start.windowID
        else { return false }
        return true
    }

    /// Parses viewport CSS rects returned by `setSensitiveMask(true)`. Returns nil if malformed
    /// so callers fail closed.
    nonisolated static func parseMaskRects(_ raw: Any?) -> [CGRect]? {
        guard let list = raw as? [[String: Any]] else { return nil }
        var rects: [CGRect] = []
        rects.reserveCapacity(list.count)
        for item in list {
            guard let x = (item["x"] as? NSNumber)?.doubleValue,
                  let y = (item["y"] as? NSNumber)?.doubleValue,
                  let w = (item["width"] as? NSNumber)?.doubleValue,
                  let h = (item["height"] as? NSNumber)?.doubleValue,
                  x.isFinite, y.isFinite, w.isFinite, h.isFinite, w > 0, h > 0
            else { return nil }
            rects.append(CGRect(x: x, y: y, width: w, height: h))
        }
        return rects
    }

    /// Paints opaque black rects over every mask-target CSS rect in Swift on the captured image
    /// and encodes it as PNG. Fails closed (returns nil) if image/context creation or mapping fails.
    nonisolated static func encodeRedactedScreenshotPNG(
        _ image: NSImage,
        cssRects: [CGRect],
        viewportSize: CGSize
    ) -> Data? {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        let pixelW = cgImage.width
        let pixelH = cgImage.height
        guard pixelW > 0, pixelH > 0 else { return nil }
        if cssRects.isEmpty {
            return NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:])
        }
        guard viewportSize.width > 0, viewportSize.height > 0,
              viewportSize.width.isFinite, viewportSize.height.isFinite
        else { return nil }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pixelW,
            height: pixelH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        let imageRect = CGRect(x: 0, y: 0, width: CGFloat(pixelW), height: CGFloat(pixelH))
        ctx.draw(cgImage, in: imageRect)

        let scaleX = CGFloat(pixelW) / viewportSize.width
        let scaleY = CGFloat(pixelH) / viewportSize.height
        // Small padding covers subpixel antialiasing / focus rings around masked controls.
        let padX = max(2, ceil(scaleX))
        let padY = max(2, ceil(scaleY))
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        for rect in cssRects {
            let pxX = rect.origin.x * scaleX
            let pxW = rect.size.width * scaleX
            let pxTop = rect.origin.y * scaleY
            let pxH = rect.size.height * scaleY
            // Flip from top-left CSS viewport origin to CoreGraphics bottom-left origin.
            let cgY = CGFloat(pixelH) - (pxTop + pxH)
            let padded = CGRect(x: pxX - padX, y: cgY - padY, width: pxW + padX * 2, height: pxH + padY * 2)
                .intersection(imageRect)
            if !padded.isNull && padded.width > 0 && padded.height > 0 {
                ctx.fill(padded)
            }
        }

        guard let redacted = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: redacted).representation(using: .png, properties: [:])
    }

    private func takeScreenshot(annotate: Bool, rect: CGRect? = nil) async -> [String: Any] {
        guard !isClosed, !agentActionRevoked else { return Self.closedResult }
        guard !isAgentBlocked else { return agentBlockedResult(for: "screenshot") }
        guard validateAgentAccess?() ?? true else {
            return ["ok": false, "error": "Tab unavailable for agent control."]
        }
        let view = webView
        // If the Browser tab was just opened by this RPC call, give SwiftUI a brief moment to lay out.
        for _ in 0..<6 where view.bounds.width <= 0 || view.bounds.height <= 0 {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        guard !isClosed, !agentActionRevoked else { return Self.closedResult }
        guard !isAgentBlocked else { return agentBlockedResult(for: "screenshot") }
        guard validateAgentAccess?() ?? true else {
            return ["ok": false, "error": "Tab unavailable for agent control."]
        }
        guard view.bounds.width > 0, view.bounds.height > 0 else {
            return ["ok": false, "error": "Browser view is not laid out yet."]
        }

        let startState = captureValidationSnapshot(for: view)

        // Install labels before recording layout: adding them after masking invalidates the hit map.
        if annotate {
            let labels = await evalBridge("window.__pcodeBrowser.interact('annotate', {enabled:true})", arguments: [:])
            guard labels["ok"] as? Bool == true else { return labels }
        }
        // Fail closed: never capture an unmasked screenshot if the masking bridge cannot run.
        let maskResult = await evalBridge(
            "window.__pcodeBrowser ? window.__pcodeBrowser.setSensitiveMask(true) : {ok: false, error: 'Browser bridge not ready.'}",
            arguments: [:]
        )
        guard (maskResult["ok"] as? Bool) == true,
              let maskRects = Self.parseMaskRects(maskResult["rects"]),
              ((maskResult["unresolved_target_count"] as? NSNumber)?.intValue ?? 1) == 0
        else {
            if (maskResult["ok"] as? Bool) == true {
                _ = await evalBridge(
                    "window.__pcodeBrowser ? window.__pcodeBrowser.setSensitiveMask(false) : {ok: true}",
                    arguments: [:]
                )
            }
            if annotate {
                _ = await evalBridge("window.__pcodeBrowser.interact('annotate', {enabled:false})", arguments: [:])
            }
            return [
                "ok": false,
                "error": (maskResult["error"] as? String) ?? "Could not mask sensitive fields before screenshot.",
            ]
        }

        let viewportW = (maskResult["viewport_width"] as? NSNumber)?.doubleValue ?? 0
        let viewportH = (maskResult["viewport_height"] as? NSNumber)?.doubleValue ?? 0
        let viewportSize = CGSize(width: viewportW, height: viewportH)
        // Fail closed if mask rects exist but cannot be mapped reliably onto the snapshot.
        if !maskRects.isEmpty && (startState.magnification != 1 || viewportSize.width <= 0 || viewportSize.height <= 0) {
            _ = await evalBridge(
                "window.__pcodeBrowser ? window.__pcodeBrowser.setSensitiveMask(false) : {ok: true}",
                arguments: [:]
            )
            if annotate {
                _ = await evalBridge("window.__pcodeBrowser.interact('annotate', {enabled:false})", arguments: [:])
            }
            return ["ok": false, "error": "Could not map sensitive field masks onto screenshot."]
        }

        screenshotMaskDepth += 1

        let config = WKSnapshotConfiguration()
        config.afterScreenUpdates = true
        if let rect { config.rect = rect }

        var capturedImage: NSImage?
        var captureError: String?
        if isScreenshotStillValid(startState, for: view) {
            do {
                if let capturer = screenshotCapturer {
                    capturedImage = try await capturer(view, config)
                } else {
                    capturedImage = try await view.takeSnapshot(configuration: config)
                }
            } catch {
                captureError = "Screenshot failed: \(error.localizedDescription)"
            }
        }

        if annotate {
            _ = await evalBridge("window.__pcodeBrowser.interact('annotate', {enabled:false})", arguments: [:])
        }
        var unmaskResult: [String: Any] = ["ok": true, "new_unmasked_targets": 0, "layout_or_masks_changed": false]
        screenshotMaskDepth = max(0, screenshotMaskDepth - 1)
        if screenshotMaskDepth == 0 {
            unmaskResult = await evalBridge(
                "window.__pcodeBrowser ? window.__pcodeBrowser.setSensitiveMask(false) : {ok: true}",
                arguments: [:]
            )
        }

        if let captureError {
            return ["ok": false, "error": PCodeInspectorBrowserStore.sanitizeAgentText(captureError)]
        }

        let newUnmasked = (unmaskResult["new_unmasked_targets"] as? NSNumber)?.intValue ?? 1
        let layoutOrMasksChanged = (unmaskResult["layout_or_masks_changed"] as? Bool) ?? true
        // Post-capture revalidation: discard the captured image if the tab, document, access
        // gate, block epoch, scroll/layout, or sensitive mask set changed while capture was in flight.
        guard isScreenshotStillValid(startState, for: view),
              newUnmasked == 0,
              !layoutOrMasksChanged,
              let image = capturedImage
        else {
            return [
                "ok": false,
                "discarded": true,
                "error": "Screenshot discarded because tab state or access changed during capture.",
            ]
        }

        let redactionRects: [CGRect]
        let redactionViewport: CGSize
        if let rect {
            let cssScaleX = viewportSize.width / startState.boundsSize.width
            let cssScaleY = viewportSize.height / startState.boundsSize.height
            let cropCSS = CGRect(
                x: rect.origin.x * cssScaleX,
                y: rect.origin.y * cssScaleY,
                width: rect.size.width * cssScaleX,
                height: rect.size.height * cssScaleY
            )
            redactionRects = maskRects.compactMap { mask in
                let overlap = mask.intersection(cropCSS)
                guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { return nil }
                return overlap.offsetBy(dx: -cropCSS.origin.x, dy: -cropCSS.origin.y)
            }
            redactionViewport = cropCSS.size
        } else {
            redactionRects = maskRects
            redactionViewport = viewportSize
        }

        guard let png = Self.encodeRedactedScreenshotPNG(
            image,
            cssRects: redactionRects,
            viewportSize: redactionViewport
        ) else {
            return ["ok": false, "error": "Could not encode redacted screenshot PNG."]
        }

        return [
            "ok": true,
            "url": PCodeInspectorBrowserStore.agentFacingURL(currentURLString),
            "title": PCodeInspectorBrowserStore.sanitizeAgentText(pageTitle),
            "png_base64": png.base64EncodedString(),
        ]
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
        /// The document's `self.origin` is opaque or differs from `location.origin` (a sandboxed
        /// frame or a CSP-sandbox page). Such a document is never a fill target.
        var opaqueOrigin = false

        var isAuthWall: Bool { password || otp }
        var hasFillableFields: Bool { username || password || otp }
        var isFillable: Bool { hasFillableFields && !opaqueOrigin }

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
            otp: (raw["otp"] as? Bool) ?? false,
            // Fail closed: a bridge that doesn't say its origin is real counts as opaque.
            opaqueOrigin: (raw["opaque"] as? Bool) ?? true
        )
    }

    /// What trust checks judge the shown document by: the URL it committed at (never a
    /// provisional one), or for a `blob:` / `about:` document the origin it carries or
    /// inherited. Nil when nothing has committed.
    func currentTrustURL() async -> URL? {
        guard !isClosed, let url = committedURL, url.scheme != nil else { return nil }
        guard url.scheme?.lowercased() == "about" else { return PCodeBrowserTrust.trustURL(for: url) }
        // `about:blank` inherits its creator's origin, which only the document knows.
        let raw = await evalBridge("location.origin", arguments: [:], in: nil, timeoutSeconds: 2)
        guard !isClosed else { return nil }
        guard committedURL == url else { return committedURL.map { PCodeBrowserTrust.trustURL(for: $0) } }
        let origin = (raw["value"] as? String).flatMap { $0 == "null" ? nil : URL(string: $0) }
        return PCodeBrowserTrust.trustURL(for: url, origin: origin)
    }

    /// Wait for a click-triggered navigation or SPA render to settle before looking for a form.
    /// A trusted-sites prompt the navigation raised is waited out first (the user may take a
    /// while), and so is the load the user allowed, including redirects that prompt again.
    func waitForPageToSettle() async {
        // A restored page held for extensions hasn't started yet (bounded by its timeout).
        while !isClosed, let wait = extensionWait { await wait.value }
        try? await Task.sleep(nanoseconds: 300_000_000)
        var rounds = 0
        repeat {
            while !isClosed && pendingNavigationChecks > 0 {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            for _ in 0..<50 where !isClosed && _webView?.isLoading == true {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            rounds += 1
        } while !isClosed && pendingNavigationChecks > 0 && rounds < 10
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
        let form = await describeLoginForm()
        if form.isFillable {
            pageHasLoginForm = true
            return
        }
        if form.opaqueOrigin {
            pageHasLoginForm = false
            return
        }
        pageHasLoginForm = await bestEmbeddedLoginFrame() != nil
    }

    // MARK: - Embedded Login Frames

    /// A subframe document that registered itself. `frameInfo` and `origin` come from the
    /// `WKScriptMessage` WebKit delivered, never from anything the page said.
    private struct RegisteredFrame {
        let frameInfo: WKFrameInfo
        /// `WKFrameInfo.securityOrigin` as `scheme://host[:port]`.
        let origin: String
        let order: Int
        /// Its last describe timed out (say, WebKit suspended a hidden frame). Evicted first.
        var unresponsive = false
    }

    /// A subframe that shows sign-in fields, as described just now.
    struct EmbeddedLoginFrame {
        /// The frame document's bridge token; a fill refuses once another document replaced it.
        let token: String
        let frameInfo: WKFrameInfo
        /// WebKit's security origin for the frame document (`scheme://host[:port]`).
        let origin: String
        /// Origin-only URL built from that security origin. Vault items are matched against
        /// this, never against the top page.
        let pageURL: URL
        let shape: LoginFormShape
        let width: Double
        let height: Double
        /// A fill target intersects the top-level viewport.
        let isVisible: Bool

        var host: String { pageURL.host?.lowercased() ?? "" }

        var candidate: PCodeLoginFrameSelector.Candidate {
            PCodeLoginFrameSelector.Candidate(
                isMainFrame: false,
                hasFillableFields: shape.hasFillableFields,
                isVisible: isVisible,
                width: width,
                height: height
            )
        }
    }

    private func handleFrameMessage(_ message: WKScriptMessage) {
        // Popups share this configuration (and handler); only frames of this tab's view count.
        guard let view = _webView, message.webView === view, !message.frameInfo.isMainFrame,
              let body = message.body as? [String: Any],
              let token = body["token"] as? String,
              Self.isFrameToken(token)
        else { return }
        let origin = message.frameInfo.securityOrigin
        guard let originString = Self.originString(scheme: origin.protocol, host: origin.host, port: origin.port)
        else { return }
        frameRegistrationCount += 1
        registeredFrames[token] = RegisteredFrame(
            frameInfo: message.frameInfo,
            origin: originString,
            order: frameRegistrationCount
        )
        if registeredFrames.count > Self.maxRegisteredFrames {
            // Frames that stopped answering go first, so a page can't push out a live login
            // frame by stacking up suspended ones.
            let byOrder: ((key: String, value: RegisteredFrame), (key: String, value: RegisteredFrame)) -> Bool = {
                $0.value.order < $1.value.order
            }
            let victim = registeredFrames.filter { $0.value.unresponsive }.min(by: byOrder)?.key
                ?? registeredFrames.min(by: byOrder)?.key
            if let victim {
                registeredFrames.removeValue(forKey: victim)
            }
        }
    }

    /// Forgets every subframe registration. Called when the main frame commits a new document.
    func clearFrameRegistry() {
        registeredFrames.removeAll()
    }

    /// Number of subframe documents currently registered (for tests).
    var registeredFrameCount: Int { registeredFrames.count }

    nonisolated static func isFrameToken(_ token: String) -> Bool {
        token.count == 32 && token.allSatisfy { $0.isHexDigit && ($0.isNumber || $0.isLowercase) }
    }

    /// `scheme://host[:port]` the way `location.origin` spells it, for http(s) origins only.
    nonisolated static func originString(scheme: String, host: String, port: Int) -> String? {
        let scheme = scheme.lowercased()
        guard scheme == "http" || scheme == "https", !host.isEmpty else { return nil }
        var host = host.lowercased()
        if host.contains(":") && !host.hasPrefix("[") {
            host = "[\(host)]"
        }
        let defaultPort = scheme == "https" ? 443 : 80
        let portPart = (port == 0 || port == defaultPort) ? "" : ":\(port)"
        return "\(scheme)://\(host)\(portPart)"
    }

    /// Collects parallel frame descriptions until all answered, the deadline passed, the
    /// caller moved on, or the task was cancelled, whichever comes first.
    @MainActor
    private final class FrameDescribeCollector {
        var results: [Int: EmbeddedLoginFrame] = [:]
        var remaining: Int
        var continuation: CheckedContinuation<Void, Never>?
        private(set) var isFinished = false

        init(count: Int) {
            remaining = count
        }

        func deliver(_ frame: EmbeddedLoginFrame?, at index: Int) {
            guard !isFinished else { return }
            if let frame { results[index] = frame }
            remaining -= 1
            if remaining <= 0 { finish() }
        }

        func finish() {
            guard !isFinished else { return }
            isFinished = true
            continuation?.resume()
            continuation = nil
        }
    }

    /// Every registered subframe that still answers, described in its current document.
    ///
    /// Frames are asked in parallel, and the whole pass ends after `deadlineSeconds` even if a
    /// frame never answers (WebKit can suspend a hidden frame's event loop). It also ends early
    /// once `isCurrent` turns false (the user moved on) or the calling task is cancelled.
    func describeEmbeddedLoginFrames(
        deadlineSeconds: Double = PCodeBrowserTab.frameEnumerationDeadlineSeconds,
        isCurrent: @escaping @MainActor () -> Bool = { true }
    ) async -> [EmbeddedLoginFrame] {
        guard !isClosed, isCurrent(), !Task.isCancelled else { return [] }
        let ordered = registeredFrames.sorted { $0.value.order < $1.value.order }
        guard !ordered.isEmpty else { return [] }
        let collector = FrameDescribeCollector(count: ordered.count)
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                // Cancellation may already have finished the collector; never wait then.
                if collector.isFinished {
                    cont.resume()
                    return
                }
                collector.continuation = cont
                for (index, (token, entry)) in ordered.enumerated() {
                    Task { @MainActor [weak self] in
                        let frame = await self?.describeFrame(
                            registeredAs: token,
                            entry: entry,
                            timeoutSeconds: deadlineSeconds
                        )
                        collector.deliver(frame, at: index)
                    }
                }
                let deadline = Date().addingTimeInterval(deadlineSeconds)
                Task { @MainActor [weak self] in
                    while !collector.isFinished {
                        if (self?.isClosed ?? true) || !isCurrent() || Date() >= deadline {
                            collector.finish()
                            return
                        }
                        try? await Task.sleep(nanoseconds: 50_000_000)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in collector.finish() }
        }
        guard !isClosed, isCurrent(), !Task.isCancelled else { return [] }
        var seen = Set<String>()
        var frames: [EmbeddedLoginFrame] = []
        for index in ordered.indices {
            guard let frame = collector.results[index] else { continue }
            if seen.insert(frame.token).inserted {
                frames.append(frame)
            }
        }
        return frames
    }

    /// The best subframe to fill when the main frame has nothing (see `PCodeLoginFrameSelector`).
    func bestEmbeddedLoginFrame(isCurrent: @escaping @MainActor () -> Bool = { true }) async -> EmbeddedLoginFrame? {
        let frames = await describeEmbeddedLoginFrames(isCurrent: isCurrent)
        guard let index = PCodeLoginFrameSelector.pick(frames.map(\.candidate)) else { return nil }
        return frames[index]
    }

    /// Describes the frame again, only if it still shows the same document.
    func redescribe(_ frame: EmbeddedLoginFrame) async -> EmbeddedLoginFrame? {
        guard let entry = registeredFrames[frame.token],
              let current = await describeFrame(
                  registeredAs: frame.token,
                  entry: entry,
                  timeoutSeconds: Self.frameDescribeTimeoutSeconds
              ),
              current.token == frame.token
        else { return nil }
        return current
    }

    private func describeFrame(
        registeredAs token: String,
        entry: RegisteredFrame,
        timeoutSeconds: Double
    ) async -> EmbeddedLoginFrame? {
        // WebKit can suspend a hidden cross-origin frame's event loop, and then this call never
        // returns. A frame that doesn't answer in time is skipped (but kept for next time, and
        // evicted before live frames when the registry is full).
        let raw = await evalBridge(
            "window.__pcodeBrowser && window.__pcodeBrowser.describeFrame ? await window.__pcodeBrowser.describeFrame() : {ok: false}",
            arguments: [:],
            in: entry.frameInfo,
            timeoutSeconds: timeoutSeconds
        )
        if (raw["timed_out"] as? Bool) == true {
            registeredFrames[token]?.unresponsive = true
            return nil
        }
        registeredFrames[token]?.unresponsive = false
        guard (raw["ok"] as? Bool) == true, let answered = raw["token"] as? String else {
            // The frame is gone (removed, or its page navigated away). A sandboxed document
            // answers `{ok: false}` without an error and is simply never a fill target.
            if raw["error"] != nil { registeredFrames.removeValue(forKey: token) }
            return nil
        }
        // The frame now shows another document: trust only that document's own registration.
        if answered != token {
            registeredFrames.removeValue(forKey: token)
        }
        guard let current = registeredFrames[answered],
              (raw["origin"] as? String) == current.origin,
              let pageURL = URL(string: current.origin + "/")
        else { return nil }
        return EmbeddedLoginFrame(
            token: answered,
            frameInfo: current.frameInfo,
            origin: current.origin,
            pageURL: pageURL,
            shape: LoginFormShape(
                origin: current.origin,
                // The bridge sends only the origin; the frame's full URL never leaves the page.
                href: pageURL.absoluteString,
                username: (raw["username"] as? Bool) ?? false,
                password: (raw["password"] as? Bool) ?? false,
                otp: (raw["otp"] as? Bool) ?? false
            ),
            width: (raw["width"] as? Double) ?? 0,
            height: (raw["height"] as? Double) ?? 0,
            isVisible: (raw["visible"] as? Bool) ?? false
        )
    }

    /// Injects a credential into an embedded frame. The bridge there refuses unless it is still
    /// the same document (`token`) on the same origin. Secrets are never stored.
    func injectCredentials(into frame: EmbeddedLoginFrame, secret: PCodeCredentialSecret) async -> [String: Any] {
        await evalBridge(
            "window.__pcodeBrowser ? window.__pcodeBrowser.fillCredentials(origin, username, password, totp, token) : {ok: false, error: 'Browser bridge not ready.'}",
            arguments: [
                "origin": frame.origin,
                "token": frame.token,
                "username": secret.username,
                "password": secret.password,
                "totp": secret.totp,
            ],
            in: frame.frameInfo
        )
    }

    private static let closedResult: [String: Any] = ["ok": false, "error": "The browser tab was closed."]
    private static let frameDescribeTimeoutSeconds: Double = 2
    /// Overall budget for describing every registered frame (they're asked in parallel).
    static let frameEnumerationDeadlineSeconds: Double = 2

    /// `evalBridge`, but gives up after `timeoutSeconds` with `{ok: false, timed_out: true}`.
    /// The script keeps running in the page; only the wait ends.
    private func evalBridge(
        _ body: String,
        arguments: [String: Any],
        in frame: WKFrameInfo?,
        timeoutSeconds: Double
    ) async -> [String: Any] {
        final class Once {
            var done = false
        }
        let once = Once()
        return await withCheckedContinuation { (cont: CheckedContinuation<[String: Any], Never>) in
            Task { @MainActor in
                let result = await self.evalBridge(body, arguments: arguments, in: frame)
                guard !once.done else { return }
                once.done = true
                cont.resume(returning: result)
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                guard !once.done else { return }
                once.done = true
                cont.resume(returning: ["ok": false, "timed_out": true])
            }
        }
    }

    /// Runs `body` in the agent content world of the main frame, or of `frame`.
    func evalBridge(_ body: String, arguments: [String: Any], in frame: WKFrameInfo? = nil) async -> [String: Any] {
        guard !isClosed else { return Self.closedResult }
        let view = webView
        do {
            let raw = try await view.callAsyncJavaScript(
                "return (\(body));",
                arguments: arguments,
                in: frame,
                contentWorld: PCodeInspectorBrowserStore.agentWorld
            )
            if var dict = raw as? [String: Any] {
                if let err = dict["error"] as? String {
                    dict["error"] = PCodeInspectorBrowserStore.sanitizeAgentText(err)
                }
                return dict
            }
            return ["ok": true, "value": raw ?? NSNull()]
        } catch {
            return [
                "ok": false,
                "error": PCodeInspectorBrowserStore.sanitizeAgentText("Browser script error: \(error.localizedDescription)"),
            ]
        }
    }

    // MARK: - Helpers

    /// Console posts count only from the main frame of this tab's own web view: not from a
    /// subframe calling the page-world handler, and not from a popup sharing the configuration.
    func acceptsConsoleMessage(from message: WKScriptMessage) -> Bool {
        guard let view = _webView else { return false }
        return message.frameInfo.isMainFrame && message.webView === view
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
        guard !isAuthBlocked, let dict = body as? [String: Any] else { return }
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

    private func appendConsoleEntry(level: String, message: String, displayMessage: String? = nil) {
        guard !isAuthBlocked else { return }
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

    /// Records a committed main-frame document in history, unless the agent navigated there.
    /// `url` is the web view's URL when WebKit reported the commit (read then, so a later
    /// navigation can't swap in another page). Its title usually arrives later
    /// (`titleDidChange`), so a revisit keeps the stored title until then.
    private func recordCommittedPage(_ url: URL?, byAgent: Bool) {
        guard !isClosed, !byAgent, let url, PCodeBrowserHistory.key(for: url) != nil else {
            recordedURL = nil
            return
        }
        recordedURL = url
        history.record(url: url, title: nil, profileID: historyProfileID)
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
    private func updateRecordedTitle() {
        guard !isClosed, let url = recordedURL, let webView = _webView, let current = webView.url,
              PCodeBrowserHistory.key(for: current) == PCodeBrowserHistory.key(for: url),
              let title = webView.title, !title.isEmpty else { return }
        history.updateTitle(title, for: url, profileID: historyProfileID)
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

/// Picks which frame the Fill button targets: the main frame whenever it has sign-in fields,
/// otherwise the largest visible subframe big enough to hold a login form.
enum PCodeLoginFrameSelector {
    static let minimumWidth: Double = 200
    static let minimumHeight: Double = 100

    struct Candidate: Equatable {
        var isMainFrame: Bool
        var hasFillableFields: Bool
        var isVisible: Bool
        var width: Double
        var height: Double
    }

    static func qualifies(_ candidate: Candidate) -> Bool {
        guard candidate.hasFillableFields else { return false }
        if candidate.isMainFrame { return true }
        return candidate.isVisible && candidate.width >= minimumWidth && candidate.height >= minimumHeight
    }

    /// Index of the frame to fill, or nil when none qualifies.
    static func pick(_ candidates: [Candidate]) -> Int? {
        if let main = candidates.firstIndex(where: { $0.isMainFrame && qualifies($0) }) {
            return main
        }
        var best: Int?
        for (index, candidate) in candidates.enumerated() where !candidate.isMainFrame && qualifies(candidate) {
            if let current = best, candidates[current].width * candidates[current].height >= candidate.width * candidate.height {
                continue
            }
            best = index
        }
        return best
    }
}

// MARK: - WKNavigationDelegate

extension PCodeBrowserTab: WKNavigationDelegate {
    nonisolated func webView(
        _ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void
    ) {
        MainActor.assumeIsolated {
            let policy = PCodeBrowserDownloads.policy(for: navigationResponse)
            if webView === self._webView, navigationResponse.isForMainFrame {
                self.pendingMainFrameResponse = policy == .allow
                    ? PCodeBrowserPDF.ResponseInfo(response: navigationResponse.response)
                    : nil
                if policy != .allow {
                    self.syncContentBlocking(for: self.contentBlockingURL, reloadIfChanged: false)
                }
            }
            decisionHandler(policy)
        }
    }

    nonisolated func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        MainActor.assumeIsolated {
            let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
            self.downloads.start(download, triggeredByAgent: self.isAgentTriggeredDownload(isMainFrame: isMainFrame))
        }
    }

    nonisolated func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        MainActor.assumeIsolated {
            self.downloads.start(download, triggeredByAgent: self.isAgentTriggeredDownload(isMainFrame: navigationResponse.isForMainFrame))
        }
    }

    /// Trusted-sites gate for navigations the agent causes. Only the main frame is checked;
    /// subframes load freely. WebKit's own `request.url` is what gets checked, so a URL the
    /// agent wrote can't parse one way here and another way in WebKit.
    nonisolated func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        MainActor.assumeIsolated {
            let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
            let url = navigationAction.request.url
            let isExternal = url.map(Self.isExternalAppURL) ?? false
            if isMainFrame {
                self.expectHandoffNavigation(navigationAction)
                let byUser = self.takeUserLoad(navigationAction)
                    || (self.userLoadInFlight && navigationAction.navigationType == .other)
                self.mainFrameNavigationByUser = byUser
                if byUser {
                    // The user's own load from the chrome (or its server redirect): never gated,
                    // kept in history. External app links (slack://, okta-verify://, etc.) still
                    // hand off to macOS instead of failing inside WebKit with -1002.
                    self.mainFrameNavigationByAgent = false
                    if isExternal, let url {
                        self.userLoadInFlight = false
                        decisionHandler(.cancel)
                        if !self.isClosed {
                            self.handleExternalAppURL(
                                url,
                                navigationAction: navigationAction,
                                in: webView,
                                popup: nil,
                                alreadyApprovedByAgentGate: false
                            )
                        }
                        return
                    }
                    self.userLoadInFlight = true
                    if !self.isClosed && !navigationAction.shouldPerformDownload && navigationAction.targetFrame?.isMainFrame == true {
                        self.syncContentBlocking(for: url, reloadIfChanged: false)
                    }
                    decisionHandler(self.isClosed ? .cancel : (navigationAction.shouldPerformDownload ? .download : .allow))
                    return
                }
                self.userLoadInFlight = false
                self.mainFrameNavigationByAgent = self.agentIsActing
            }
            self.decideNavigation(navigationAction, in: webView, popup: nil, decisionHandler: decisionHandler)
        }
    }

    /// The origin of the frame that started a navigation, as a URL. `sourceFrame` is declared
    /// non-null but is nil for loads the app starts, so it is read without trusting that.
    static func initiatorOrigin(of navigationAction: WKNavigationAction) -> URL? {
        guard let frame = navigationAction.value(forKey: "sourceFrame") as? WKFrameInfo else { return nil }
        let origin = frame.securityOrigin
        guard !origin.host.isEmpty,
              let string = originString(scheme: origin.protocol, host: origin.host, port: origin.port)
        else { return nil }
        return URL(string: string)
    }

    /// Shared by this tab's web view and its popups (which act for the same tab and profile).
    /// Runs the trusted-sites gate when an agent action is active, and hands external app schemes
    /// (`slack://`, `com.okta.authenticator://`, `mailto:`, etc.) off to macOS even when triggered
    /// from a redirect or hidden iframe.
    func decideNavigation(
        _ navigationAction: WKNavigationAction,
        in webView: WKWebView,
        popup: PCodeBrowserPopupWindow?,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        let policy: WKNavigationActionPolicy = navigationAction.shouldPerformDownload ? .download : .allow
        guard let url = navigationAction.request.url else {
            decisionHandler(policy)
            return
        }
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        let isExternal = Self.isExternalAppURL(url)
        guard isMainFrame || isExternal else {
            decisionHandler(policy)
            return
        }
        let initiatorOrigin = Self.initiatorOrigin(of: navigationAction)
        if let check = agentNavigationGate?(url, initiatorOrigin) {
            pendingNavigationChecks += 1
            Task { @MainActor [weak self] in
                let allowed = await check.value
                guard let self else {
                    decisionHandler(.cancel)
                    return
                }
                self.pendingNavigationChecks = max(0, self.pendingNavigationChecks - 1)
                if !allowed {
                    // An agent `navigate` waiting on this load ends now with the block, rather
                    // than on a timeout (WebKit doesn't always report a policy cancel).
                    let effective = PCodeBrowserTrust.trustURL(for: url, origin: initiatorOrigin)
                    let host = PCodeInspectorBrowserStore.trustKey(for: effective)
                    self.resolveNavigation(.failure(BrowserError.blockedByUser(host)))
                    decisionHandler(.cancel)
                    return
                }
                if self.isClosed {
                    decisionHandler(.cancel)
                    return
                }
                if isExternal {
                    decisionHandler(.cancel)
                    self.handleExternalAppURL(
                        url,
                        navigationAction: navigationAction,
                        in: webView,
                        popup: popup,
                        alreadyApprovedByAgentGate: true
                    )
                } else {
                    if navigationAction.targetFrame?.isMainFrame == true && policy == .allow {
                        if let popup {
                            self.syncPopupContentBlocking(popup, for: url, reloadIfChanged: false)
                        } else {
                            self.syncContentBlocking(for: url, reloadIfChanged: false)
                        }
                    }
                    decisionHandler(policy)
                }
            }
            return
        }
        if isExternal {
            decisionHandler(.cancel)
            if !isClosed {
                // If an agent action is active and `agentNavigationGate` returned nil above,
                // the trusted-sites gate already approved this scheme in the current scope.
                handleExternalAppURL(
                    url,
                    navigationAction: navigationAction,
                    in: webView,
                    popup: popup,
                    alreadyApprovedByAgentGate: agentIsActing
                )
            }
            return
        }
        if navigationAction.targetFrame?.isMainFrame == true && policy == .allow && !isClosed {
            if let popup {
                syncPopupContentBlocking(popup, for: url, reloadIfChanged: false)
            } else {
                syncContentBlocking(for: url, reloadIfChanged: false)
            }
        }
        decisionHandler(policy)
    }

    nonisolated func webView(
        _ webView: WKWebView,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @MainActor @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        MainActor.assumeIsolated {
            self.handleAuthenticationChallenge(challenge, completionHandler: completionHandler)
        }
    }

    /// Resolves TLS client certificates (e.g. Okta Device Trust / mTLS) from the macOS Keychain
    /// off the main thread because WKWebView's `.performDefaultHandling` does not pick client
    /// identities automatically. Every other challenge (including server trust) stays on
    /// `.performDefaultHandling`.
    func handleAuthenticationChallenge(
        _ challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @MainActor @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodClientCertificate,
              challenge.previousFailureCount == 0
        else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        let host = space.host
        let distinguishedNames = space.distinguishedNames
        let resolver = clientCertificateResolver
        Task.detached(priority: .userInitiated) {
            let credential = resolver(host, distinguishedNames)
            await MainActor.run {
                if let credential {
                    completionHandler(.useCredential, credential)
                } else {
                    completionHandler(.performDefaultHandling, nil)
                }
            }
        }
    }

    nonisolated func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        MainActor.assumeIsolated {
            if webView === self._webView { self.pendingMainFrameResponse = nil }
            self.markUsed()
        }
        Task { @MainActor in
            self.syncNavigationState()
        }
    }

    nonisolated func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        MainActor.assumeIsolated {
            if webView === self._webView {
                self.syncContentBlocking(for: webView.url, reloadIfChanged: false)
                if !self.isAuthBlocked { self.activity.redirect() }
            }
        }
    }

    nonisolated func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        // Synchronously, before the new document's subframes can register (every registered
        // frame belonged to the old page), and before another navigation can commit (so the
        // URL and agent flag recorded in history are this navigation's).
        let (url, byAgent) = MainActor.assumeIsolated {
            self.cancelUpload()
            self.clearFrameRegistry()
            // "Don't allow more dialogs" lasts for that page only, as does Don't Allow for media.
            self.suppressedDialogViews.remove(ObjectIdentifier(webView))
            self.deniedMediaRequests[ObjectIdentifier(webView)] = nil
            self.userLoadInFlight = false
            self.committedURL = webView.url
            self.documentCommittedAt = Date()
            if webView === self._webView {
                self.consoleEpoch &+= 1
                if !self.consoleEntries.isEmpty {
                    self.consoleEntries.removeAll()
                }
                self.committedMainFrameResponse = self.pendingMainFrameResponse
                self.pendingMainFrameResponse = nil
                self.applySavedZoom(webView)
                self.syncContentBlocking(for: webView.url, reloadIfChanged: false)
            }
            self.resetPageTools()
            if self.resumeOnNavigation {
                if let url = webView.url, url == self.handoff?.destination {
                    self.handoff?.committedNavigation = navigation
                } else {
                    self.resumeOnNavigation = false
                }
            }
            let byAgent = self.mainFrameNavigationByAgent
                || (self.agentIsActing && !self.mainFrameNavigationByUser)
            if !self.isAuthBlocked { self.activity.navigation(byAgent: byAgent) }
            self.committedPageByAgent = byAgent
            return (webView.url, byAgent)
        }
        Task { @MainActor in
            // A tab closed since: nothing to show, and nothing goes into history.
            guard !self.isClosed else { return }
            self.syncNavigationState()
            self.recordCommittedPage(url, byAgent: byAgent)
            if !byAgent { self.endAgentControlLinger() }
            // A ring on a new document would point at something that's gone; keep the caption.
            if self.agentMark?.rect != nil { self.agentMark?.rect = nil }
            // A new document: any picker or fill status belongs to the old page.
            self.pageHasLoginForm = false
            self.onDocumentCommitted?(url)
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            self.syncNavigationState()
            // The title may match the previous page's, in which case it never changed.
            self.updateRecordedTitle()
            self.resolveNavigation(.success(()), matching: navigation)
            if self.resumeOnNavigation, let navigation, navigation === self.handoff?.committedNavigation,
               let url = webView.url, url == self.handoff?.destination, !webView.isLoading,
               self.handoff?.stillAllowed() == true {
                // Opt-in permits a native login-shape check only. No page content goes to
                // the agent, and a failed check or changed navigation leaves control here.
                let form = await self.describeLoginForm()
                guard self.resumeOnNavigation, navigation === self.handoff?.committedNavigation,
                      self.handoff?.stillAllowed() == true, !webView.isLoading, webView.url == url,
                      form.pageURL == url, !form.opaqueOrigin, !form.hasFillableFields else { return }
                self.resumeAgent()
            }
            if !self.isPausedOrWaiting && self.detectsLoginForms() {
                await self.refreshLoginFormState()
            }
            await self.loadNativePDFIfNeeded(webView)
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        MainActor.assumeIsolated { self.userLoadInFlight = false }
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
        MainActor.assumeIsolated {
            if webView === self._webView {
                self.pendingMainFrameResponse = nil
                self.syncContentBlocking(for: self.contentBlockingURL, reloadIfChanged: false)
            }
            self.userLoadInFlight = false
        }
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
            self.isPictureInPictureActive = false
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
            guard !self.isClosed else { return nil }

            // External app links (`window.open("slack://...")`, `<a target="_blank" href="com.okta.authenticator://...">`)
            // hand off directly instead of opening a dead blank popup window. Pass `popup: nil`
            // because `webView` is the opener, never a redirect-only popup to auto-close.
            if let url = navigationAction.request.url, Self.isExternalAppURL(url) {
                self.decideNavigation(navigationAction, in: webView, popup: nil) { _ in }
                return nil
            }

            // New-window requests from this tab's page to an http(s) URL without a size
            // (`<a target="_blank">`, or `window.open(url)` as Okta tiles use) open in a new
            // tab, like Safari. The tab's web view is built from WebKit's `configuration`, so
            // the opener keeps a live handle and WebKit loads the request itself (form POSTs
            // included). Sized `window.open` calls are OAuth-style popups, and an empty URL
            // means the opener will script the new window, so both get a child window sharing
            // this WKWebViewConfiguration and WKWebsiteDataStore, as do requests from inside a
            // popup. While the agent acts, link clicks stay in-pane so they remain under this
            // tab's trusted-sites gate.
            if navigationAction.targetFrame == nil,
               windowFeatures.width == nil,
               windowFeatures.height == nil,
               let url = navigationAction.request.url,
               let scheme = url.scheme?.lowercased(),
               (scheme == "http" || scheme == "https")
            {
                if webView === self._webView, !self.agentIsActing,
                   let opened = self.openInNewTab?(configuration)
                {
                    return opened
                }
                if navigationAction.navigationType == .linkActivated {
                    webView.load(navigationAction.request)
                    return nil
                }
            }

            // Give popups their own WKUserContentController so content-blocking state on the
            // opener tab and popup stay independent.
            configuration.userContentController = WKUserContentController()
            let popup = PCodeBrowserPopupWindow(
                configuration: configuration,
                windowFeatures: windowFeatures,
                openerWindow: webView.window ?? self._webView?.window,
                uiDelegate: self,
                makeGate: { [weak self] popup in
                    PopupNavigationGate(tab: self, popup: popup)
                },
                onOpenInBrowser: { [weak self] url in
                    _ = self?.externalURLOpener(url)
                },
                onClose: { [weak self] popup in
                    self?.removePopup(popup, closeWindow: false)
                }
            )
            self.popups.append(popup)
            self.syncPopupContentBlocking(popup, for: navigationAction.request.url, reloadIfChanged: false)
            popup.show()
            return popup.webView
        }
    }

    nonisolated func webViewDidClose(_ webView: WKWebView) {
        Task { @MainActor in
            if let popup = self.popups.first(where: { $0.webView === webView }) {
                self.removePopup(popup, closeWindow: true)
            }
        }
    }

    /// WebKit private `WKUIDelegatePrivate` callback invoked when a video in `webView` enters or
    /// leaves Picture-in-Picture. Scoped to this tab's own view so popup PiP doesn't clobber it.
    @objc(_webView:hasVideoInPictureInPictureDidChange:)
    nonisolated func _webView(_ webView: WKWebView, hasVideoInPictureInPictureDidChange hasVideo: Bool) {
        Task { @MainActor [weak self] in
            guard let self, webView === self._webView, self.isPictureInPictureActive != hasVideo else { return }
            self.isPictureInPictureActive = hasVideo
        }
    }

    // MARK: External App Handoff (slack://, com.okta.authenticator://, mailto:, ...)

    private func externalAppName(for appURL: URL) -> String {
        let name = FileManager.default.displayName(atPath: appURL.path)
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }

    private func externalAppSource(for navigationAction: WKNavigationAction, in webView: WKWebView) -> (key: String?, display: String) {
        let sourceFrame = navigationAction.value(forKey: "sourceFrame") as? WKFrameInfo
        let originURL: URL?
        if let sourceFrame {
            // Trust only the initiating frame's security origin: if a sandboxed iframe has an
            // opaque origin (`host == ""`), never fall back to the top-level `webView.url`,
            // which would spoof the top site's host and inherit its "Always allow" grant.
            let origin = sourceFrame.securityOrigin
            if !origin.host.isEmpty,
               let string = Self.originString(scheme: origin.protocol, host: origin.host, port: origin.port)
            {
                originURL = URL(string: string)
            } else {
                originURL = nil
            }
        } else {
            originURL = webView.url
        }
        return externalAppSource(for: originURL)
    }

    private func externalAppSource(for originURL: URL?) -> (key: String?, display: String) {
        if let originURL,
           let scheme = originURL.scheme?.lowercased(),
           scheme == "http" || scheme == "https",
           let host = originURL.host, !host.isEmpty
        {
            let port = originURL.port ?? 0
            let key = Self.originString(scheme: scheme, host: host, port: port) ?? host.lowercased()
            let display = key.hasPrefix("https://") ? String(key.dropFirst("https://".count)) : key
            return (key, display)
        }
        return (nil, "This page")
    }

    /// Hands a non-WebKit URL clicked in a native overlay (such as the PDF viewer) to macOS
    /// through the same external-app confirmation sheet used for WebKit navigations.
    func handleExternalAppURL(_ url: URL, from window: NSWindow? = nil) {
        guard !isClosed, Self.isExternalAppURL(url) else { return }
        handleExternalAppURL(
            url,
            source: externalAppSource(for: committedURL ?? _webView?.url),
            webView: _webView,
            sourceWindow: window,
            popup: nil,
            isMainTabMainFrame: false,
            alreadyApprovedByAgentGate: false
        )
    }

    /// Hands a non-WebKit URL (`slack://`, `com.okta.authenticator://`, `mailto:`, etc.) to macOS
    /// after confirming with the user (or immediately if already approved for this site & scheme
    /// or via the agent's trusted-sites gate). Closes a redirect-only popup that never committed
    /// an http(s) document once the handoff finishes.
    func handleExternalAppURL(
        _ url: URL,
        navigationAction: WKNavigationAction,
        in webView: WKWebView,
        popup: PCodeBrowserPopupWindow?,
        alreadyApprovedByAgentGate: Bool
    ) {
        let source = externalAppSource(for: navigationAction, in: webView)
        let isMainTabMainFrame = popup == nil && webView === _webView && (navigationAction.targetFrame?.isMainFrame ?? false)
        handleExternalAppURL(
            url,
            source: source,
            webView: webView,
            sourceWindow: nil,
            popup: popup,
            isMainTabMainFrame: isMainTabMainFrame,
            alreadyApprovedByAgentGate: alreadyApprovedByAgentGate
        )
    }

    private func handleExternalAppURL(
        _ url: URL,
        source: (key: String?, display: String),
        webView: WKWebView?,
        sourceWindow: NSWindow?,
        popup: PCodeBrowserPopupWindow?,
        isMainTabMainFrame: Bool,
        alreadyApprovedByAgentGate: Bool
    ) {
        let scheme = url.scheme?.lowercased() ?? "unknown"
        guard let appURL = externalURLAppResolver(url) else {
            let message = "No installed app can open \"\(scheme):\" links."
            if let popup {
                popup.showMessage(message)
            } else {
                appendConsoleEntry(level: "warn", message: message)
            }
            return
        }
        let appName = externalAppName(for: appURL)
        let allowKey = source.key.map { "\($0)|\(scheme)" }
        let dedupeKey = "\(source.key ?? "opaque")|\(scheme)"

        if alreadyApprovedByAgentGate || (allowKey.map { allowedExternalApps.contains($0) } ?? false) {
            _ = externalURLOpener(url)
            if isMainTabMainFrame, activeNavigation != nil {
                resolveNavigation(.success(()))
            }
            if let popup, !popup.hasCommittedWebPage {
                removePopup(popup, closeWindow: true)
            }
            return
        }

        guard pendingExternalAppKeys.insert(dedupeKey).inserted else {
            if let popup, !popup.hasCommittedWebPage {
                removePopup(popup, closeWindow: true)
            }
            return
        }

        let previous = lastExternalAppTask
        let task = Task { @MainActor [weak self, weak webView, weak sourceWindow, weak popup] in
            if let previous {
                _ = await previous.value
            }
            guard let self else { return }
            defer { self.pendingExternalAppKeys.remove(dedupeKey) }
            guard !self.isClosed, !Task.isCancelled else { return }
            if let popup, !self.popups.contains(where: { $0 === popup }) {
                return
            }

            // Re-check allowlist in case an earlier queued prompt granted "Always allow".
            if let allowKey, self.allowedExternalApps.contains(allowKey) {
                _ = self.externalURLOpener(url)
                if let popup, !popup.hasCommittedWebPage {
                    self.removePopup(popup, closeWindow: true)
                }
                return
            }

            let targetWindow: NSWindow? = {
                if let w = sourceWindow, w.isVisible { return w }
                if let w = webView?.window, w.isVisible { return w }
                if let w = self._webView?.window, w.isVisible { return w }
                if let w = self.pdfView?.window, w.isVisible { return w }
                return nil
            }()

            let choice: ExternalAppChoice
            let promptBlock = self.beginAgentBlock(.permissionPrompt)
            defer { self.endAgentBlock(promptBlock) }
            if let customPrompt = self.externalAppPrompt {
                choice = await customPrompt(url, appName, source.display, targetWindow)
            } else if let targetWindow {
                choice = await self.presentExternalAppSheet(
                    appName: appName,
                    scheme: scheme,
                    source: source.display,
                    canAlwaysAllow: allowKey != nil,
                    on: targetWindow,
                    for: webView ?? self._webView
                )
            } else {
                choice = ExternalAppChoice(allow: false)
            }

            guard !self.isClosed, !Task.isCancelled else { return }
            if choice.allow {
                if choice.alwaysAllow, let allowKey {
                    self.allowedExternalApps.insert(allowKey)
                }
                _ = self.externalURLOpener(url)
            }
            if let popup, !popup.hasCommittedWebPage, self.popups.contains(where: { $0 === popup }) {
                self.removePopup(popup, closeWindow: true)
            }
        }
        lastExternalAppTask = task
    }

    private func presentExternalAppSheet(
        appName: String,
        scheme: String,
        source: String,
        canAlwaysAllow: Bool,
        on window: NSWindow,
        for webView: WKWebView?
    ) async -> ExternalAppChoice {
        await withCheckedContinuation { cont in
            let alert = NSAlert()
            alert.messageText = "Allow \(source) to open \(appName)?"
            alert.informativeText = "This will open a \"\(scheme):\" link in \(appName)."
            // Cancel is the default button (Return) so a stray keypress while typing can never
            // approve a background iframe or redirect launching an external app.
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Open \(appName)")
            alert.buttons[0].keyEquivalent = "\r"
            alert.buttons[1].keyEquivalent = ""
            if canAlwaysAllow {
                alert.showsSuppressionButton = true
                alert.suppressionButton?.title = "Always allow \(source) to open \(appName)"
            }
            self.trackDialog(alert.window, on: window, for: webView)
            alert.beginSheetModal(for: window) { response in
                MainActor.assumeIsolated {
                    self.untrackDialog(alert.window)
                    let allowed = response == .alertSecondButtonReturn
                    let always = allowed && canAlwaysAllow && (alert.suppressionButton?.state == .on)
                    cont.resume(returning: ExternalAppChoice(allow: allowed, alwaysAllow: always))
                }
            }
        }
    }

    // MARK: Camera and microphone (getUserMedia)
    //
    // Who's asking comes from the requesting frame's security origin, never page data. A
    // remembered "Always Allow" (per profile and origin) grants at once; otherwise the user gets
    // one sheet per tab at a time, queued behind external-app prompts. While the agent acts on
    // this tab's page every request is denied, so a page can't stall it or get the camera
    // through it. Popups (a Meet window) are the human's and always ask.

    nonisolated func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void
    ) {
        MainActor.assumeIsolated {
            let frameOrigin = frame.securityOrigin
            self.handleMediaCaptureRequest(
                origin: Self.originString(scheme: frameOrigin.protocol, host: frameOrigin.host, port: frameOrigin.port),
                request: PCodeBrowserMediaRequest(type),
                isMainFrame: frame.isMainFrame,
                in: webView,
                decisionHandler: decisionHandler
            )
        }
    }

    /// The decision behind the WebKit callback, with the origin already taken from the frame.
    func handleMediaCaptureRequest(
        origin: String?,
        request: PCodeBrowserMediaRequest?,
        isMainFrame: Bool,
        in webView: WKWebView,
        decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void
    ) {
        let viewID = ObjectIdentifier(webView)
        let key = "\(isMainFrame ? "main" : "sub")|\(origin ?? "")|\(request?.key ?? "")"
        let permissions = settings.mediaPermissions
        let profile = historyProfileID
        let isAgentView = webView === _webView
        // A grant is for the site as the page the user is on. Embedded, the same origin asks
        // again (otherwise any page could iframe an always-allowed site and get the camera),
        // and so does a page the agent navigated to.
        let usesGrants = isMainFrame && !(isAgentView && committedPageByAgent)
        let granted: @MainActor () -> Set<PCodeBrowserMediaDevice> = {
            guard usesGrants, let origin else { return [] }
            return permissions.granted(origin: origin, profileID: profile)
        }
        let decision = PCodeBrowserMediaDecision.decide(
            origin: origin,
            request: request,
            isClosed: isClosed,
            agentActing: isAgentView && agentIsActing,
            granted: granted(),
            deniedOnPage: deniedMediaRequests[viewID]?.contains(key) ?? false
        )
        switch decision {
        case .grant:
            decisionHandler(.grant)
            return
        case .deny(let reason):
            if reason == .agentActing, let request {
                appendConsoleEntry(level: "warn", message: "Page request for \(request.label) denied while the agent is acting")
            }
            decisionHandler(.deny)
            return
        case .prompt:
            break
        }
        // `decide` only prompts with both present.
        guard let origin, let request else { decisionHandler(.deny); return }

        let pending = PendingMediaPrompt(view: viewID, key: key)
        if let waiters = pendingMediaPrompts[pending] {
            waiters.add(decisionHandler)
            return
        }
        let waiters = MediaPromptWaiters(decisionHandler)
        pendingMediaPrompts[pending] = waiters
        // Remembering a grant for an embedded frame would let any page that embeds it use the
        // camera silently, so subframes only get a one-time Allow.
        let canAlwaysAllow = isMainFrame

        let previous = lastExternalAppTask
        lastExternalAppTask = Task { @MainActor [weak self, weak webView] in
            var choice = PCodeBrowserMediaChoice.deny
            /// Only an explicit Don't Allow sticks for the page; a dismissed sheet asks again.
            var userAnswered = false
            defer {
                // Every waiting handler runs exactly once: `answer` empties the list, and
                // teardown or a closing popup may already have answered them.
                if let self, self.pendingMediaPrompts[pending] === waiters {
                    self.pendingMediaPrompts[pending] = nil
                }
                waiters.answer(choice.allows ? .grant : .deny)
            }
            if let previous { _ = await previous.value }
            guard let self, !self.isClosed, !Task.isCancelled, let webView else { return }
            if webView === self._webView, self.agentIsActing { return }
            if request.devices.isSubset(of: granted()) {
                choice = .allow // An earlier queued prompt chose Always Allow.
                return
            }

            let promptBlock = self.beginAgentBlock(.permissionPrompt)
            defer { self.endAgentBlock(promptBlock) }
            if let customPrompt = self.mediaPermissionPrompt {
                choice = await customPrompt(origin, request, canAlwaysAllow)
                userAnswered = true
            } else if let window = webView.window, window.isVisible,
                      let answer = await self.presentMediaPermissionSheet(
                          origin: origin, request: request, isMainFrame: isMainFrame,
                          canAlwaysAllow: canAlwaysAllow, on: window, for: webView)
            {
                choice = answer
                userAnswered = true
            }
            guard !self.isClosed else { choice = .deny; return }
            switch choice {
            case .alwaysAllow where canAlwaysAllow:
                permissions.grant(request.devices, origin: origin, profileID: profile)
            case .deny where userAnswered:
                self.deniedMediaRequests[viewID, default: []].insert(key)
            default:
                break
            }
        }
    }

    private func presentMediaPermissionSheet(
        origin: String,
        request: PCodeBrowserMediaRequest,
        isMainFrame: Bool,
        canAlwaysAllow: Bool,
        on window: NSWindow,
        for webView: WKWebView
    ) async -> PCodeBrowserMediaChoice? {
        await withCheckedContinuation { cont in
            let source = PCodeBrowserSitePermissionItems.display(origin)
            let alert = NSAlert()
            if isMainFrame {
                alert.messageText = "\(source) wants to use your \(request.label)"
            } else {
                let top = webView.url?.host ?? "this page"
                alert.messageText = "\(source), embedded in \(top), wants to use your \(request.label)"
            }
            alert.informativeText = canAlwaysAllow
                ? "Always Allow remembers this for the site in this profile. Revoke it from the page menu while you're on the site."
                : "Embedded pages can only be allowed once."
            // Don't Allow is the default (Return), so a stray keypress never turns on the camera.
            alert.addButton(withTitle: "Don't Allow")
            alert.addButton(withTitle: "Allow")
            alert.buttons[0].keyEquivalent = "\r"
            alert.buttons[1].keyEquivalent = ""
            if canAlwaysAllow {
                alert.addButton(withTitle: "Always Allow")
                alert.buttons[2].keyEquivalent = ""
            }
            self.trackDialog(alert.window, on: window, for: webView)
            alert.beginSheetModal(for: window) { response in
                MainActor.assumeIsolated {
                    self.untrackDialog(alert.window)
                    switch response {
                    case .alertSecondButtonReturn: cont.resume(returning: .allow)
                    case .alertThirdButtonReturn where canAlwaysAllow: cont.resume(returning: .alwaysAllow)
                    case .alertFirstButtonReturn: cont.resume(returning: .deny)
                    default: cont.resume(returning: nil) // Ended for the agent, or the tab closed.
                    }
                }
            }
        }
    }

    /// The current page's http(s) origin, the key its media grants are remembered under.
    var mediaPermissionOrigin: String? {
        guard let url = URL(string: currentURLString), let scheme = url.scheme, let host = url.host else { return nil }
        return Self.originString(scheme: scheme, host: host, port: url.port ?? 0)
    }

    /// Forgets the site's remembered camera/microphone grant in this tab's profile and stops
    /// any capture running on that site in this tab or its popups.
    func revokeMediaPermissions(origin: String) {
        settings.mediaPermissions.revoke(origin: origin, profileID: historyProfileID)
        let views = ([_webView].compactMap { $0 } + popups.map(\.webView)).filter { view in
            guard let url = view.url, let scheme = url.scheme, let host = url.host else { return false }
            return Self.originString(scheme: scheme, host: host, port: url.port ?? 0) == origin
        }
        for view in views {
            if view.cameraCaptureState != .none { view.setCameraCaptureState(.none, completionHandler: nil) }
            if view.microphoneCaptureState != .none { view.setMicrophoneCaptureState(.none, completionHandler: nil) }
        }
    }

    // MARK: JavaScript dialogs and file uploads
    //
    // WKWebView drops these unless the UI delegate implements them. They show as sheets on the
    // web view's window for the human. On the tab's own page they're answered at once while
    // the agent is acting (alert OK, confirm false, prompt and file picker nil, as WebKit's
    // default would), and one already open is dismissed when an action starts: a page can't
    // stall the agent behind a modal. Popups (OAuth) are the human's, so theirs always show.

    nonisolated func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor @Sendable () -> Void
    ) {
        MainActor.assumeIsolated {
            let alert = self.dialog(message: message, frame: frame)
            alert.addButton(withTitle: "OK")
            let shown = self.presentDialog(alert, in: webView, kind: "alert", message: message) { _ in
                completionHandler()
            }
            if !shown { completionHandler() }
        }
    }

    nonisolated func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        MainActor.assumeIsolated {
            let alert = self.dialog(message: message, frame: frame)
            alert.addButton(withTitle: "OK")
            alert.addButton(withTitle: "Cancel")
            let shown = self.presentDialog(alert, in: webView, kind: "confirm", message: message) {
                completionHandler($0 == .alertFirstButtonReturn)
            }
            if !shown { completionHandler(false) }
        }
    }

    nonisolated func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor @Sendable (String?) -> Void
    ) {
        MainActor.assumeIsolated {
            let alert = self.dialog(message: prompt, frame: frame)
            alert.addButton(withTitle: "OK")
            alert.addButton(withTitle: "Cancel")
            let field = NSTextField(string: defaultText ?? "")
            field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
            alert.accessoryView = field
            let shown = self.presentDialog(alert, in: webView, kind: "prompt", message: prompt) { response in
                completionHandler(response == .alertFirstButtonReturn ? field.stringValue : nil)
            }
            if shown {
                alert.window.makeFirstResponder(field)
            } else {
                completionHandler(nil)
            }
        }
    }

    /// A single main-frame file picker may bypass automatic dialog dismissal.
    /// Only the user's Open selection ever goes back to WebKit, never a suggested path.
    @MainActor private final class UploadRequest {
        let suggestions: String
        var panel: NSOpenPanel?
        var selectedCount: Int?

        init(paths: [String]) {
            suggestions = paths.prefix(8).map { path in
                let name = (path as NSString).lastPathComponent
                return String(name.components(separatedBy: .controlCharacters.union(.newlines)).joined().prefix(80))
            }.joined(separator: ", ")
        }
    }

    private func cancelUpload() {
        let request = pendingUpload
        pendingUpload = nil
        if request?.selectedCount == nil { request?.panel?.cancel(nil) }
    }

    func transferAction(_ action: String, params: [String: Any]) async -> [String: Any] {
        guard !isClosed else { return Self.closedResult }
        if action == "downloads" { return downloads.status() }
        guard action == "upload", let ref = params["ref"] as? String, !ref.isEmpty,
              pendingUpload == nil, !isPausedOrWaiting, let window = webView.window,
              window.isVisible, window.attachedSheet == nil,
              !suppressedDialogViews.contains(ObjectIdentifier(webView)) else {
            return ["ok": false, "error": "Upload requires a file input in the visible tab with dialogs enabled."]
        }
        let request = UploadRequest(paths: params["paths"] as? [String] ?? [])
        pendingUpload = request
        defer { if pendingUpload === request { cancelUpload() } }
        let result = await evalBridge("window.__pcodeBrowser.upload(ref)", arguments: ["ref": ref],
                                      in: nil, timeoutSeconds: 3)
        guard result["ok"] as? Bool == true || request.panel != nil else {
            return ["ok": false, "error": "Choose an enabled file input from a fresh snapshot."]
        }
        // WebKit may deliver the delegate callback after the click returns. Expire
        // an unclaimed request quickly, but let the user take time in the sheet.
        let deadline = ContinuousClock.now + .seconds(2)
        while pendingUpload === request, request.selectedCount == nil, !Task.isCancelled, !isPausedOrWaiting {
            if request.panel == nil && ContinuousClock.now >= deadline {
                return ["ok": false, "error": "The page did not open a file picker."]
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard let count = request.selectedCount, count > 0 else {
            return ["ok": false, "error": "File selection cancelled."]
        }
        return ["ok": true, "message": "User selected \(count) file(s) for the page. Check the page for upload status."]
    }

    nonisolated func webView(
        _ webView: WKWebView,
        runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor @Sendable ([URL]?) -> Void
    ) {
        MainActor.assumeIsolated {
            let request = webView === self._webView ? self.pendingUpload : nil
            let window: NSWindow
            if let request {
                let origin = frame.securityOrigin
                guard request.panel == nil, frame.isMainFrame, !parameters.allowsDirectories,
                      !self.isClosed, !self.isPausedOrWaiting,
                      Self.originString(scheme: origin.protocol, host: origin.host, port: origin.port) != nil,
                      !self.suppressedDialogViews.contains(ObjectIdentifier(webView)),
                      let parent = webView.window, parent.isVisible, parent.attachedSheet == nil else {
                    completionHandler(nil)
                    return
                }
                window = parent
            } else if let parent = self.dialogWindow(for: webView, kind: "file picker", message: "") {
                window = parent
            } else {
                completionHandler(nil)
                return
            }
            let panel = NSOpenPanel()
            panel.canChooseFiles = true
            panel.canChooseDirectories = parameters.allowsDirectories
            panel.allowsMultipleSelection = parameters.allowsMultipleSelection
            panel.message = "\(Self.dialogSource(frame)) wants to upload"
                + (parameters.allowsMultipleSelection ? " files" : " a file")
            if let request {
                request.panel = panel
                panel.prompt = "Upload"
                if !request.suggestions.isEmpty {
                    panel.message += "\nSuggested by agent: \(request.suggestions)"
                }
            }
            self.trackDialog(panel, on: window, for: webView)
            panel.beginSheetModal(for: window) { response in
                MainActor.assumeIsolated {
                    self.untrackDialog(panel)
                    let valid = request == nil || (self.pendingUpload === request && !self.isPausedOrWaiting
                        && !self.isClosed && webView.window === window && window.isVisible)
                    let urls = response == .OK && valid ? panel.urls : nil
                    request?.selectedCount = urls?.count ?? 0
                    completionHandler(urls)
                }
            }
        }
    }

    /// Longest page text a dialog shows; past it the sheet can outgrow the screen.
    private static let maxDialogMessage = 2_000

    private func dialog(message: String, frame: WKFrameInfo) -> NSAlert {
        let alert = NSAlert()
        let source = Self.dialogSource(frame)
        alert.messageText = frame.isMainFrame ? "\(source) says:" : "An embedded page at \(source) says:"
        alert.informativeText = message.count > Self.maxDialogMessage
            ? String(message.prefix(Self.maxDialogMessage)) + "…"
            : message
        // A page looping on alert() would otherwise lock the window.
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don't allow more dialogs from this page"
        return alert
    }

    /// Who's asking, as an origin (`https://` left off).
    private static func dialogSource(_ frame: WKFrameInfo) -> String {
        let origin = frame.securityOrigin
        guard let origin = originString(scheme: origin.protocol, host: origin.host, port: origin.port) else {
            return "This page"
        }
        return origin.hasPrefix("https://") ? String(origin.dropFirst("https://".count)) : origin
    }

    /// The window to show a dialog from `webView` on, or nil when it's to be answered at once:
    /// the web view isn't in a window, the user silenced its dialogs, or the agent is acting on
    /// this tab's page (logged to the console so the agent can see what it missed).
    private func dialogWindow(for webView: WKWebView, kind: String, message: String) -> NSWindow? {
        guard let window = webView.window, !suppressedDialogViews.contains(ObjectIdentifier(webView)) else {
            return nil
        }
        if webView === _webView, agentIsActing {
            let shown = message.count > 200 ? String(message.prefix(200)) + "…" : message
            appendConsoleEntry(
                level: "warn",
                message: shown.isEmpty ? "Page \(kind) dismissed automatically" : "Page \(kind) dismissed automatically: \(shown)"
            )
            return nil
        }
        return window
    }

    /// Show `alert` as a sheet, or return false (without calling `completion`) when it's to be
    /// answered at once (see `dialogWindow`).
    private func presentDialog(
        _ alert: NSAlert,
        in webView: WKWebView,
        kind: String,
        message: String,
        completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void
    ) -> Bool {
        guard let window = dialogWindow(for: webView, kind: kind, message: message) else { return false }
        trackDialog(alert.window, on: window, for: webView)
        alert.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                self.untrackDialog(alert.window)
                if alert.suppressionButton?.state == .on {
                    self.suppressedDialogViews.insert(ObjectIdentifier(webView))
                }
                completion(response)
            }
        }
        return true
    }

    private func trackDialog(_ sheet: NSWindow, on parent: NSWindow, for webView: WKWebView?) {
        openDialogs.append(OpenDialog(sheet: sheet, parent: parent, webView: webView.map(ObjectIdentifier.init)))
    }

    private func untrackDialog(_ sheet: NSWindow) {
        openDialogs.removeAll { $0.sheet === sheet }
    }

    /// Ends open dialogs with their default answer (OK, false, nil): those from `webView`, or
    /// all of them. WebKit requires each one's completion handler to run, so a dialog can't
    /// just be dropped when its window or tab goes away.
    func dismissDialogs(from webView: WKWebView? = nil) {
        let key = webView.map(ObjectIdentifier.init)
        for dialog in openDialogs where key == nil || dialog.webView == key {
            dialog.parent.endSheet(dialog.sheet, returnCode: .abort)
        }
    }

    var openDialogCount: Int { openDialogs.count }

    /// Dismisses dialogs open on the tab's own page, before an agent action starts.
    func dismissPageDialogsForAgent() {
        if let view = _webView { dismissDialogs(from: view) }
    }

    func clearSuppressedDialogs(for webView: WKWebView) {
        suppressedDialogViews.remove(ObjectIdentifier(webView))
        deniedMediaRequests[ObjectIdentifier(webView)] = nil
    }

    private func removePopup(_ popup: PCodeBrowserPopupWindow, closeWindow: Bool) {
        dismissDialogs(from: popup.webView)
        suppressedDialogViews.remove(ObjectIdentifier(popup.webView))
        let popupID = ObjectIdentifier(popup.webView)
        deniedMediaRequests[popupID] = nil
        for (pending, waiters) in pendingMediaPrompts where pending.view == popupID {
            pendingMediaPrompts[pending] = nil
            waiters.answer(.deny)
        }
        let key = ObjectIdentifier(popup.webView)
        if let ruleList = popupAttachedRuleLists.removeValue(forKey: key) {
            popup.webView.configuration.userContentController.remove(ruleList)
        }
        popups.removeAll(where: { $0 === popup })
        popup.teardown(closeWindow: closeWindow)
    }
}

/// A popup's navigation delegate: runs the owning tab's trusted-sites gate, hands off external
/// app schemes (`slack://`, `com.okta.authenticator://`), resolves mTLS client certs, and
/// surfaces load failures in the popup's banner instead of leaving a silent blank window.
private final class PopupNavigationGate: NSObject, WKNavigationDelegate {
    nonisolated func webView(
        _ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void
    ) {
        MainActor.assumeIsolated { decisionHandler(PCodeBrowserDownloads.policy(for: navigationResponse)) }
    }

    nonisolated func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        MainActor.assumeIsolated {
            let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
            let byAgent = (isMainFrame && self.mainFrameNavigationByAgent) || (self.tab?.agentIsActing ?? false)
            self.tab?.downloads.start(download, triggeredByAgent: byAgent)
        }
    }

    nonisolated func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        MainActor.assumeIsolated {
            let byAgent = (navigationResponse.isForMainFrame && self.mainFrameNavigationByAgent) || (self.tab?.agentIsActing ?? false)
            self.tab?.downloads.start(download, triggeredByAgent: byAgent)
        }
    }

    weak var tab: PCodeBrowserTab?
    weak var popup: PCodeBrowserPopupWindow?
    @MainActor private var mainFrameNavigationByAgent = false

    init(tab: PCodeBrowserTab?, popup: PCodeBrowserPopupWindow) {
        self.tab = tab
        self.popup = popup
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        MainActor.assumeIsolated {
            guard let tab, !tab.isClosed else {
                decisionHandler(.cancel)
                return
            }
            if navigationAction.targetFrame?.isMainFrame ?? true {
                self.mainFrameNavigationByAgent = tab.agentIsActing
            }
            tab.decideNavigation(navigationAction, in: webView, popup: self.popup, decisionHandler: decisionHandler)
        }
    }

    func webView(
        _ webView: WKWebView,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @MainActor @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        MainActor.assumeIsolated {
            guard let tab, !tab.isClosed else {
                completionHandler(.performDefaultHandling, nil)
                return
            }
            tab.handleAuthenticationChallenge(challenge, completionHandler: completionHandler)
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        MainActor.assumeIsolated {
            self.tab?.clearSuppressedDialogs(for: webView)
            self.popup?.recordCommit(url: webView.url)
            if let popup = self.popup {
                self.tab?.syncPopupContentBlocking(popup, for: webView.url, reloadIfChanged: false)
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        MainActor.assumeIsolated {
            self.popup?.syncState()
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        MainActor.assumeIsolated {
            self.popup?.recordFailure(error)
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        MainActor.assumeIsolated {
            self.popup?.recordFailure(error)
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        MainActor.assumeIsolated {
            self.popup?.recordContentProcessTerminated()
        }
    }
}
