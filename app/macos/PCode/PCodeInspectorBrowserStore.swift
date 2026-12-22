import AppKit
import Combine
import Foundation
import WebKit

/// One captured console log, JS error, or failed network request from the side-pane browser.
struct PCodeBrowserConsoleEntry: Identifiable, Equatable, Sendable {
    let id = UUID()
    let timestamp: Date
    let level: String
    /// Agent-safe message returned by `browser_console_logs` and Fix-in-Project briefs.
    let message: String
    /// Optional richer message for the local Console drawer (e.g. scrubbed origin + path
    /// instead of the agent's `/*/*/*` route shape). Never returned to agent tools.
    let displayMessage: String?

    init(timestamp: Date, level: String, message: String, displayMessage: String? = nil) {
        self.timestamp = timestamp
        self.level = level
        self.message = message
        self.displayMessage = displayMessage
    }

    /// Text shown and copied in the local Console drawer.
    var uiMessage: String { displayMessage ?? message }

    /// Uncaught JS errors, `console.error`, and failed fetch/XHR requests.
    var isError: Bool { level == "error" || level == "network" }
}

/// Per-pane controller and agent RPC bridge for the Inspector Browser tab.
///
/// Owns the pane's browser tabs (each a `PCodeBrowserTab` with its own `WKWebView`), which one
/// is active, the pane-wide pause / human-handoff gate, and the credential picker state.
/// Kept alive on `PCodeSessionPane` so switching between inspector tabs (`Changes`, `Files`,
/// `Browser`, ...) never reloads pages or drops in-flight OAuth/login state.
@MainActor
final class PCodeInspectorBrowserStore: NSObject, ObservableObject {
    static let agentWorld = PCodeBrowserAgentReach.makeAgentWorld()

    let openedChildTab = PassthroughSubject<(opener: UUID, child: UUID), Never>()

    /// Stable per-store identity used to scope agent handoffs/waiters on shared pinned tabs.
    let storeID = UUID()

    typealias LoginFormShape = PCodeBrowserTab.LoginFormShape
    typealias BrowserError = PCodeBrowserTab.BrowserError

    /// Tabs owned by this browser store in display order.
    /// Never empty: closing or transferring the last tab replaces it with a lazy blank tab.
    @Published private(set) var tabs: [PCodeBrowserTab] = []
    @Published private(set) var activeTabID: UUID {
        didSet {
            if oldValue != activeTabID, let boundary = settings.loginBoundary,
               boundary.store === self, boundary.source?.id == oldValue {
                boundary.pauseReview()
            }
        }
    }

    private var extensionWindows: [ObjectIdentifier: AnyObject] = [:]

    func syncExtensionWindows(closing: Bool = false) {
        guard #available(macOS 15.4, *), let host = settings.extensionHost as? PCodeBrowserExtensionHost else { return }
        host.sync(&extensionWindows, tabs: closing ? [] : tabs, activeID: activeTabID)
    }

    @Published var isAgentDriving: Bool = false

    /// Active-tab conveniences for per-tab pause / human-handoff state.
    var isWaitingForHuman: Bool { activeTab.isWaitingForHuman }
    var isPausedByUser: Bool { activeTab.isPausedByUser }
    var humanHandoffReason: String? { activeTab.humanHandoffReason }

    var hasAnyTabWaitingForHuman: Bool { tabs.contains(where: \.isWaitingForHuman) }
    var hasAnyTabPaused: Bool { tabs.contains(where: \.isLocallyPausedOrWaiting) }
    var hasAnyTabAgentDriving: Bool { isAgentDriving || tabs.contains(where: \.isAgentDriving) }

    // Password-manager fill state. Only item titles and usernames are published; secrets stay in
    // local variables on their way into the page.
    @Published var credentialChoices: [PCodeCredentialItem] = []
    @Published var isFetchingCredentials = false
    @Published var fillStatus: String?
    /// Host the picker's logins are for, with " (embedded)" when the form is in a subframe.
    @Published var credentialChoicesLabel: String = ""
    /// Shown above the picker when choosing a login also confirms filling an embedded frame
    /// from another site, or a login saved only for a parent domain of the frame's host.
    @Published var credentialConfirmation: String?
    /// Per-item notes in the picker (item id → note), e.g. a parent-domain match.
    @Published var credentialChoiceNotes: [String: String] = [:]

    /// Installed password-manager CLIs. Resolved once, on first use. Tests set it.
    lazy var installedCredentialProviders: [PCodeCredentialProviderKind] = PCodeCredentialService.availableProviders()
    var credentialProviders: [PCodeCredentialProviderKind] {
        guard !settings.loginPaused else { return [] }
        let choice = settings.settings.effectiveLoginChoice
        guard choice != .manual else { return [] }
        return choice.providers(available: installedCredentialProviders)
    }
    private var loginChoiceSubscription: AnyCancellable?
    var pendingFill: FillTarget?
    /// No shared vault session. A picker has a brief window to finish this one lookup.
    var pickerService: PCodeCredentialService?
    var pickerDeadline: ContinuousClock.Instant?
    var pickerExpiry: Task<Void, Never>?
    /// Test overrides keep real vaults and biometric prompts out of WebKit fixtures.
    var fetchSecret: ((PCodeCredentialItem, URL, Bool) async throws -> PCodeCredentialSecret)?
    var listItems: ((PCodeCredentialProviderKind, URL) async throws -> [PCodeCredentialItem])?
    /// The login last filled per profile and host (`fillMemoryKey`), for its OTP step.
    var lastFilledItemByHost: [String: PCodeCredentialItem] = [:]
    /// Bumped whenever the user moves on (switches or closes a tab, resumes, cancels), so a
    /// credential lookup or fill still in flight stops instead of acting on a page they left.
    var fillGeneration = 0
    /// Pages (profile + origin + path) already handed to the user for sign-in, so the agent
    /// isn't paused twice. Pane-wide: the same sign-in page in another tab of the same profile
    /// doesn't pause again, but one in another profile (another account) does.
    var authWallHandledPages: Set<String> = []

    var activeAgentActions = 0
    /// Re-publishes the active tab's changes, so views reading active-page state through the
    /// store (the inspector's error badge) update. Background tabs don't redraw the pane.
    private var activeTabSubscription: AnyCancellable?
    private var profileDeletionSubscription: AnyCancellable?
    /// The profile being deleted while its tabs close, so a replacement blank tab avoids it.
    private var deletingProfileID: UUID?
    /// Tabs closed in this pane, so an agent still pinned to one is told it closed rather than
    /// that it never existed.
    var closedTabIDs: Set<UUID> = []
    /// Opaque download transfer IDs from tabs closed in this pane (no paths/names/URLs),
    /// so session Results still lists downloads even after their originating tab closes.
    private(set) var closedTabTransferIDs: Set<String> = []

    /// The pane's project; picks the default profile for new tabs.
    let projectPath: String?
    /// Whether this store can be driven by an agent (`false` for the detached Global Browser).
    let supportsAgent: Bool
    let requiresTabConsent: Bool
    private var tabConsent: [UUID: Bool] = [:]
    var retired = false
    private var profileAccessSubscription: AnyCancellable?
    let settings: PCodeBrowserSettingsStore
    /// Where every tab records its visits (and the address bar's suggestions come from).
    let history: PCodeBrowserHistory

    /// Answers a trusted-sites prompt: the host (or scheme for host-less URLs) the agent wants
    /// to open and the window to attach the sheet to.
    typealias TrustPrompt = @MainActor (_ host: String, _ window: NSWindow?) async -> TrustChoice

    enum TrustChoice: Equatable, Sendable {
        /// Allow this host for the rest of the agent action that asked.
        case allowOnce
        /// Add the host to the trusted list.
        case alwaysAllow
        case block
    }

    let trustPrompt: TrustPrompt
    /// Per-tab state of the agent action(s) running on it: hosts allowed once and the host
    /// the user blocked, both reset when the last action on the tab ends.
    struct AgentScope {
        var depth = 0
        var allowedOnce: Set<String> = []
        var blockedHost: String?
        /// Hosts blocked during this action: a page retrying one doesn't ask again.
        var blocked: Set<String> = []
        /// The browser-assistant grant the action runs under. WebKit's navigation callbacks
        /// run outside its task, so the gate rebinds this to judge them by the same grant.
        var assistantGrant: PCodeBrowserAssistantGrant?
    }

    var agentScopes: [UUID: AgentScope] = [:]
    /// Per tab, the untrusted site the user allowed once for the pane agent and the tab still
    /// shows: the pane agent may keep using it there until the page leaves for another host.
    /// Assistant allow-once lives on `PCodeBrowserAssistantGrant` so principals never share it.
    var agentPageApproved: [UUID: String] = [:]
    /// Bumped whenever trust settings change (or on teardown), invalidating grant allow-once.
    var trustSettingsVersion = 0
    /// Last non-`about:` trust key committed per tab, and a counter bumped whenever it changes,
    /// so leaving a host and returning invalidates any grant's allow-once for that tab.
    var lastCommittedTrustKey: [UUID: String] = [:]
    var tabHostRevision: [UUID: Int] = [:]
    private var trustSettingsSubscription: AnyCancellable?
    /// Prompts run one at a time; a prompt for a host already being asked about by the same
    /// principal (`storeID` for the pane agent, or a grant's `ownerID`) shares the answer.
    var lastTrustPrompt: Task<TrustChoice, Never>?
    struct TrustPromptKey: Hashable {
        let ownerID: UUID
        let host: String
    }

    /// A prompt queued or showing, and the tabs waiting on its answer. When every one of them
    /// closes (or the owning grant is revoked), it is withdrawn (ends as Block), so later
    /// prompts aren't stuck behind it.
    struct PendingTrustPrompt {
        let token: UUID
        let task: Task<TrustChoice, Never>
        var waiters: Set<UUID>
    }

    var trustPromptsByHost: [TrustPromptKey: PendingTrustPrompt] = [:]

    /// - Parameters:
    ///   - projectPath: The pane's project, for its default browser profile (`nil` for Global Browser).
    ///   - supportsAgent: Whether an agent can drive tabs in this store (`false` for Global Browser).
    ///   - settings: Browser settings; `.shared` unless a test passes its own.
    ///   - history: Visit history; `.shared` unless a test passes its own.
    ///   - trustPrompt: Asks the user about an untrusted site; defaults to a sheet.
    init(
        projectPath: String? = nil,
        supportsAgent: Bool = true,
        requiresTabConsent: Bool = false,
        settings: PCodeBrowserSettingsStore? = nil,
        history: PCodeBrowserHistory? = nil,
        trustPrompt: TrustPrompt? = nil
    ) {
        let settings = settings ?? .shared
        let history = history ?? .shared
        self.projectPath = projectPath
        self.supportsAgent = supportsAgent
        self.requiresTabConsent = requiresTabConsent
        self.settings = settings
        self.history = history
        self.trustPrompt = trustPrompt ?? { host, window in
            await PCodeInspectorBrowserStore.presentTrustPrompt(host: host, window: window)
        }
        let profile = settings.defaultProfile(forProject: projectPath)
        let first = PCodeBrowserTab(
            dataStore: settings.dataStore(for: profile.id), profileID: profile.id, history: history, settings: settings,
            isPlaceholder: true)
        activeTabID = first.id
        super.init()
        adopt(first)
        tabs = [first]
        observeActiveTab()
        // Posted synchronously on the main thread before the profile's data store is removed;
        // WebKit won't remove a store a live web view still uses, so close its tabs now.
        profileDeletionSubscription = NotificationCenter.default
            .publisher(for: PCodeBrowserSettingsStore.profileWillBeDeletedNotification, object: settings)
            .sink { [weak self] note in
                guard let id = note.userInfo?["profileID"] as? UUID else { return }
                MainActor.assumeIsolated { self?.closeTabs(inProfile: id) }
            }
        // Production profiles live in a separate store. Their changes are forwarded
        // via objectWillChange, not $settings. Read after the setter finishes.
        profileAccessSubscription = settings.objectWillChange.sink { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.retired else { return }
                for tab in self.tabs where !self.profile(for: tab).allowAgent {
                    self.revokeAccess(to: tab)
                }
                self.objectWillChange.send()
            }
        }
        loginChoiceSubscription = settings.$settings.map(\.effectiveLoginChoice).removeDuplicates().dropFirst()
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.invalidateFill()
                    self?.lastFilledItemByHost.removeAll()
                }
            }
        // A site blocked in Settings takes effect even on a page the user allowed once.
        trustSettingsSubscription = settings.$settings
            .map(\.trust)
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.agentPageApproved.removeAll()
                    self.trustSettingsVersion &+= 1
                }
            }
    }

    var activeTab: PCodeBrowserTab {
        tabs.first { $0.id == activeTabID } ?? tabs[0]
    }

    func tab(withID id: UUID) -> PCodeBrowserTab? {
        tabs.first { $0.id == id }
    }

    // Active-tab conveniences for callers that predate tabs.
    var webView: WKWebView { activeTab.webView }
    var currentURLString: String { activeTab.currentURLString }
    var pageTitle: String { activeTab.pageTitle }
    var pageHasLoginForm: Bool { activeTab.pageHasLoginForm }

    func isAgentAllowed(_ tab: PCodeBrowserTab) -> Bool {
        guard !settings.isBitwardenIsolated, !settings.loginPaused else { return false }
        // Inside a browser-assistant action only its grant counts: pane consent neither
        // widens nor narrows it, and the grant is invisible outside that call tree.
        if let grant = Self.assistantGrant {
            return grant.allows(tab.id) && !retired && !tab.isClosed && self.tab(withID: tab.id) === tab
                && profile(for: tab).allowAgent
        }
        return supportsAgent && !retired && !tab.isClosed && self.tab(withID: tab.id) === tab
            && (tabConsent[tab.id] ?? !requiresTabConsent) && profile(for: tab).allowAgent
    }

    func stopPaneSharing() {
        // Consult stored consent, not the temporary denial during another owner's login.
        if let boundary = settings.loginBoundary, boundary.owner == storeID { boundary.stop() }
        for tab in tabs where tabConsent[tab.id] ?? !requiresTabConsent {
            setAgentAllowed(false, for: tab)
        }
    }

    func setAgentAllowed(_ allowed: Bool, for tab: PCodeBrowserTab) {
        guard supportsAgent, !retired, self.tab(withID: tab.id) === tab, !tab.isClosed else { return }
        if allowed {
            guard !settings.loginPaused, profile(for: tab).allowAgent else { return }
            if isFetchingCredentials || pendingFill?.tabID == tab.id {
                tab.beginAuthControl(
                    reason: "Finish filling credentials before resuming agent control.",
                    preserveHandoff: true
                )
            }
            tab.markUsed()
            tabConsent[tab.id] = true
        } else {
            tabConsent[tab.id] = false
            revokeAccess(to: tab, paneOnly: true)
        }
        objectWillChange.send()
    }

    private func revokeAccess(to tab: PCodeBrowserTab, paneOnly: Bool = false) {
        if let boundary = settings.loginBoundary, boundary.source === tab, !paneOnly || boundary.owner == storeID {
            boundary.stop()
        }
        if requiresTabConsent { tabConsent[tab.id] = nil }
        if !paneOnly || agentScopes[tab.id]?.assistantGrant == nil {
            tab.revokeAgentAccess()
        }
        tab.cancelOwnedHandoffs(ownerID: storeID)
        agentPageApproved[tab.id] = nil
        withdrawTrustPrompts(for: tab.id, ownerID: paneOnly ? storeID : nil)
    }

    /// A Space receiving a draining session's tab must outlive the pending transfer.
    private(set) var pendingTabTransfers = 0

    /// Session close revokes access synchronously. Keep the old store and its trust gate
    /// alive until any running WebKit call drains, even if the pane deinitializes first.
    func retireTabs(to destination: PCodeInspectorBrowserStore, activate: Bool = true) {
        guard !retired, destination !== self, !destination.retired,
              !settings.isBitwardenIsolated, !destination.settings.isBitwardenIsolated else { return }
        retired = true
        invalidateFill()
        let preferred = activeTabID
        for tab in tabs {
            revokeAccess(to: tab)
            tab.clearPauseState()
            if tab.agentActionLockHeld {
                let id = tab.id
                destination.pendingTabTransfers += 1
                tab.onAgentActionsDrained = { [self] in
                    destination.pendingTabTransfers -= 1
                    transferTab(id, to: destination, clearPauseState: true, activate: activate)
                }
            }
        }
        let ready = tabs.filter { (!$0.isPlaceholder || !$0.isPristineBlank) && canTransferTab($0.id) }
        if let moved = extractTabs(ids: ready.map(\.id), clearPauseState: true) {
            destination.receiveTabs(moved, preferredActiveID: activate ? preferred : nil)
        }
        syncExtensionWindows(closing: true)
        for tab in tabs where !tab.agentActionLockHeld { tab.teardown() }
    }

    func teardown() {
        guard !retired else { return }
        syncExtensionWindows(closing: true)
        tabConsent.removeAll()
        for tab in tabs {
            closedTabIDs.insert(tab.id)
            tab.teardown()
        }
        agentScopes.removeAll()
        agentPageApproved.removeAll()
        trustSettingsVersion &+= 1
        lastCommittedTrustKey.removeAll()
        tabHostRevision.removeAll()
        closedTabTransferIDs.removeAll()
        withdrawTrustPrompts(for: nil)
        // Keep the "never empty" invariant with a blank tab (its WebView is created lazily).
        let blank = makeTab(profileID: nil)
        adopt(blank)
        tabs = [blank]
        activeTabID = blank.id
        observeActiveTab()
        activeAgentActions = 0
        invalidateFill()
        lastFilledItemByHost.removeAll()
        authWallHandledPages.removeAll()
        isAgentDriving = false
    }

    // MARK: - Tabs

    /// The profile a new tab gets: `id` if that profile exists, else the project's default.
    func profileForNewTab(_ id: UUID? = nil) -> PCodeBrowserProfile {
        if let id, id != deletingProfileID, let chosen = settings.profile(id: id) {
            return chosen
        }
        let fallback = settings.defaultProfile(forProject: projectPath)
        if fallback.id == deletingProfileID {
            return settings.profile(id: PCodeBrowserProfile.defaultID) ?? .defaultProfile
        }
        return fallback
    }

    private func makeTab(profileID: UUID?, isPlaceholder: Bool = true) -> PCodeBrowserTab {
        let profile = profileForNewTab(profileID)
        return PCodeBrowserTab(
            dataStore: settings.dataStore(for: profile.id), profileID: profile.id, history: history, settings: settings,
            isPlaceholder: isPlaceholder)
    }

    /// The profile a tab belongs to. Tabs without one are Default. A profile that no longer
    /// exists (its tabs are closed on deletion, so only in a race) reads as not allowing the
    /// agent, so it fails closed.
    func profile(for tab: PCodeBrowserTab) -> PCodeBrowserProfile {
        let id = tab.profileID ?? PCodeBrowserProfile.defaultID
        return settings.profile(id: id) ?? PCodeBrowserProfile(id: id, name: "Deleted profile", allowAgent: false)
    }

    /// Opens a new tab and optionally makes it active. `profileID` picks its profile;
    /// without one (or for a profile that doesn't exist) it uses the project's default profile.
    @discardableResult
    func newTab(url: URL? = nil, profileID: UUID? = nil, activate: Bool = true) -> PCodeBrowserTab {
        let tab = makeTab(profileID: profileID, isPlaceholder: false)
        adopt(tab)
        tabs.append(tab)
        if activate {
            selectTab(tab.id)
        }
        if let url {
            _ = tab.webView.load(URLRequest(url: url))
        }
        return tab
    }

    /// Automatic navigation must not redirect untargeted actions or dismiss a credential picker.
    var canAutomaticallySwitchTabs: Bool {
        !hasAnyTabAgentDriving && !activeTab.isLocallyPausedOrWaiting && !isFetchingCredentials && pendingFill == nil
    }

    /// Opens a link the user clicked elsewhere in the session as a user load (no agent
    /// trust prompt), in the untouched blank placeholder if that's all there is and it's
    /// in the project's current profile, else in a new tab in that profile. The tab isn't
    /// activated while the agent is working, a handoff waits, or a fill is pending, since
    /// agent actions without a tab id land on the active tab.
    /// `activate: false` opens a background tab, leaving the active one alone.
    @discardableResult
    func openUserLink(_ url: URL, activate: Bool = true) -> PCodeBrowserTab {
        let profileID = profileForNewTab().id
        let reusable = isPristineBlank && (tabs[0].profileID ?? PCodeBrowserProfile.defaultID) == profileID
        let tab = reusable ? tabs[0] : newTab(profileID: profileID, activate: activate && canActivateUserLink)
        if reusable { selectTab(tab.id) }
        tab.open(url)
        return tab
    }

    /// Whether a link the user clicked may become the active tab.
    var canActivateUserLink: Bool {
        !(isAgentDriving || activeTab.isLocallyPausedOrWaiting || pendingFill != nil)
    }

    /// True when the store has only its initial untouched blank placeholder tab and no
    /// active agent scope or pending trust prompt on it.
    var isPristineBlank: Bool {
        tabs.count == 1
            && !isAgentDriving
            && !hasActiveAgentScope(for: tabs[0].id)
            && tabs[0].isPlaceholder && !tabs[0].agentActionLockHeld && tabs[0].isPristineBlank
    }

    /// A Space profile change must not turn the synthetic blank into a saved page.
    func configurePlaceholder(profileID: UUID?) {
        guard isPristineBlank, activeTab.historyProfileID != profileForNewTab(profileID).id else { return }
        let replacement = makeTab(profileID: profileID)
        receiveTabs([replacement], preferredActiveID: replacement.id)
    }

    /// Whether a single tab can be transferred to another store right now.
    /// Refused while an agent action is actively running on the tab so its trusted-sites gate
    /// and action lock cannot be stripped mid-flight.
    func canTransferTab(_ id: UUID) -> Bool {
        guard !settings.isBitwardenIsolated, !settings.loginPaused, let tab = tab(withID: id), !tab.isClosed else { return false }
        return !tab.agentActionLockHeld && !tab.isAgentDriving && !hasActiveAgentScope(for: id)
    }

    /// Whether all tabs in this store can be transferred together right now.
    func canTransferAllTabs() -> Bool {
        !tabs.isEmpty && tabs.allSatisfy { canTransferTab($0.id) }
    }

    /// Moves a single tab into `target` without reloading its `WKWebView`.
    /// Returns the transferred tab, or `nil` if the tab could not be moved (e.g. agent mid-action).
    @discardableResult
    func transferTab(
        _ id: UUID,
        to target: PCodeInspectorBrowserStore,
        clearPauseState: Bool = false,
        activate: Bool = true
    ) -> PCodeBrowserTab? {
        guard target !== self, !target.retired, !target.settings.isBitwardenIsolated else { return nil }
        guard let moved = extractTabs(ids: [id], clearPauseState: clearPauseState), let tab = moved.first else {
            return nil
        }
        target.receiveTabs([tab], preferredActiveID: activate ? tab.id : nil)
        syncExtensionWindows(closing: retired)
        return tab
    }

    /// Moves every tab in this store into `target` without reloading any `WKWebView`.
    /// Preserves the currently active tab as active in `target`.
    /// Returns the transferred tabs (empty if any tab is actively agent-driven).
    @discardableResult
    func transferAllTabs(
        to target: PCodeInspectorBrowserStore,
        clearPauseState: Bool = false
    ) -> [PCodeBrowserTab] {
        guard target !== self, !target.retired, !target.settings.isBitwardenIsolated else { return [] }
        let preferred = activeTabID
        let allIDs = tabs.map(\.id)
        guard let moved = extractTabs(ids: allIDs, clearPauseState: clearPauseState), !moved.isEmpty else {
            return []
        }
        target.receiveTabs(moved, preferredActiveID: preferred)
        syncExtensionWindows(closing: retired)
        return moved
    }

    private func extractTabs(ids: [UUID], clearPauseState: Bool) -> [PCodeBrowserTab]? {
        let idSet = Set(ids)
        guard !idSet.isEmpty else { return nil }
        let ordered = tabs.filter { idSet.contains($0.id) }
        guard ordered.count == idSet.count else { return nil }
        for tab in ordered {
            guard canTransferTab(tab.id) else {
                return nil
            }
        }

        let firstRemovedIndex = tabs.firstIndex(where: { idSet.contains($0.id) }) ?? 0
        var shouldInvalidateFill = false
        for tab in ordered {
            revokeAccess(to: tab)
            tabConsent[tab.id] = nil
            tab.markUsed()
            if clearPauseState {
                tab.clearPauseState()
            }
            if activeTabID == tab.id || pendingFill?.tabID == tab.id {
                shouldInvalidateFill = true
            }
            agentScopes[tab.id] = nil
            lastCommittedTrustKey[tab.id] = nil
            tabHostRevision[tab.id] = nil
            closedTabIDs.insert(tab.id)
        }

        tabs.removeAll { idSet.contains($0.id) }
        if tabs.isEmpty {
            let blank = makeTab(profileID: nil)
            adopt(blank)
            tabs = [blank]
            activeTabID = blank.id
        } else if idSet.contains(activeTabID) {
            activeTabID = tabs[min(firstRemovedIndex, tabs.count - 1)].id
        }

        // Register the destination before retiring the source so WebKit sees a move, not a close/open.
        observeActiveTab(transferring: true)
        if shouldInvalidateFill {
            invalidateFill()
        }
        objectWillChange.send()
        return ordered
    }

    private func receiveTabs(_ incoming: [PCodeBrowserTab], preferredActiveID: UUID?) {
        guard !incoming.isEmpty else { return }
        let placeholder = isPristineBlank ? tabs.first : nil
        if let placeholder {
            tabs.removeAll()
            agentScopes[placeholder.id] = nil
            agentPageApproved[placeholder.id] = nil
            lastCommittedTrustKey[placeholder.id] = nil
            tabHostRevision[placeholder.id] = nil
            closedTabIDs.insert(placeholder.id)
            withdrawTrustPrompts(for: placeholder.id)
        }
        for tab in incoming {
            closedTabIDs.remove(tab.id)
            // Fail closed on trust: never inherit allow-once page approvals from another store.
            agentPageApproved[tab.id] = nil
            lastCommittedTrustKey[tab.id] = tab.committedURL.flatMap {
                $0.scheme?.lowercased() == "about" ? nil : Self.trustKey(for: $0)
            }
            tabHostRevision[tab.id] = nil
            adopt(tab)
            tabs.append(tab)
        }
        // A background move must not change selection, recency or fill state in another window.
        if preferredActiveID == nil, placeholder == nil, !activeTab.isPlaceholder {
            syncExtensionWindows()
            return
        }
        if let preferredActiveID, incoming.contains(where: { $0.id == preferredActiveID }) {
            activeTabID = preferredActiveID
        } else {
            activeTabID = incoming[0].id
        }
        observeActiveTab()
        placeholder?.teardown()
        invalidateFill()
        objectWillChange.send()
    }

    func selectTab(_ id: UUID) {
        guard id != activeTabID, tab(withID: id) != nil else { return }
        activeTabID = id
        observeActiveTab()
        // The picker and fill status belong to the page the user was looking at.
        invalidateFill()
    }

    /// Closes a tab. The last tab is never closed; it is replaced with a blank tab instead.
    func closeTab(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let closing = tabs[index]
        let wasActive = activeTabID == id

        tabs.remove(at: index)

        if tabs.isEmpty {
            let blank = makeTab(profileID: closing.profileID)
            adopt(blank)
            tabs = [blank]
            activeTabID = blank.id
        } else if activeTabID == id {
            activeTabID = tabs[min(index, tabs.count - 1)].id
        }

        observeActiveTab()
        if wasActive || pendingFill?.tabID == id {
            invalidateFill()
        }
        tabConsent[id] = nil
        agentScopes[id] = nil
        agentPageApproved[id] = nil
        lastCommittedTrustKey[id] = nil
        tabHostRevision[id] = nil
        closedTabTransferIDs.formUnion(closing.downloads.recordedTransferIDs)
        closedTabIDs.insert(id)
        withdrawTrustPrompts(for: id)
        closing.teardown()
    }

    /// Closes every tab in a profile that is about to be deleted. A last tab is replaced by a
    /// blank one in another profile.
    private func closeTabs(inProfile id: UUID) {
        deletingProfileID = id
        defer { deletingProfileID = nil }
        for tab in tabs where tab.profileID == id {
            closeTab(tab.id)
        }
    }

    func hasActiveAgentScope(for tabID: UUID) -> Bool {
        (agentScopes[tabID]?.depth ?? 0) > 0
    }

    func handleDocumentCommitted(tabID: UUID, url: URL?) {
        // Allow Once covers the page until it moves to another host. `about:` documents
        // (blank, or inheriting the page's origin) don't move it anywhere.
        if let url, url.scheme?.lowercased() != "about" {
            let key = Self.trustKey(for: url)
            if lastCommittedTrustKey[tabID] != key {
                lastCommittedTrustKey[tabID] = key
                tabHostRevision[tabID, default: 0] += 1
            }
            if let approved = agentPageApproved[tabID], key != approved {
                agentPageApproved[tabID] = nil
            }
        }
        // A new document: bump fillGeneration and clear all fill state so an in-flight
        // beginFill() cannot auto-fill the newly committed origin.
        if (pendingFill?.tabID ?? activeTabID) == tabID {
            invalidateFill()
        }
    }

    private func observeActiveTab(transferring: Bool = false) {
        if !transferring { syncExtensionWindows() }
        activeTabSubscription = activeTab.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    private func adopt(_ tab: PCodeBrowserTab) {
        tab.extensionPane = self
        let tabID = tab.id
        tab.detectsLoginForms = { [weak self] in
            !(self?.credentialProviders.isEmpty ?? true)
        }
        tab.agentNavigationGate = { [weak self] url, initiatorOrigin in
            self?.agentNavigationCheck(for: url, initiatorOrigin: initiatorOrigin, tabID: tabID)
        }
        tab.isInAgentScope = { [weak self] in
            self?.hasActiveAgentScope(for: tabID) ?? false
        }
        tab.isFrameOriginApproved = { [weak self] url in
            guard let self else { return false }
            let key = Self.trustKey(for: url)
            if self.approvedPageHost(for: tabID) == key { return true }
            if let scope = self.agentScopes[tabID], scope.depth > 0, scope.allowedOnce.contains(key) {
                return true
            }
            return false
        }
        // Same profile as the opener, so the new tab keeps its signed-in session (and the
        // data store WebKit's configuration already carries). Only an opener the user is
        // looking at may switch tabs; a background page's opens land behind it.
        tab.openInNewTab = { [weak self, weak tab] configuration in
            // A deleted profile would fall back to another data store than the opener's.
            guard let self, !self.retired, let tab, !tab.isClosed else { return nil }
            let profileID = tab.profileID ?? PCodeBrowserProfile.defaultID
            guard self.profileForNewTab(profileID).id == profileID else { return nil }
            let newTab = self.newTab(profileID: profileID, activate: self.activeTabID == tab.id)
            if tab.committedPageByAgent || tab.hasRecentAgentActivity() {
                newTab.openedByAgent = true
                newTab.committedPageByAgent = true
            }
            guard let view = newTab.makeOpenedWebView(configuration) else {
                self.closeTab(newTab.id)
                return nil
            }
            // `window.opener` and the opener's handle live only in these two web views.
            tab.hasWindowOpenerLink = true
            newTab.hasWindowOpenerLink = true
            self.openedChildTab.send((tab.id, newTab.id))
            return view
        }
        tab.onDocumentCommitted = { [weak self] url in
            self?.handleDocumentCommitted(tabID: tabID, url: url)
        }
        tab.validateAgentAccess = { [weak self, weak tab] in
            guard let self, let tab else { return false }
            return self.isAgentAllowed(tab)
        }
    }

    func describe(_ tab: PCodeBrowserTab) -> [String: Any] {
        let profile = profile(for: tab)
        guard isAgentAllowed(tab) else {
            if requiresTabConsent || !supportsAgent { return ["agent_allowed": false] }
            // Listed so the agent can tell the user, but what the user has open stays private.
            return [
                "id": tab.id.uuidString,
                "profile": profile.name,
                "profile_id": profile.id.uuidString,
                "agent_allowed": false,
                "active": tab.id == activeTabID,
            ]
        }
        // A tab can redirect to a login between actions. Tab management is
        // synchronous and can't safely inspect a document for auth challenges.
        if settings.protectsAgentLogin || settings.requiresPageApproval(tab.historyProfileID) {
            return ["id": tab.id.uuidString, "active": tab.id == activeTabID, "agent_allowed": true]
        }
        let isExtensionPage = tab.isExtensionPageWebView
            || PCodeBrowserExtensions.isExtensionPage(URL(string: tab.currentURLString))
        var info: [String: Any] = [
            "id": tab.id.uuidString,
            "title": isExtensionPage ? "" : Self.sanitizeAgentText(tab.pageTitle),
            "url": isExtensionPage ? "" : Self.agentFacingURL(tab.currentURLString),
            "profile": profile.name,
            "profile_id": profile.id.uuidString,
            "agent_allowed": profile.allowAgent,
            "active": tab.id == activeTabID,
            "status": tab.isWaitingForHuman ? "waiting_for_human" : (tab.isAgentBlocked ? "paused" : "ready"),
            "handoff_kind": (tab.handoff?.kind.rawValue as Any?) ?? NSNull(),
        ]
        if tab.isAgentBlocked {
            info["block_reasons"] = tab.activeAgentBlockReasons.map(\.rawValue).sorted()
        }
        return info
    }

    /// A tab's URL as agent tools see it: without a fragment, `user:password@`, or
    /// credential/token/OTP-like query parameters.
    nonisolated static func agentFacingURL(_ raw: String) -> String {
        guard !raw.isEmpty, let url = URL(string: raw) else { return "" }
        if let key = PCodeBrowserHistory.key(for: url) { return key }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "" }
        components.fragment = nil
        components.user = nil
        components.password = nil
        if let query = components.percentEncodedQuery {
            let pairs = query.split(separator: "&", omittingEmptySubsequences: false)
            let kept = pairs.filter { pair in
                !PCodeBrowserHistory.isSensitiveQueryName(String(pair.prefix { $0 != "=" }))
            }
            components.percentEncodedQuery = nil
            guard let base = components.string else { return "" }
            return kept.isEmpty ? base : base + "?" + kept.joined(separator: "&")
        }
        return components.string ?? ""
    }

    private nonisolated static let agentSecretTokenRegex = try! NSRegularExpression(
        pattern: #"\b(?:Bearer\s+[A-Za-z0-9._\-~+/]+=*|Basic\s+[A-Za-z0-9+/]+=*|sk-[A-Za-z0-9_-]{20,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|AIza[0-9A-Za-z_-]{30,}|xox[baprs]-[A-Za-z0-9-]+)"#,
        options: [.caseInsensitive]
    )
    private nonisolated static let agentEmbeddedURLRegex = try! NSRegularExpression(
        pattern: #"https?://[^\s"'<>)\]]+"#,
        options: [.caseInsensitive]
    )
    private nonisolated static let agentQueryParamRegex = try! NSRegularExpression(
        pattern: #"([?&])([A-Za-z0-9_.\-%]+)=([^&#\s"'<>)\]]*)"#,
        options: []
    )
    private nonisolated static let agentSensitivePairRegex = try! NSRegularExpression(
        pattern: #"(\b(?:password|passwd|pwd|passcode|access_token|id_token|refresh_token|reset_token|auth_token|api_token|api_key|apikey|client_secret|session_id|totp|otp|auth_code|verification_code|security_code)\b)(\s*[=:]\s*)(?:"([^"]*)"|'([^']*)'|([^\s,;'"&)}\]]+))"#,
        options: [.caseInsensitive]
    )
    private nonisolated static let agentSensitiveJSONRegex = try! NSRegularExpression(
        pattern: #"("(?:password|passwd|pwd|passcode|token|access_token|id_token|refresh_token|reset_token|auth_token|api_token|api_key|apikey|secret|client_secret|session_id|totp|otp|auth_code|verification_code|security_code)"\s*:\s*)(?:"([^"]*)"|(-?\d+(?:\.\d+)?))"#,
        options: [.caseInsensitive]
    )

    /// Redacts secret tokens, embedded URL sensitive query parameters / fragments / userinfo,
    /// and inline credential/OTP assignments from agent-facing console output, titles, and errors.
    nonisolated static func sanitizeAgentText(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        var text = raw

        // 1. Scrub embedded http(s) URLs through `agentFacingURL` (preserving trailing punctuation).
        // If `URL(string:)` rejects a malformed URL (e.g. unescaped `{` or `|`), fail closed by
        // stripping userinfo and fragments directly; step 3 then redacts sensitive query pairs.
        let urlMatches = agentEmbeddedURLRegex.matches(
            in: text,
            range: NSRange(text.startIndex..., in: text)
        )
        for match in urlMatches.reversed() {
            guard let range = Range(match.range, in: text) else { continue }
            var candidate = String(text[range])
            var suffix = ""
            while let last = candidate.last, ".,;:!?".contains(last) {
                suffix.insert(last, at: suffix.startIndex)
                candidate.removeLast()
            }
            let sanitized = agentFacingURL(candidate)
            if !sanitized.isEmpty {
                text.replaceSubrange(range, with: sanitized + suffix)
            } else {
                var fallback = candidate.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? candidate
                if let schemeEnd = fallback.range(of: "://") {
                    let afterScheme = fallback[schemeEnd.upperBound...]
                    let pathStart = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" }) ?? afterScheme.endIndex
                    let authority = afterScheme[..<pathStart]
                    if let atIdx = authority.lastIndex(of: "@") {
                        fallback = String(fallback[..<schemeEnd.upperBound]) + String(afterScheme[afterScheme.index(after: atIdx)...])
                    }
                }
                text.replaceSubrange(range, with: fallback + suffix)
            }
        }

        // 2. Scrub Bearer/Basic/API secret tokens.
        text = agentSecretTokenRegex.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: "[REDACTED_TOKEN]"
        )

        // 3. Scrub bare query-string fragments like `?otp=123456&code=abc` in logs/errors.
        let queryMatches = agentQueryParamRegex.matches(
            in: text,
            range: NSRange(text.startIndex..., in: text)
        )
        for match in queryMatches.reversed() {
            guard let fullRange = Range(match.range, in: text),
                  let sepRange = Range(match.range(at: 1), in: text),
                  let keyRange = Range(match.range(at: 2), in: text)
            else { continue }
            let key = String(text[keyRange])
            if PCodeBrowserHistory.isSensitiveQueryName(key) {
                let sep = String(text[sepRange])
                text.replaceSubrange(fullRange, with: "\(sep)\(key)=[REDACTED]")
            }
        }

        // 4. Scrub JSON `"password": "..."` and inline `password=...` / `otp=...` pairs.
        text = agentSensitiveJSONRegex.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: "$1\"[REDACTED]\""
        )
        let pairMatches = agentSensitivePairRegex.matches(
            in: text,
            range: NSRange(text.startIndex..., in: text)
        )
        for match in pairMatches.reversed() {
            guard let fullRange = Range(match.range, in: text),
                  let keyRange = Range(match.range(at: 1), in: text),
                  let sepRange = Range(match.range(at: 2), in: text)
            else { continue }
            let key = String(text[keyRange])
            let sep = String(text[sepRange])
            let replacement: String
            if match.range(at: 3).location != NSNotFound {
                replacement = "\(key)\(sep)\"[REDACTED]\""
            } else if match.range(at: 4).location != NSNotFound {
                replacement = "\(key)\(sep)'[REDACTED]'"
            } else {
                replacement = "\(key)\(sep)[REDACTED]"
            }
            text.replaceSubrange(fullRange, with: replacement)
        }

        return text
    }

    // MARK: - User Chrome Controls

    func takeControl(tabID: UUID? = nil, reason: String? = nil) {
        let target = tabID.flatMap(tab(withID:)) ?? activeTab
        target.takeControl(reason: reason)
        objectWillChange.send()
    }

    func resumeAgent(tabID: UUID? = nil) {
        let target = tabID.flatMap(tab(withID:)) ?? activeTab
        target.resumeAgent()
        if target.id == activeTabID || pendingFill?.tabID == target.id {
            invalidateFill()
        }
        objectWillChange.send()
    }

    func cancelHumanHandoff(tabID: UUID? = nil) {
        let target = tabID.flatMap(tab(withID:)) ?? activeTab
        if let boundary = settings.loginBoundary, boundary.source === target {
            boundary.stop(declined: true)
        } else {
            target.cancelHumanHandoff()
        }
        if target.id == activeTabID || pendingFill?.tabID == target.id {
            invalidateFill()
        }
        objectWillChange.send()
    }

    /// Cancels only agent-initiated handoffs and pause waiters owned by this store (e.g., on
    /// `/browser off`), never clearing explicit user pauses (`isPausedByUser`).
    func cancelAllHumanHandoffs() {
        if settings.loginBoundary?.owner == storeID { settings.loginBoundary?.stop() }
        for tab in tabs {
            tab.cancelOwnedHandoffs(ownerID: storeID)
        }
        objectWillChange.send()
    }

    // MARK: - Helpers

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
}
