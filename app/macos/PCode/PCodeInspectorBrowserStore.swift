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
    @Published private(set) var activeTabID: UUID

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
    var hasAnyTabPaused: Bool { tabs.contains(where: \.isPausedOrWaiting) }
    var hasAnyTabAgentDriving: Bool { isAgentDriving || tabs.contains(where: \.isAgentDriving) }

    // Password-manager fill state. Only item titles and usernames are published; secrets stay in
    // local variables on their way into the page.
    @Published var credentialChoices: [PCodeCredentialItem] = []
    @Published private(set) var isFetchingCredentials = false
    @Published private(set) var fillStatus: String?
    /// Host the picker's logins are for, with " (embedded)" when the form is in a subframe.
    @Published private(set) var credentialChoicesLabel: String = ""
    /// Shown above the picker when choosing a login also confirms filling an embedded frame
    /// from another site, or a login saved only for a parent domain of the frame's host.
    @Published private(set) var credentialConfirmation: String?
    /// Per-item notes in the picker (item id → note), e.g. a parent-domain match.
    @Published private(set) var credentialChoiceNotes: [String: String] = [:]

    /// Installed password-manager CLIs. Resolved once, on first use. Tests set it.
    lazy var credentialProviders: [PCodeCredentialProviderKind] = PCodeCredentialService.availableProviders()
    private var pendingFill: FillTarget?
    /// Fetches an item's secret once the user picked it. Tests replace it to exercise the
    /// injection path without a real vault (which would prompt for Touch ID).
    var fetchSecret: (PCodeCredentialItem, URL, Bool) async throws -> PCodeCredentialSecret = { item, url, totp in
        try await PCodeCredentialService.shared.fetchSecret(item, pageURL: url, includeTOTP: totp)
    }
    /// Lists a provider's logins for a URL. Tests replace it to avoid a real vault.
    var listItems: (PCodeCredentialProviderKind, URL) async throws -> [PCodeCredentialItem] = { provider, url in
        try await PCodeCredentialService.shared.listItems(provider, pageURL: url)
    }
    /// The login last filled per profile and host (`fillMemoryKey`), for its OTP step.
    private var lastFilledItemByHost: [String: PCodeCredentialItem] = [:]
    /// Bumped whenever the user moves on (switches or closes a tab, resumes, cancels), so a
    /// credential lookup or fill still in flight stops instead of acting on a page they left.
    private var fillGeneration = 0
    /// Pages (profile + origin + path) already handed to the user for sign-in, so the agent
    /// isn't paused twice. Pane-wide: the same sign-in page in another tab of the same profile
    /// doesn't pause again, but one in another profile (another account) does.
    private var authWallHandledPages: Set<String> = []

    private var activeAgentActions = 0
    /// Re-publishes the active tab's changes, so views reading active-page state through the
    /// store (the inspector's error badge) update. Background tabs don't redraw the pane.
    private var activeTabSubscription: AnyCancellable?
    private var profileDeletionSubscription: AnyCancellable?
    /// The profile being deleted while its tabs close, so a replacement blank tab avoids it.
    private var deletingProfileID: UUID?
    /// Tabs closed in this pane, so an agent still pinned to one is told it closed rather than
    /// that it never existed.
    private var closedTabIDs: Set<UUID> = []

    /// The pane's project; picks the default profile for new tabs.
    let projectPath: String?
    /// Whether this store can be driven by an agent (`false` for the detached Global Browser).
    let supportsAgent: Bool
    private let requiresTabConsent: Bool
    private var tabConsent: [UUID: Bool] = [:]
    private var retired = false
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

    private let trustPrompt: TrustPrompt
    /// Per-tab state of the agent action(s) running on it: hosts allowed once and the host
    /// the user blocked, both reset when the last action on the tab ends.
    private struct AgentScope {
        var depth = 0
        var allowedOnce: Set<String> = []
        var blockedHost: String?
        /// Hosts blocked during this action: a page retrying one doesn't ask again.
        var blocked: Set<String> = []
        /// The browser-assistant grant the action runs under. WebKit's navigation callbacks
        /// run outside its task, so the gate rebinds this to judge them by the same grant.
        var assistantGrant: PCodeBrowserAssistantGrant?
    }

    private var agentScopes: [UUID: AgentScope] = [:]
    /// Per tab, the untrusted site the user allowed once for the pane agent and the tab still
    /// shows: the pane agent may keep using it there until the page leaves for another host.
    /// Assistant allow-once lives on `PCodeBrowserAssistantGrant` so principals never share it.
    private var agentPageApproved: [UUID: String] = [:]
    /// Bumped whenever trust settings change (or on teardown), invalidating grant allow-once.
    private var trustSettingsVersion = 0
    /// Last non-`about:` trust key committed per tab, and a counter bumped whenever it changes,
    /// so leaving a host and returning invalidates any grant's allow-once for that tab.
    private var lastCommittedTrustKey: [UUID: String] = [:]
    private var tabHostRevision: [UUID: Int] = [:]
    private var trustSettingsSubscription: AnyCancellable?
    /// Prompts run one at a time; a prompt for a host already being asked about by the same
    /// principal (`storeID` for the pane agent, or a grant's `ownerID`) shares the answer.
    private var lastTrustPrompt: Task<TrustChoice, Never>?
    private struct TrustPromptKey: Hashable {
        let ownerID: UUID
        let host: String
    }

    /// A prompt queued or showing, and the tabs waiting on its answer. When every one of them
    /// closes (or the owning grant is revoked), it is withdrawn (ends as Block), so later
    /// prompts aren't stuck behind it.
    private struct PendingTrustPrompt {
        let token: UUID
        let task: Task<TrustChoice, Never>
        var waiters: Set<UUID>
    }

    private var trustPromptsByHost: [TrustPromptKey: PendingTrustPrompt] = [:]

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
        // Inside a browser-assistant action only its grant counts: pane consent neither
        // widens nor narrows it, and the grant is invisible outside that call tree.
        if let grant = Self.assistantGrant {
            return grant.allows(tab.id) && !retired && !tab.isClosed && self.tab(withID: tab.id) === tab
                && profile(for: tab).allowAgent
        }
        return supportsAgent && !retired && !tab.isClosed && self.tab(withID: tab.id) === tab
            && (tabConsent[tab.id] ?? !requiresTabConsent) && profile(for: tab).allowAgent
    }

    func setAgentAllowed(_ allowed: Bool, for tab: PCodeBrowserTab) {
        guard supportsAgent, !retired, self.tab(withID: tab.id) === tab, !tab.isClosed else { return }
        if allowed {
            guard profile(for: tab).allowAgent else { return }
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
        if requiresTabConsent { tabConsent[tab.id] = nil }
        if !paneOnly || agentScopes[tab.id]?.assistantGrant == nil {
            tab.revokeAgentAccess()
        }
        tab.cancelOwnedHandoffs(ownerID: storeID)
        agentPageApproved[tab.id] = nil
        withdrawTrustPrompts(for: tab.id, ownerID: paneOnly ? storeID : nil)
    }

    /// Session close revokes access synchronously. Keep the old store and its trust gate
    /// alive until any running WebKit call drains, even if the pane deinitializes first.
    func retireTabs(to destination: PCodeInspectorBrowserStore) {
        guard !retired, destination !== self, !destination.retired else { return }
        retired = true
        invalidateFill()
        let preferred = activeTabID
        for tab in tabs {
            revokeAccess(to: tab)
            tab.clearPauseState()
            if tab.agentActionLockHeld {
                let id = tab.id
                tab.onAgentActionsDrained = { [self] in
                    transferTab(id, to: destination, clearPauseState: true)
                }
            }
        }
        let ready = tabs.filter { (!$0.isPlaceholder || !$0.isPristineBlank) && canTransferTab($0.id) }
        if let moved = extractTabs(ids: ready.map(\.id), clearPauseState: true) {
            destination.receiveTabs(moved, preferredActiveID: preferred)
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
        !hasAnyTabAgentDriving && !activeTab.isPausedOrWaiting && !isFetchingCredentials && pendingFill == nil
    }

    /// Opens a link the user clicked elsewhere in the session as a user load (no agent
    /// trust prompt), in the untouched blank placeholder if that's all there is and it's
    /// in the project's current profile, else in a new tab in that profile. The tab isn't
    /// activated while the agent is working, a handoff waits, or a fill is pending, since
    /// agent actions without a tab id land on the active tab.
    @discardableResult
    func openUserLink(_ url: URL) -> PCodeBrowserTab {
        let profileID = profileForNewTab().id
        let reusable = isPristineBlank && (tabs[0].profileID ?? PCodeBrowserProfile.defaultID) == profileID
        let busy = isAgentDriving || activeTab.isPausedOrWaiting || pendingFill != nil
        let tab = reusable ? tabs[0] : newTab(profileID: profileID, activate: !busy)
        if reusable { selectTab(tab.id) }
        tab.open(url)
        return tab
    }

    /// True when the store has only its initial untouched blank placeholder tab and no
    /// active agent scope or pending trust prompt on it.
    var isPristineBlank: Bool {
        tabs.count == 1
            && !isAgentDriving
            && !hasActiveAgentScope(for: tabs[0].id)
            && tabs[0].isPlaceholder && !tabs[0].agentActionLockHeld && tabs[0].isPristineBlank
    }

    /// Whether a single tab can be transferred to another store right now.
    /// Refused while an agent action is actively running on the tab so its trusted-sites gate
    /// and action lock cannot be stripped mid-flight.
    func canTransferTab(_ id: UUID) -> Bool {
        guard let tab = tab(withID: id), !tab.isClosed else { return false }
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
        clearPauseState: Bool = false
    ) -> PCodeBrowserTab? {
        guard target !== self, !target.retired else { return nil }
        guard let moved = extractTabs(ids: [id], clearPauseState: clearPauseState), let tab = moved.first else {
            return nil
        }
        target.receiveTabs([tab], preferredActiveID: tab.id)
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
        guard target !== self, !target.retired else { return [] }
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
        // Same profile as the opener, so the new tab keeps its signed-in session (and the
        // data store WebKit's configuration already carries). Only an opener the user is
        // looking at may switch tabs; a background page's opens land behind it.
        tab.openInNewTab = { [weak self, weak tab] configuration in
            // A deleted profile would fall back to another data store than the opener's.
            guard let self, !self.retired, let tab, !tab.isClosed else { return nil }
            let profileID = tab.profileID ?? PCodeBrowserProfile.defaultID
            guard self.profileForNewTab(profileID).id == profileID else { return nil }
            let newTab = self.newTab(profileID: profileID, activate: self.activeTabID == tab.id)
            guard let view = newTab.makeOpenedWebView(configuration) else {
                self.closeTab(newTab.id)
                return nil
            }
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
        var info: [String: Any] = [
            "id": tab.id.uuidString,
            "title": Self.sanitizeAgentText(tab.pageTitle),
            "url": Self.agentFacingURL(tab.currentURLString),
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
        target.cancelHumanHandoff()
        if target.id == activeTabID || pendingFill?.tabID == target.id {
            invalidateFill()
        }
        objectWillChange.send()
    }

    /// Cancels only agent-initiated handoffs and pause waiters owned by this store (e.g., on
    /// `/browser off`), never clearing explicit user pauses (`isPausedByUser`).
    func cancelAllHumanHandoffs() {
        for tab in tabs {
            tab.cancelOwnedHandoffs(ownerID: storeID)
        }
        objectWillChange.send()
    }

    // MARK: - Agent RPC Bridge

    func performRPCAction(_ action: String, params: [String: Any]) async -> [String: Any] {
        guard supportsAgent || Self.assistantGrant != nil, !retired else { return Self.accessDenied }
        if action == "open" {
            guard let tab = resolveTab(params) else { return missingTabResult(params) }
            if requiresTabConsent && !isAgentAllowed(tab) { return Self.accessDenied }
            // A restored background tab stays unloaded: its first action loads it and waits.
            if tab.deferredURL == nil { _ = tab.webView }
            if agentBlockedError(for: tab) != nil {
                // Don't reveal what the user has open in a profile the agent may not use.
                return ["ok": true, "tab_id": tab.id.uuidString, "agent_allowed": false]
            }
            if tab.isAgentBlocked {
                return tab.agentBlockedResult(for: action)
            }
            return [
                "ok": true,
                "url": Self.agentFacingURL(tab.currentURLString),
                "title": Self.sanitizeAgentText(tab.pageTitle),
                "tab_id": tab.id.uuidString,
            ]
        }

        if action == "cancel_handoff" {
            if params["tab_id"] != nil {
                guard let tab = resolveTab(params, required: true), isAgentAllowed(tab) else { return Self.accessDenied }
                tab.cancelOwnedHandoffs(ownerID: storeID)
                objectWillChange.send()
            } else {
                cancelAllHumanHandoffs()
            }
            return ["ok": true]
        }

        switch action {
        case "tabs":
            let visible = requiresTabConsent ? tabs.filter { isAgentAllowed($0) } : tabs
            return ["ok": true, "tabs": visible.map(describe)]

        case "new_tab":
            let profile = profileForNewTab()
            guard profile.allowAgent else {
                if requiresTabConsent { return Self.accessDenied }
                return [
                    "ok": false,
                    "error": "New tabs in this project use the \(profile.name) profile, which doesn't allow agent control. Ask the user to change the project's default browser profile or to open the page themselves.",
                ]
            }
            var url: URL?
            if let raw = (params["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                guard let parsed = Self.normalizeURL(raw) else {
                    return ["ok": false, "error": "Invalid URL."]
                }
                url = parsed
            }
            // Do not steal focus from a tab the user is actively filling or has paused.
            let shouldActivate = params["background"] as? Bool != true && !activeTab.isPausedOrWaiting && pendingFill == nil
            let tab = newTab(activate: shouldActivate)
            setAgentAllowed(true, for: tab)
            guard let url else {
                return ["ok": true, "tab": describe(tab), "tab_id": tab.id.uuidString]
            }
            let version = tab.agentAccessVersion
            var result = await runAgentAction("navigate", on: tab, params: ["url": url.absoluteString])
            guard version == tab.agentAccessVersion, isAgentAllowed(tab) else { return Self.accessDenied }
            if !tab.isClosed && self.tab(withID: tab.id) != nil {
                result["tab_id"] = tab.id.uuidString
            }
            return result

        case "switch_tab", "close_tab":
            guard let tab = resolveTab(params, required: true) else {
                return missingTabResult(params)
            }
            if let blocked = agentBlockedError(for: tab) {
                return ["ok": false, "error": blocked]
            }
            if action == "switch_tab" {
                if params["background"] as? Bool == true {
                    return ["ok": true, "tab": describe(tab), "tab_id": tab.id.uuidString]
                }
                if activeTab.isPausedOrWaiting || pendingFill != nil {
                    return [
                        "ok": false,
                        "error": "Cannot switch tabs while the active tab is paused for the user.",
                    ]
                }
                selectTab(tab.id)
                return ["ok": true, "tab": describe(tab), "tab_id": tab.id.uuidString]
            }
            let version = tab.agentAccessVersion
            // Never let an agent close a tab while any access-gate block is active.
            while tab.isAgentBlocked {
                if tab.shouldRefuseImmediately(
                    for: currentAgentOwnerID,
                    action: action,
                    isSecondarySession: Self.assistantGrant != nil
                ) {
                    return tab.agentBlockedResult(for: action)
                }
                let resumed = await tab.waitForResume(ownerID: currentAgentOwnerID)
                if !resumed || tab.isClosed || self.tab(withID: tab.id) == nil {
                    return ["ok": false, "error": "Cancelled by user while browser was paused."]
                }
                if let blocked = agentBlockedError(for: tab) {
                    return ["ok": false, "error": blocked]
                }
            }
            guard version == tab.agentAccessVersion else { return Self.accessDenied }
            closeTab(tab.id)
            var result: [String: Any] = ["ok": true, "closed": tab.id.uuidString]
            if !requiresTabConsent || isAgentAllowed(activeTab) { result["active_tab"] = describe(activeTab) }
            return result

        default:
            break
        }

        guard let tab = resolveTab(params) else {
            return missingTabResult(params)
        }
        // Checked now, not when the tab opened, so turning agent control off in Settings
        // applies to the very next action.
        if let blocked = agentBlockedError(for: tab) {
            let named = (params["tab_id"] as? String)?.trimmingCharacters(in: .whitespaces).isEmpty == false
            return [
                "ok": false,
                "error": named ? blocked : blocked + " It is the active tab: open a new tab with `new_tab`, or ask the user to switch to a tab the agent may use.",
            ]
        }

        let version = tab.agentAccessVersion
        // Enforce the per-tab access gate across all overlapping block reasons (human control,
        // authentication, extension popover, permission prompt). Refuse immediately during auth,
        // extension popover, permission prompt, or when a second session touches a paused tab;
        // hold same-session human-control pauses until every active block clears.
        while tab.isAgentBlocked {
            if action == "request_human" && !tab.isPausedByUser
                && !tab.shouldRefuseImmediately(
                    for: currentAgentOwnerID,
                    action: action,
                    isSecondarySession: Self.assistantGrant != nil
                )
            {
                break
            }
            if tab.shouldRefuseImmediately(
                for: currentAgentOwnerID,
                action: action,
                isSecondarySession: Self.assistantGrant != nil
            ) {
                return tab.agentBlockedResult(for: action)
            }
            let resumed = await tab.waitForResume(ownerID: currentAgentOwnerID)
            if !resumed || tab.isClosed || self.tab(withID: tab.id) == nil {
                return ["ok": false, "error": "Cancelled by user while browser was paused."]
            }
            if let blocked = agentBlockedError(for: tab) {
                return ["ok": false, "error": blocked]
            }
        }

        guard version == tab.agentAccessVersion else { return Self.accessDenied }
        // Every result names its tab, so the agent keeps acting there (see `pane_browser_capability`).
        var result: [String: Any]
        if action == "request_human" {
            let reason = (params["reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let kind = PCodeBrowserTab.Handoff.Kind(rawValue: params["kind"] as? String ?? "manual") else {
                return ["ok": false, "error": "Unknown handoff kind."]
            }
            result = await requestHumanHandoff(
                reason: reason?.isEmpty == false ? reason! : "Manual action needed in the browser.",
                tab: tab, kind: kind, params: params
            )
        } else {
            // Only the shown tab's WebView is in the window; a background one can't be captured.
            if (action == "screenshot" || action == "upload") && tab.id != activeTabID {
                guard !activeTab.isPausedOrWaiting, pendingFill == nil else {
                    return ["ok": false, "error": "Cannot reveal a background tab while the user has control."]
                }
                selectTab(tab.id)
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard version == tab.agentAccessVersion, isAgentAllowed(tab) else { return Self.accessDenied }
            result = await runAgentAction(action, on: tab, params: params)
        }
        guard version == tab.agentAccessVersion, isAgentAllowed(tab) else { return Self.accessDenied }
        result["tab_id"] = tab.id.uuidString
        return result
    }

    // MARK: - Browser Assistant

    /// The grant of the browser-assistant action running in this task, if any. Bound only by
    /// `performAssistantAction`, so a pane agent's actions never see it.
    @TaskLocal static var assistantGrant: PCodeBrowserAssistantGrant?

    /// The principal owning the current agent call: the browser-assistant grant when inside
    /// `performAssistantAction`, else this store's identity for the pane's own agent.
    private var currentAgentOwnerID: UUID { Self.assistantGrant?.ownerID ?? storeID }

    /// Page actions the browser assistant may run. No tab management, uploads or downloads:
    /// it works only in the tabs the user shared, and leaves files alone.
    nonisolated static let assistantActions: Set<String> = [
        "navigate", "snapshot", "screenshot", "click", "type", "press", "select", "check", "hover",
        "drag", "scroll_to", "fill_form", "click_at", "history", "wait_for", "scroll", "console_logs",
        "network", "timeline", "request_human",
    ]

    /// Runs a browser-assistant action on one of this store's tabs, authorized by `grant`
    /// alone (not by pane consent, and works in the agent-less Global Browser too). The
    /// trusted-sites gate, profile agent setting, pauses and handoffs all still apply.
    func performAssistantAction(
        _ action: String, params: [String: Any], grant: PCodeBrowserAssistantGrant
    ) async -> [String: Any] {
        guard Self.assistantActions.contains(action) else {
            return ["ok": false, "error": "The browser assistant can't use `\(action)`."]
        }
        guard let raw = (params["tab_id"] as? String)?.trimmingCharacters(in: .whitespaces),
              let id = UUID(uuidString: raw), grant.allows(id)
        else {
            return ["ok": false, "error": "That tab isn't shared with this request."]
        }
        guard let tab = tab(withID: id) else { return missingTabResult(params) }
        guard profile(for: tab).allowAgent else {
            return ["ok": false, "error": "This tab's profile (\(profile(for: tab).name)) doesn't allow agent control."]
        }
        grant.registerCleanup(for: storeID) { [weak self] revoked in
            self?.revokeAssistantGrant(revoked)
        }
        return await Self.$assistantGrant.withValue(grant) {
            await performRPCAction(action, params: params)
        }
    }

    /// Ends any live work started under `grant`: its handoffs and pause waiters, its pending
    /// trust prompts, and any in-flight navigation or page action whose scope belongs to it.
    /// Leaves pane-agent trust, handoffs, prompts, and active pane actions untouched.
    func revokeAssistantGrant(_ grant: PCodeBrowserAssistantGrant) {
        var revokedAny = false
        for tab in tabs where grant.tabIDs.contains(tab.id) {
            let wasWaiting = tab.isWaitingForHuman
            tab.cancelOwnedHandoffs(ownerID: grant.ownerID)
            if wasWaiting != tab.isWaitingForHuman { revokedAny = true }
            if agentScopes[tab.id]?.assistantGrant === grant {
                tab.revokeAgentAccess()
                revokedAny = true
            }
        }
        withdrawTrustPrompts(for: nil, ownerID: grant.ownerID)
        if revokedAny { objectWillChange.send() }
    }

    private static var accessDenied: [String: Any] {
        ["ok": false, "status": "cancelled", "error": "Tab unavailable for agent control."]
    }

    /// Never silently repurpose a human page. Only the untouched lazy blank can be
    /// claimed by the first agent command, otherwise create a separate agent tab.
    private func resolveTab(_ params: [String: Any], required: Bool = false) -> PCodeBrowserTab? {
        guard let raw = (params["tab_id"] as? String)?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else {
            guard !required, params["tab_id"] == nil else { return nil }
            guard requiresTabConsent, !isAgentAllowed(activeTab) else { return activeTab }
            if let shared = tabs.first(where: { isAgentAllowed($0) }) { return shared }
            guard profileForNewTab().allowAgent else { return activeTab }
            let tab = isPristineBlank && activeTab.historyProfileID == profileForNewTab().id
                ? activeTab : newTab(activate: !activeTab.isPausedOrWaiting && pendingFill == nil)
            setAgentAllowed(true, for: tab)
            return tab
        }
        guard let id = UUID(uuidString: raw) else { return nil }
        return tab(withID: id)
    }

    /// Why the agent may not act on `tab`, or nil if it may.
    func agentBlockedError(for tab: PCodeBrowserTab) -> String? {
        let profile = profile(for: tab)
        if isAgentAllowed(tab), !tab.agentActionRevoked { return nil }
        if !requiresTabConsent && !profile.allowAgent {
            return "This tab's profile (\(profile.name)) doesn't allow agent control."
        }
        return "Tab unavailable for agent control."
    }

    /// The error for a `tab_id` that names no open tab. A tab closed in this pane says so (with
    /// `tab_closed`), so an agent pinned to it knows to pick another.
    private func missingTabResult(_ params: [String: Any]) -> [String: Any] {
        guard let raw = (params["tab_id"] as? String)?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else {
            return ["ok": false, "error": "Missing tab_id."]
        }
        if let id = UUID(uuidString: raw), closedTabIDs.contains(id) {
            return ["ok": false, "error": "Browser tab \(raw) was closed.", "tab_closed": true]
        }
        return ["ok": false, "error": "No browser tab with id \(raw). Call `tabs` to list open tabs."]
    }

    private func runAgentAction(_ action: String, on tab: PCodeBrowserTab, params: [String: Any]) async -> [String: Any] {
        let version = tab.agentAccessVersion
        return await tab.withAgentActionLock {
            guard version == tab.agentAccessVersion, isAgentAllowed(tab) else {
                return ["ok": false, "error": "The browser tab was closed."]
            }
            // Refuse before starting a scope, dismissing open sheets (e.g. permission prompts),
            // or evaluating page JS if a block became active while waiting for the action lock.
            guard !tab.isAgentBlocked else {
                return tab.agentBlockedResult(for: action)
            }
            activeAgentActions += 1
            isAgentDriving = true
            defer {
                activeAgentActions = max(0, activeAgentActions - 1)
                isAgentDriving = activeAgentActions > 0
            }
            // While the scope is open, main-frame navigations on this tab (the agent's navigate,
            // or a link, form or redirect its click set off) go through the trusted-sites gate.
            beginAgentScope(tab.id)
            // An open alert/confirm/prompt blocks the page's script, so every bridge call
            // would hang behind it.
            tab.dismissPageDialogsForAgent()
            // A restored background tab loads its saved page (as the user's own load, as at
            // launch) before the page is judged or probed. Still uncommitted means unjudgeable.
            if action != "navigate", tab.deferredURL != nil {
                tab.hydrate()
                await tab.waitForPageToSettle()
                guard version == tab.agentAccessVersion, !tab.isClosed else {
                    endAgentScope(tab.id)
                    return ["ok": false, "error": "The browser tab was closed."]
                }
                guard tab.committedURL != nil else {
                    endAgentScope(tab.id)
                    return ["ok": false, "error": "The tab's page is still loading. Try again shortly."]
                }
            }
            if action != "navigate", let blocked = await checkCurrentPageTrust(tab) {
                endAgentScope(tab.id)
                return ["ok": false, "error": Self.blockedNavigationMessage(blocked), "blocked_host": blocked]
            }
            guard agentBlockedError(for: tab) == nil else {
                endAgentScope(tab.id)
                return Self.accessDenied
            }
            guard !tab.isAgentBlocked else {
                endAgentScope(tab.id)
                return tab.agentBlockedResult(for: action)
            }
            await tab.awaitPendingBridgeStateReset()
            guard !tab.isAgentBlocked, !tab.isClosed, agentBlockedError(for: tab) == nil else {
                endAgentScope(tab.id)
                return tab.isAgentBlocked ? tab.agentBlockedResult(for: action) : Self.accessDenied
            }
            let observing = Self.observedActions.contains(action)
            var conditions = action == "wait_for" ? params : (params["wait_for"] as? [String: Any] ?? [:])
            conditions.removeValue(forKey: "tab_id")
            if action == "wait_for" || params["wait_for"] != nil, let error = Self.waitError(conditions) {
                endAgentScope(tab.id)
                return ["ok": false, "error": error]
            }
            let before = observing ? await probe(tab)["summary"] as? String : nil
            let transfers = tab.downloads.status()
            let completed = transfers["completed"] as? Int ?? 0
            guard !tab.isAgentBlocked, !tab.isClosed, agentBlockedError(for: tab) == nil else {
                endAgentScope(tab.id)
                return tab.isAgentBlocked ? tab.agentBlockedResult(for: action) : ["ok": false, "error": "Tab is no longer available for agent control."]
            }
            var result: [String: Any]
            if action == "wait_for" {
                result = ["ok": true]
            } else if action == "navigate" {
                result = await agentNavigate(tab, params: params)
            } else {
                result = await tab.performAgentAction(action, params: params)
            }
            let checksAuthWall = Self.triggersAuthWallCheck(action: action, params: params, result: result)
            if (checksAuthWall || action == "navigate"), agentBlockedError(for: tab) == nil {
                // Keep the gate armed until the navigation the action caused (a click's link, or a
                // redirect a loaded page fires at once) and any prompt it raised settle, so a
                // block lands in this action's result.
                await tab.waitForPageToSettle()
            }
            if (observing || action == "wait_for"), result["ok"] as? Bool == true,
               agentScopes[tab.id]?.blockedHost == nil, agentBlockedError(for: tab) == nil {
                result = await observe(tab, conditions: conditions, before: before, completed: completed,
                                       includeSnapshot: params["return_snapshot"] as? Bool == true, result: result)
                if observing, let status = tab.downloads.status()["message"] as? String,
                   status != transfers["message"] as? String, let message = result["message"] as? String {
                    result["message"] = message + "\nDownloads: " + status
                }
            }
            let scope = endAgentScope(tab.id)
            if let host = scope.blocked {
                result["ok"] = false
                result["error"] = Self.blockedNavigationMessage(host)
                result["blocked_host"] = host
                tab.syncNavigationState()
                result["url"] = Self.agentFacingURL(tab.currentURLString)
                return result
            }
            // The action ended on a site the user allowed once in it (the agent's navigate, or a
            // click or redirect it set off): the agent may go on using that page.
            if !scope.allowedOnce.isEmpty, let url = await tab.currentTrustURL(), agentBlockedError(for: tab) == nil {
                let key = Self.trustKey(for: url)
                if scope.allowedOnce.contains(key) {
                    setApprovedPageHost(key, for: tab.id)
                }
            }
            // A failed wait doesn't undo the click: the page may be asking for sign-in
            // instead of showing the requested result.
            guard checksAuthWall, !tab.isClosed, !tab.isPausedOrWaiting, agentBlockedError(for: tab) == nil else {
                return result
            }
            return await pauseForAuthWallIfNeeded(after: action, on: tab, result: result)
        }
    }

    /// Applies the trusted-sites rules to the page the tab shows now, before the agent reads or
    /// acts on it. Returns the blocked host, or nil to go ahead.
    func checkCurrentPageTrust(_ tab: PCodeBrowserTab) async -> String? {
        // The committed document's URL, captured when WebKit commits it: not `webView.url`,
        // which shows a provisional navigation's URL before anything of it is on screen, and
        // not `currentURLString`, which is synced a beat later (stale right after a load).
        // A `blob:` or `about:` document is judged by its origin.
        for _ in 0..<3 {
            guard let url = await tab.currentTrustURL(),
                  !tab.isClosed,
                  self.tab(withID: tab.id) != nil
            else { return nil }
            let key = Self.trustKey(for: url)
            if approvedPageHost(for: tab.id) == key { return nil }
            guard let check = agentNavigationCheck(for: url, tabID: tab.id) else { return nil }
            guard await check.value else { return key }
            // Re-verify after awaiting: the tab may have closed or navigated to another host
            // while the prompt was open.
            guard !tab.isClosed, self.tab(withID: tab.id) != nil else { return key }
            guard let current = await tab.currentTrustURL(), agentBlockedError(for: tab) == nil else { return nil }
            if Self.trustKey(for: current) == key {
                setApprovedPageHost(key, for: tab.id)
                return nil
            }
        }
        if let current = await tab.currentTrustURL() {
            return Self.trustKey(for: current)
        }
        return nil
    }

    /// An agent `navigate`: asks about an untrusted site before loading anything, then loads.
    /// The load itself still goes through the WebKit policy gate (with WebKit's parsed URL),
    /// which also catches redirects.
    private func agentNavigate(_ tab: PCodeBrowserTab, params: [String: Any]) async -> [String: Any] {
        guard let raw = params["url"] as? String, let url = Self.normalizeURL(raw) else {
            return ["ok": false, "error": "Invalid URL."]
        }
        if let check = agentNavigationCheck(for: url, tabID: tab.id), !(await check.value) {
            // The block is reported once, by runAgentAction.
            return ["ok": false, "error": Self.blockedNavigationMessage(Self.trustKey(for: url))]
        }
        guard agentBlockedError(for: tab) == nil else { return Self.accessDenied }
        return await tab.performAgentAction("navigate", params: ["url": url.absoluteString])
    }

    // MARK: - Trusted Sites

    nonisolated static func blockedNavigationMessage(_ host: String) -> String {
        "The user blocked navigation to \(host)."
    }

    /// What a prompt names and Allow Once remembers: the normalized host for http(s) URLs, or
    /// the scheme (`file:`, `slack:`, etc.) for anything else. A `blob:` URL (or an `about:`
    /// document with a known `origin`) is keyed by its origin's host, as
    /// `PCodeBrowserTrust.trustURL` judges it.
    nonisolated static func trustKey(for url: URL, origin: URL? = nil) -> String {
        let url = PCodeBrowserTrust.trustURL(for: url, origin: origin)
        let scheme = url.scheme?.lowercased()
        if (scheme == "http" || scheme == "https"), let host = url.host, !host.isEmpty {
            return PCodeBrowserTrust.normalizedHost(host)
        }
        return (scheme ?? "unknown") + ":"
    }

    private func beginAgentScope(_ tabID: UUID) {
        // Actions on a tab are serialized by its agent action lock, so one scope has one principal.
        if (agentScopes[tabID]?.depth ?? 0) == 0 {
            agentScopes[tabID, default: AgentScope()].assistantGrant = Self.assistantGrant
        }
        agentScopes[tabID, default: AgentScope()].depth += 1
        objectWillChange.send()
    }

    /// Ends one agent action's scope on the tab; returns the host the user blocked during it
    /// and the hosts they allowed once.
    @discardableResult
    private func endAgentScope(_ tabID: UUID) -> (blocked: String?, allowedOnce: Set<String>) {
        guard var scope = agentScopes[tabID] else { return (nil, []) }
        scope.depth -= 1
        if scope.depth <= 0 {
            agentScopes[tabID] = nil
        } else {
            agentScopes[tabID] = scope
        }
        objectWillChange.send()
        return (scope.blockedHost, scope.allowedOnce)
    }

    /// The trusted-sites gate for `url` on a tab: nil when the navigation may go ahead now
    /// (no agent action is running there, the site is trusted, it was allowed once in this
    /// action, or the tab is on that site with the user's Allow Once), else a task resolving
    /// to whether the user allowed it. `initiatorOrigin` is the origin of the frame that
    /// started the navigation, which an `about:blank` document inherits.
    func agentNavigationCheck(for url: URL, initiatorOrigin: URL? = nil, tabID: UUID) -> Task<Bool, Never>? {
        // Called from WebKit, outside the action's task: rebind its assistant grant (if any) so
        // the check and the prompt task it starts judge access by the grant, not pane consent.
        if Self.assistantGrant == nil, let grant = agentScopes[tabID]?.assistantGrant {
            return Self.$assistantGrant.withValue(grant) {
                checkAgentNavigation(for: url, initiatorOrigin: initiatorOrigin, tabID: tabID)
            }
        }
        return checkAgentNavigation(for: url, initiatorOrigin: initiatorOrigin, tabID: tabID)
    }

    private func pageApprovalToken(for tabID: UUID) -> PCodeBrowserAssistantGrant.PageApprovalToken {
        .init(storeID: storeID, trustRevision: trustSettingsVersion, hostRevision: tabHostRevision[tabID] ?? 0)
    }

    private func approvedPageHost(for tabID: UUID) -> String? {
        if let grant = Self.assistantGrant {
            return grant.approvedPageHost(for: tabID, matching: pageApprovalToken(for: tabID))
        }
        return agentPageApproved[tabID]
    }

    private func setApprovedPageHost(_ key: String, for tabID: UUID) {
        if let grant = Self.assistantGrant {
            if lastCommittedTrustKey[tabID] == nil { lastCommittedTrustKey[tabID] = key }
            grant.approvePage(key, for: tabID, token: pageApprovalToken(for: tabID))
        } else {
            agentPageApproved[tabID] = key
        }
    }

    private func checkAgentNavigation(for url: URL, initiatorOrigin: URL?, tabID: UUID) -> Task<Bool, Never>? {
        guard let scope = agentScopes[tabID], scope.depth > 0 else { return nil }
        guard let tab = tab(withID: tabID), agentBlockedError(for: tab) == nil else { return Task { false } }
        let version = tab.agentAccessVersion
        let url = PCodeBrowserTrust.trustURL(for: url, origin: initiatorOrigin)
        guard settings.trust.decision(for: url, isMainFrame: true) == .prompt else { return nil }
        let key = Self.trustKey(for: url)
        if scope.allowedOnce.contains(key) || approvedPageHost(for: tabID) == key { return nil }
        if scope.blocked.contains(key) { return Task { false } }
        let window = tab.loadedWebView?.window ?? activeTab.loadedWebView?.window
        return Task { @MainActor [weak self] in
            guard let self, version == tab.agentAccessVersion, self.isAgentAllowed(tab) else { return false }
            // A prior prompt can finish between the navigation callback and this task.
            guard let current = self.agentScopes[tabID], current.assistantGrant === Self.assistantGrant,
                  !current.blocked.contains(key) else { return false }
            if current.allowedOnce.contains(key) { return true }
            let choice = await self.askTrust(key: key, url: url, window: window, tabID: tabID)
            guard version == tab.agentAccessVersion, self.isAgentAllowed(tab),
                  self.agentScopes[tabID]?.assistantGrant === Self.assistantGrant else { return false }
            switch choice {
            case .allowOnce:
                self.agentScopes[tabID]?.allowedOnce.insert(key)
                return true
            case .alwaysAllow:
                return true
            case .block:
                self.agentScopes[tabID]?.blockedHost = key
                self.agentScopes[tabID]?.blocked.insert(key)
                return false
            }
        }
    }

    /// Shows one prompt at a time; asking about a host that is already being asked about
    /// by the same principal shares that answer.
    private func askTrust(key: String, url: URL, window: NSWindow?, tabID: UUID) async -> TrustChoice {
        let promptKey = TrustPromptKey(ownerID: currentAgentOwnerID, host: key)
        if let existing = trustPromptsByHost[promptKey] {
            trustPromptsByHost[promptKey]?.waiters.insert(tabID)
            let joinBlock = tab(withID: tabID)?.beginAgentBlock(.permissionPrompt, ownerID: currentAgentOwnerID)
            defer {
                if let joinBlock { tab(withID: tabID)?.endAgentBlock(joinBlock) }
            }
            return await existing.task.value
        }
        let previous = lastTrustPrompt
        let token = UUID()
        let task = Task { @MainActor [weak self] () -> TrustChoice in
            _ = await previous?.value
            guard let self else { return .block }
            // Withdrawn while queued: every tab that asked has closed, or the grant was revoked.
            if Task.isCancelled || Self.assistantGrant?.isRevoked == true { return .block }
            // An earlier prompt may have trusted this host (Always Allow) while this one waited.
            if self.settings.trust.decision(for: url, isMainFrame: true) == .allowed { return .alwaysAllow }
            let promptOwner = self.currentAgentOwnerID
            let promptBlock = self.tab(withID: tabID)?.beginAgentBlock(.permissionPrompt, ownerID: promptOwner)
            defer {
                if let promptBlock {
                    self.tab(withID: tabID)?.endAgentBlock(promptBlock)
                }
            }
            let choice = await self.trustPrompt(key, window)
            // Withdrawn while showing: the sheet ended as Block, and a closed tab's or
            // cancelled request's answer never trusts a site.
            if Task.isCancelled || Self.assistantGrant?.isRevoked == true { return .block }
            if choice == .alwaysAllow {
                if key.hasSuffix(":") || !self.settings.alwaysTrust(host: key) {
                    // No storable host (a `file:`, `data:`, or app-scheme URL): it only counts for this action.
                    return .allowOnce
                }
            }
            return choice
        }
        lastTrustPrompt = task
        trustPromptsByHost[promptKey] = PendingTrustPrompt(token: token, task: task, waiters: [tabID])
        let choice = await task.value
        // Dropped here, not when the prompt task ends: the caller records the answer (a
        // block in its scope) without suspending after this, so a navigation WebKit asks about
        // in between shares this answer instead of prompting again. Never kept longer, so a
        // later ask never reuses a stale answer.
        if trustPromptsByHost[promptKey]?.token == token { trustPromptsByHost[promptKey] = nil }
        return choice
    }

    /// Withdraws pending prompts matching `tabID` (or any tab when nil) and `ownerID` (or any
    /// owner when nil). A prompt another waiter still needs stays.
    private func withdrawTrustPrompts(for tabID: UUID?, ownerID: UUID? = nil) {
        for (promptKey, var pending) in trustPromptsByHost {
            if let ownerID, promptKey.ownerID != ownerID { continue }
            if let tabID {
                guard pending.waiters.remove(tabID) != nil else { continue }
                guard pending.waiters.isEmpty else {
                    trustPromptsByHost[promptKey] = pending
                    continue
                }
            }
            trustPromptsByHost[promptKey] = nil
            pending.task.cancel()
        }
    }

    /// An unanswered prompt blocks after this long, so a hidden sheet can't hold a navigation
    /// (and the agent action) forever.
    static let trustPromptTimeoutSeconds: UInt64 = 300

    /// The default prompt: a sheet on the browser's window. Block is the default button, so a
    /// stray Return never lets the agent through.
    static func presentTrustPrompt(host: String, window: NSWindow?) async -> TrustChoice {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "The agent wants to open \(host)"
        alert.informativeText = "This site isn't in your trusted sites. Allow Once lets the agent use it in this tab until the tab leaves the site."
        alert.addButton(withTitle: "Block")
        alert.addButton(withTitle: "Allow Once")
        alert.addButton(withTitle: "Always Allow")
        alert.buttons[0].keyEquivalent = "\r"
        alert.buttons[1].keyEquivalent = ""
        let map: (NSApplication.ModalResponse) -> TrustChoice = { response in
            switch response {
            case .alertSecondButtonReturn: return .allowOnce
            case .alertThirdButtonReturn: return .alwaysAllow
            default: return .block
            }
        }
        guard let window = window ?? NSApp.keyWindow ?? NSApp.mainWindow else {
            return map(alert.runModal())
        }
        let timeout = Task { @MainActor [weak window, weak alert] in
            try? await Task.sleep(nanoseconds: trustPromptTimeoutSeconds * 1_000_000_000)
            guard !Task.isCancelled, let window, let sheet = alert?.window, window.attachedSheet === sheet else { return }
            window.endSheet(sheet, returnCode: .abort)
        }
        defer { timeout.cancel() }
        if Task.isCancelled { return .block }
        // Withdrawn (the tab that asked closed): end the sheet as Block.
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                alert.beginSheetModal(for: window) { response in
                    cont.resume(returning: map(response))
                }
            }
        } onCancel: {
            Task { @MainActor [weak window, weak alert] in
                guard let window, let sheet = alert?.window, window.attachedSheet === sheet else { return }
                window.endSheet(sheet, returnCode: .abort)
            }
        }
    }

    /// Agent actions after which a newly shown sign-in form pauses the agent for the user.
    static func triggersAuthWallCheck(action: String, params: [String: Any], result: [String: Any]) -> Bool {
        guard (result["ok"] as? Bool) == true else { return false }
        switch action {
        case "navigate", "click", "press", "click_at", "history", "select", "check", "drag", "fill_form", "upload": return true
        case "type": return (params["submit"] as? Bool) == true
        default: return false
        }
    }

    private func handoffPageAllowed(_ tab: PCodeBrowserTab) -> Bool {
        guard !tab.isClosed, self.tab(withID: tab.id) != nil, agentBlockedError(for: tab) == nil,
              let url = tab.committedURL, ["http", "https"].contains(url.scheme ?? ""),
              !tab.webView.isLoading, tab.webView.url == url else { return false }
        return settings.trust.decision(for: url, isMainFrame: true) == .allowed
            || approvedPageHost(for: tab.id) == Self.trustKey(for: url)
    }

    private func requestHumanHandoff(
        reason: String, tab: PCodeBrowserTab, kind: PCodeBrowserTab.Handoff.Kind, params: [String: Any] = [:]
    ) async -> [String: Any] {
        guard self.tab(withID: tab.id) != nil, !tab.isClosed else {
            return ["ok": false, "status": "cancelled", "error": "The browser tab was closed."]
        }
        guard !tab.isPausedOrWaiting else {
            return ["ok": false, "status": "cancelled", "error": "This tab is already waiting for the user."]
        }
        // Bring a pinned background tab forward, without interrupting a different handoff or Fill.
        if !activeTab.isPausedOrWaiting && pendingFill == nil { selectTab(tab.id) }
        let version = tab.agentAccessVersion
        var highlighted = false
        if let ref = params["ref"] as? String, !ref.isEmpty {
            highlighted = await tab.withAgentActionLock {
                guard version == tab.agentAccessVersion, !tab.isPausedOrWaiting, handoffPageAllowed(tab) else { return false }
                beginAgentScope(tab.id)
                defer { endAgentScope(tab.id) }
                let result = await tab.evalBridge(
                    "window.__pcodeBrowser?.peek(ref, 'handoff')", arguments: ["ref": ref]
                )
                return result["ok"] as? Bool == true
            }
            guard version == tab.agentAccessVersion, !tab.isPausedOrWaiting, !tab.isClosed, self.tab(withID: tab.id) != nil,
                  agentBlockedError(for: tab) == nil else {
                return ["ok": false, "status": "cancelled", "error": "Tab unavailable for handoff."]
            }
        }
        var details = PCodeBrowserTab.Handoff(
            kind: kind, nextStep: params["next_step"] as? String, highlighted: highlighted,
            resumeOnNavigation: params["resume_on_navigation"] as? Bool == true && !tab.pageHasLoginForm && handoffPageAllowed(tab)
        )
        let grant = Self.assistantGrant
        let isAssistant = grant != nil
        details.stillAllowed = { [weak self, weak tab, weak grant] in
            guard let self, let tab else { return false }
            if isAssistant {
                guard let grant else { return false }
                return Self.$assistantGrant.withValue(grant) {
                    self.activeTabID == tab.id && self.handoffPageAllowed(tab)
                }
            }
            return self.activeTabID == tab.id && self.handoffPageAllowed(tab)
        }
        objectWillChange.send()
        let status = await tab.requestHumanHandoff(reason: reason, ownerID: currentAgentOwnerID, details: details)
        objectWillChange.send()
        guard self.tab(withID: tab.id) != nil, !tab.isClosed else {
            return ["ok": false, "status": "cancelled", "error": "The browser tab was closed or detached."]
        }
        await tab.awaitPendingBridgeStateReset()
        if tab.isAgentBlocked {
            return tab.agentBlockedResult(for: "request_human")
        }
        tab.syncNavigationState()
        return [
            "ok": status == "resumed",
            "status": status,
            "url": Self.agentFacingURL(tab.currentURLString),
            "title": Self.sanitizeAgentText(tab.pageTitle),
            "error": status == "resumed" ? NSNull() : "Human handoff \(status).",
        ]
    }

    // MARK: - Auth Wall

    /// Origin + path, so `/login?next=a` and `/login?next=b` count as the same sign-in page.
    static func authWallKey(for url: URL) -> String {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.query = nil
        components?.fragment = nil
        components?.user = nil
        components?.password = nil
        return components?.string ?? url.absoluteString
    }

    /// `authWallKey(for:)` within one profile: profiles hold different accounts on one site,
    /// so signing in under one doesn't sign in the other.
    static func authWallKey(for url: URL, profileID: UUID) -> String {
        profileID.uuidString + " " + authWallKey(for: url)
    }

    /// Where the login just filled on `host` is remembered for its OTP step, per profile.
    static func fillMemoryKey(host: String, profileID: UUID) -> String {
        profileID.uuidString + " " + host
    }

    /// Hands the browser to the user when the agent lands on a sign-in page it hasn't seen yet.
    private func pauseForAuthWallIfNeeded(
        after action: String,
        on tab: PCodeBrowserTab,
        result: [String: Any]
    ) async -> [String: Any] {
        // runAgentAction already waited for a click's navigation to settle.
        guard !tab.isPausedOrWaiting, handoffPageAllowed(tab) else { return result }
        let form = await tab.describeLoginForm()
        // A tab closed mid-action can't be handed to the user.
        guard form.isAuthWall, let url = form.pageURL, agentBlockedError(for: tab) == nil else { return result }
        let key = Self.authWallKey(for: url, profileID: tab.historyProfileID)
        guard !authWallHandledPages.contains(key) else { return result }
        tab.pageHasLoginForm = true

        let host = url.host ?? "this page"
        let status: String
        if tab.isAgentBlocked {
            // If an independent block (extension popover, permission prompt, auth, or another
            // session's pause) became active while describing the form, refuse instead of waiting
            // on a waiter that won't be resumed by that owner.
            if tab.shouldRefuseImmediately(
                for: currentAgentOwnerID,
                action: action,
                isSecondarySession: Self.assistantGrant != nil
            ) {
                return tab.agentBlockedResult(for: action)
            }
            // The user already has this tab (Take Control, Fill, or another handoff): upgrade to
            // an authentication block so console capture is suppressed and post-auth cleanup runs
            // on resume, without replacing their banner.
            tab.ensureAuthBlock()
            let resumed = await tab.waitForResume(ownerID: currentAgentOwnerID)
            status = resumed ? "resumed" : "cancelled"
        } else {
            let fillHint = credentialProviders.isEmpty ? "" : " (or click Fill)"
            let handoff = await requestHumanHandoff(
                reason: "Sign-in required on \(host). Sign in here\(fillHint), then click Resume Agent.",
                tab: tab, kind: .login
            )
            if handoff["blocked"] as? Bool == true {
                return handoff
            }
            status = (handoff["status"] as? String) ?? "cancelled"
        }
        // A tab closed or detached during handoff must not run post-handoff JS or leak its URL/title.
        guard self.tab(withID: tab.id) != nil, !tab.isClosed else {
            var detached = result
            detached["ok"] = false
            detached["auth_wall"] = ["status": "cancelled", "host": host]
            detached["error"] = "The browser tab was closed or detached during sign-in."
            return detached
        }
        if tab.isAgentBlocked {
            return tab.agentBlockedResult(for: action)
        }
        // Only a completed handoff counts; after a cancel the agent is paused again next time.
        if status == "resumed" {
            authWallHandledPages.insert(key)
        }
        tab.syncNavigationState()
        var merged = result
        merged["auth_wall"] = ["status": status, "host": host]
        merged["url"] = Self.agentFacingURL(tab.currentURLString)
        merged["title"] = Self.sanitizeAgentText(tab.pageTitle)
        if status == "resumed", !tab.isPausedOrWaiting, handoffPageAllowed(tab) {
            merged["has_password_field"] = await tab.describeLoginForm().isAuthWall
        }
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
        let lower = activeTab.currentURLString.lowercased()
        return !isFetchingCredentials && (lower.hasPrefix("http://") || lower.hasPrefix("https://"))
    }

    func beginFill() {
        guard canFill else { return }
        let tab = activeTab
        let expectedCommittedURL = tab.committedURL
        if isAgentAllowed(tab) {
            tab.beginAuthControl(
                reason: "Agent paused while you fill credentials. Submit the form, then click Resume Agent.",
                preserveHandoff: true
            )
            objectWillChange.send()
        }
        credentialChoices = []
        isFetchingCredentials = true
        fillStatus = "Looking up logins…"
        let generation = fillGeneration
        Task { @MainActor [weak self] in
            await self?.lookUpCredentials(
                in: tab,
                generation: generation,
                expectedCommittedURL: expectedCommittedURL
            )
            self?.isFetchingCredentials = false
        }
    }

    func clearFillStatus() {
        fillStatus = nil
    }

    /// Picker click. Choosing a login the picker offered is the user's explicit confirmation,
    /// which is what an embedded frame from another site (or a parent-domain match) needs.
    func chooseCredential(_ item: PCodeCredentialItem) {
        let offered = credentialChoices.contains(item)
        credentialChoices = []
        guard offered, let pending = pendingFill, !isFetchingCredentials, let tab = tab(withID: pending.tabID) else { return }
        isFetchingCredentials = true
        let generation = fillGeneration
        Task { @MainActor [weak self] in
            await self?.fill(item, target: pending, in: tab, generation: generation, confirmed: true)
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
        credentialConfirmation = nil
        credentialChoiceNotes = [:]
        fillStatus = nil
        pendingFill = nil
    }

    /// Clears fill state and stops any lookup or fill still running for it.
    private func invalidateFill() {
        fillGeneration += 1
        clearFillState()
    }

    /// Where a fill goes: the main document, or one embedded frame matched on its own origin.
    struct FillTarget {
        let tabID: UUID
        /// What vault items are matched against: the main document's URL, or the frame's
        /// WebKit security origin. Never the top page's URL for a frame.
        let url: URL
        let origin: String
        let frame: PCodeBrowserTab.EmbeddedLoginFrame?
        /// Host of the top document the frame is embedded in (the page's own host otherwise).
        var topHost: String = ""
        /// The top document's URL, for comparing scheme and port as well as host.
        var topURL: URL?

        var host: String { url.host?.lowercased() ?? "" }
        /// An embedded frame from another origin than the top page (scheme, host ignoring
        /// `www.`, and port). Never filled without the user confirming in the picker.
        var isCrossSite: Bool {
            guard frame != nil else { return false }
            guard let topURL else { return !PCodeCredentialMatcher.isSameSite(host, topHost) }
            return !PCodeCredentialMatcher.isSameSite(frame: url, top: topURL)
        }
        /// Names the host in status text and the picker.
        var label: String {
            guard frame != nil else { return host }
            return isCrossSite ? "\(host) (embedded in \(topHost))" : "\(host) (embedded)"
        }
        /// The picker's confirmation line for a fill that needs one.
        var confirmationPrompt: String {
            guard frame != nil else { return "Fill login for \(host)?" }
            return "Fill login for \(host) inside \(topHost)?"
        }
    }

    /// What Fill does with the logins that matched: nothing, fill one at once, or ask.
    struct FillPlan {
        enum Action: Equatable {
            case none
            case fill(PCodeCredentialItem)
            case choose
        }

        var action: Action = .none
        /// Picker contents, exact-host matches first.
        var choices: [PCodeCredentialItem] = []
        /// Confirmation line above the picker, when choosing also confirms the fill.
        var confirmation: String?
        /// Item id → note, for logins saved only for a parent domain of the frame's host
        /// or a bare shared-hosting suffix.
        var notes: [String: String] = [:]
    }

    /// Decides between filling at once and asking. The main frame fills a single match at once
    /// unless the vault entry only matched via a bare shared-hosting suffix (such as `vercel.app`
    /// or `github.io`), in which case it downgrades to `.choose` for one-click confirmation. An
    /// embedded frame fills at once only when it is on the same site as the top page, exactly one
    /// login is saved for the frame's exact host, and that match is not a bare shared-hosting
    /// suffix; a cross-site frame or parent-domain match always goes through the picker with a
    /// confirmation line. `remembered` is the login just filled on this host (an OTP step), used
    /// instead of `items`.
    nonisolated static func planFill(
        items: [PCodeCredentialItem],
        target: FillTarget,
        remembered: PCodeCredentialItem? = nil
    ) -> FillPlan {
        planFill(
            items: items,
            frameURL: target.frame?.pageURL,
            isCrossSite: target.isCrossSite,
            confirmationPrompt: target.confirmationPrompt,
            remembered: remembered,
            pageURL: target.url
        )
    }

    /// `planFill` on plain values: `frameURL` is the embedded frame's origin URL, nil for the
    /// main document. `pageURL` is the main document's URL when known.
    nonisolated static func planFill(
        items: [PCodeCredentialItem],
        frameURL: URL?,
        isCrossSite: Bool,
        confirmationPrompt: String,
        remembered: PCodeCredentialItem? = nil,
        pageURL: URL? = nil
    ) -> FillPlan {
        var candidates: [PCodeCredentialItem]
        if let remembered {
            candidates = [remembered]
        } else {
            candidates = items
        }
        guard let frameURL else {
            if let pageURL {
                candidates = candidates.filter { PCodeCredentialMatcher.matchesAny($0.urls, pageURL: pageURL) }
            }
            func bareSharedHostLabel(for item: PCodeCredentialItem) -> String? {
                if let pageURL {
                    guard !PCodeCredentialMatcher.matchesAnyForSilentAutofill(item.urls, pageURL: pageURL) else {
                        return nil
                    }
                    return item.urls
                        .first { PCodeCredentialMatcher.matches(itemURL: $0, pageURL: pageURL) }
                        .flatMap(PCodeCredentialMatcher.normalizedItemHost) ?? "a shared host"
                }
                let hasTenantMatch = item.urls.contains { raw in
                    guard let host = PCodeCredentialMatcher.normalizedItemHost(raw) else { return false }
                    return !PCodeDomainSuffix.isRegistryPublicSuffix(host)
                        && !PCodeDomainSuffix.isSharedHostingSuffix(host)
                }
                guard !hasTenantMatch else { return nil }
                return item.urls
                    .compactMap(PCodeCredentialMatcher.normalizedItemHost)
                    .first(where: PCodeDomainSuffix.isSharedHostingSuffix)
            }
            switch candidates.count {
            case 0: return FillPlan()
            case 1:
                let item = candidates[0]
                if let sharedHost = bareSharedHostLabel(for: item) {
                    let prompt: String
                    if let pageHost = pageURL?.host?.lowercased(), !pageHost.isEmpty {
                        prompt = "Fill login saved for \(sharedHost) into \(pageHost)?"
                    } else {
                        prompt = confirmationPrompt
                    }
                    return FillPlan(
                        action: .choose,
                        choices: candidates,
                        confirmation: prompt,
                        notes: [item.id: "Shared host match: saved for \(sharedHost)"]
                    )
                }
                return FillPlan(action: .fill(item))
            default:
                var notes: [String: String] = [:]
                for item in candidates {
                    if let sharedHost = bareSharedHostLabel(for: item) {
                        notes[item.id] = "Shared host match: saved for \(sharedHost)"
                    }
                }
                return FillPlan(action: .choose, choices: candidates, notes: notes)
            }
        }
        // Only logins that match the frame at all (the providers already filter, but the
        // remembered item and a test's list don't have to).
        candidates = candidates.filter { PCodeCredentialMatcher.matchesAny($0.urls, pageURL: frameURL) }
        guard !candidates.isEmpty else { return FillPlan() }
        let exact = candidates.filter { PCodeCredentialMatcher.matchesAnyExactHost($0.urls, pageURL: frameURL) }
        let parentOnly = candidates.filter { !PCodeCredentialMatcher.matchesAnyExactHost($0.urls, pageURL: frameURL) }
        if !isCrossSite, parentOnly.isEmpty, exact.count == 1,
           PCodeCredentialMatcher.matchesAnyForSilentAutofill(exact[0].urls, pageURL: frameURL) {
            return FillPlan(action: .fill(exact[0]))
        }
        var notes: [String: String] = [:]
        for item in parentOnly {
            let saved = item.urls
                .first { PCodeCredentialMatcher.matches(itemURL: $0, pageURL: frameURL) }
                .flatMap(PCodeCredentialMatcher.normalizedItemHost) ?? "a parent domain"
            notes[item.id] = "Subdomain match: saved for \(saved)"
        }
        for item in exact where !PCodeCredentialMatcher.matchesAnyForSilentAutofill(item.urls, pageURL: frameURL) {
            let saved = item.urls
                .first { PCodeCredentialMatcher.matches(itemURL: $0, pageURL: frameURL) }
                .flatMap(PCodeCredentialMatcher.normalizedItemHost) ?? "a shared host"
            notes[item.id] = "Shared host match: saved for \(saved)"
        }
        let hasBareSharedHost = exact.contains {
            !PCodeCredentialMatcher.matchesAnyForSilentAutofill($0.urls, pageURL: frameURL)
        }
        let needsConfirmation = isCrossSite || !parentOnly.isEmpty || hasBareSharedHost
        return FillPlan(
            action: .choose,
            choices: exact + parentOnly,
            confirmation: needsConfirmation ? confirmationPrompt : nil,
            notes: notes
        )
    }

    /// Picks the frame to fill: the main document when it shows sign-in fields, otherwise the
    /// largest visible embedded frame that does (Auth0 / Okta / Stripe-hosted forms).
    /// `isCurrent` stops the frame search early once the user moved on.
    func findFillTarget(
        in tab: PCodeBrowserTab,
        isCurrent: @escaping @MainActor () -> Bool = { true }
    ) async -> (target: FillTarget?, shape: LoginFormShape?, error: String?) {
        // Match against the document actually loaded, never `webView.url`: a page can start a
        // navigation to another site and cancel it, leaving `webView.url` pointing elsewhere.
        let form = await tab.describeLoginForm()
        guard let pageURL = form.pageURL else {
            return (nil, nil, "Open a sign-in page first.")
        }
        // A sandboxed top document can't vouch for its origin, so nothing in it is filled.
        guard !form.opaqueOrigin else {
            return (nil, nil, "Fill isn't available on sandboxed pages.")
        }
        let topHost = pageURL.host?.lowercased() ?? ""
        if form.hasFillableFields {
            return (FillTarget(tabID: tab.id, url: pageURL, origin: form.origin, frame: nil, topHost: topHost), form, nil)
        }
        guard let frame = await tab.bestEmbeddedLoginFrame(isCurrent: isCurrent) else {
            return (nil, nil, "No sign-in fields found on this page.")
        }
        let target = FillTarget(
            tabID: tab.id, url: frame.pageURL, origin: frame.origin, frame: frame,
            topHost: topHost, topURL: pageURL
        )
        return (target, frame.shape, nil)
    }

    private func lookUpCredentials(
        in tab: PCodeBrowserTab,
        generation: Int,
        expectedCommittedURL: URL?
    ) async {
        guard tab.committedURL == expectedCommittedURL else {
            fillStatus = "The page changed before filling. Click Fill again."
            return
        }
        let found = await findFillTarget(in: tab, isCurrent: { [weak self] in
            self?.fillGeneration == generation && tab.committedURL == expectedCommittedURL
        })
        guard generation == fillGeneration, tab.committedURL == expectedCommittedURL else { return }
        guard let target = found.target, let form = found.shape else {
            fillStatus = found.error
            return
        }
        tab.pageHasLoginForm = true
        pendingFill = target
        let label = target.label

        // OTP step of a login we just filled: reuse that item instead of listing again (still
        // through the picker for a cross-site frame).
        let remembered = form.otp && !form.password
            ? lastFilledItemByHost[Self.fillMemoryKey(host: target.host, profileID: tab.historyProfileID)] : nil

        var items: [PCodeCredentialItem] = []
        var errors: [String] = []
        if remembered == nil {
            for provider in credentialProviders {
                do {
                    items += try await listItemsUnlockingIfNeeded(
                        provider,
                        pageURL: target.url,
                        generation: generation
                    )
                } catch {
                    errors.append(error.localizedDescription)
                }
                guard generation == fillGeneration else { return }
            }
            guard generation == fillGeneration else { return }
        }
        let plan = Self.planFill(items: items, target: target, remembered: remembered)
        switch plan.action {
        case .none:
            fillStatus = errors.first ?? "No saved logins match \(label)."
        case .fill(let item):
            await fill(item, target: target, in: tab, generation: generation)
        case .choose:
            credentialChoicesLabel = label
            credentialConfirmation = plan.confirmation
            credentialChoiceNotes = plan.notes
            credentialChoices = plan.choices
            fillStatus = "Choose a login for \(label)."
        }
    }

    private func listItemsUnlockingIfNeeded(
        _ provider: PCodeCredentialProviderKind,
        pageURL: URL,
        generation: Int
    ) async throws -> [PCodeCredentialItem] {
        do {
            return try await listItems(provider, pageURL)
        } catch PCodeCredentialError.bitwardenLocked {
            guard generation == fillGeneration else { return [] }
            // Try native Bitwarden Desktop biometric unlock (bw 2026.10.0+) first.
            let biometricResult = await PCodeCredentialService.shared.tryUnlockBitwardenWithBiometrics()
            guard generation == fillGeneration else { return [] }
            if biometricResult == .unlocked {
                return try await listItems(provider, pageURL)
            }
            guard let password = PCodeBitwardenUnlockPrompt.askForPassword(after: biometricResult) else {
                throw PCodeCredentialError.bitwardenLocked
            }
            guard generation == fillGeneration else { return [] }
            try await PCodeCredentialService.shared.unlockBitwarden(password: password)
            guard generation == fillGeneration else { return [] }
            return try await listItems(provider, pageURL)
        }
    }

    /// Fetches `item`'s secret and writes it into `target`. Internal for tests; only the Fill
    /// button (via `beginFill` / `chooseCredential`) calls it in the app. `confirmed` is true
    /// only when the user picked `item` in the picker: an embedded frame from another site, or
    /// a login saved only for a parent domain of the frame's host, needs it.
    func fill(
        _ item: PCodeCredentialItem,
        target: FillTarget,
        in tab: PCodeBrowserTab,
        generation: Int,
        confirmed: Bool = false
    ) async {
        // The page may have redirected since the user clicked Fill; re-check against the
        // document that is loaded now (see findFillTarget for why not `webView.url`).
        let current: URL
        let includeTOTP: Bool
        var frame: PCodeBrowserTab.EmbeddedLoginFrame?
        if let picked = target.frame {
            // Same frame document, same WebKit security origin, still a visible login form,
            // and the item saved for *that* origin (the top page's origin never counts).
            let now = await tab.redescribe(picked)
            guard generation == fillGeneration else { return }
            guard let now, now.origin == target.origin,
                  PCodeLoginFrameSelector.qualifies(now.candidate),
                  PCodeCredentialMatcher.matchesAny(item.urls, pageURL: now.pageURL)
            else {
                fillStatus = "The page changed before filling. Click Fill again."
                return
            }
            let exactHost = PCodeCredentialMatcher.matchesAnyExactHost(item.urls, pageURL: now.pageURL)
            let allowSilent = PCodeCredentialMatcher.matchesAnyForSilentAutofill(item.urls, pageURL: now.pageURL)
            guard confirmed || (!target.isCrossSite && exactHost && allowSilent) else {
                fillStatus = "Filling \(target.label) needs your confirmation. Click Fill and choose a login."
                return
            }
            current = now.pageURL
            includeTOTP = now.shape.otp
            frame = now
        } else {
            let form = await tab.describeLoginForm()
            guard generation == fillGeneration else { return }
            guard let url = form.pageURL,
                  !form.opaqueOrigin,
                  form.origin == target.origin,
                  PCodeCredentialMatcher.matchesAny(item.urls, pageURL: url)
            else {
                fillStatus = "The page changed before filling. Click Fill again."
                return
            }
            let allowSilent = PCodeCredentialMatcher.matchesAnyForSilentAutofill(item.urls, pageURL: url)
            guard confirmed || allowSilent else {
                fillStatus = "Filling \(target.label) needs your confirmation. Click Fill and choose a login."
                return
            }
            current = url
            includeTOTP = form.otp
        }
        fillStatus = "Filling login for \(target.label) from \(item.provider.displayName)…"
        let secret: PCodeCredentialSecret
        do {
            secret = try await fetchSecret(item, current, includeTOTP)
        } catch {
            if generation == fillGeneration {
                fillStatus = error.localizedDescription
            }
            return
        }
        // The user switched tabs, closed this one, or resumed while the vault answered.
        guard generation == fillGeneration else { return }
        // The bridge refuses unless `location.origin` still equals the origin the user filled for
        // (and, in a frame, unless it is still the same document).
        let result: [String: Any]
        if let frame {
            result = await tab.injectCredentials(into: frame, secret: secret)
        } else {
            result = await tab.injectCredentials(origin: target.origin, secret: secret)
        }
        guard (result["ok"] as? Bool) == true else {
            fillStatus = (result["error"] as? String) ?? "Could not fill this form."
            return
        }
        lastFilledItemByHost[Self.fillMemoryKey(host: current.host?.lowercased() ?? "", profileID: tab.historyProfileID)] = item
        let filled = (result["filled"] as? [String]) ?? []
        let what = filled.isEmpty ? "credentials" : filled.joined(separator: ", ")
        fillStatus = "Filled \(what) for \(target.label) from \(item.provider.displayName). Submit the form, then click Resume Agent."
    }

    /// Current fill generation, so tests can call `fill` directly.
    var currentFillGeneration: Int { fillGeneration }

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

// MARK: - Injected JavaScript

extension PCodeInspectorBrowserStore {
    /// Page-world console and request metadata capture.
    /// Strips query strings, OAuth fragments, URL userinfo, and Bearer/Authorization tokens.
    /// On loopback pages, loopback requests also carry the full URL, headers and a capped body
    /// excerpt; Swift decides whether to use them (`PCodeBrowserDiagnostics.LocalDetails`).
    static let consoleHookJS = #"""
    (function() {
      if (window.__pcodeConsoleHooked) return;
      window.__pcodeConsoleHooked = true;
      var secretTokenRe = /\b(?:Bearer\s+[A-Za-z0-9._\-~+/]+=*|Basic\s+[A-Za-z0-9+/]+=*|sk-[A-Za-z0-9_-]{20,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|AIza[0-9A-Za-z_-]{30,}|xox[baprs]-[A-Za-z0-9-]+)/gi;
      var sensitiveNames = {
        code:1, token:1, access_token:1, id_token:1, refresh_token:1, auth:1, key:1,
        sig:1, signature:1, password:1, passwd:1, pwd:1, pass:1, passcode:1, secret:1,
        reset:1, reset_token:1, otp:1, totp:1, mfa:1, '2fa':1, pin:1, jwt:1, session:1,
        sessionid:1, sid:1, jsessionid:1, phpsessid:1, code_verifier:1, magic:1,
        magic_link:1, credential:1, credentials:1, apikey:1, bearer:1, cookie:1,
        nonce:1, assertion:1, saml:1, ticket:1, grant:1, cvv:1, cvc:1
      };
      var sensitiveWords = {
        token:1, secret:1, password:1, passwd:1, pwd:1, passcode:1, otp:1, totp:1,
        mfa:1, '2fa':1, apikey:1, jwt:1, bearer:1, credential:1, credentials:1,
        signature:1, cookie:1, magic:1, reset:1, saml:1, jsessionid:1, phpsessid:1, verifier:1
      };
      var codePrefixes = {
        auth:1, authorization:1, verify:1, verification:1, security:1, otp:1, totp:1,
        mfa:1, '2fa':1, pass:1, login:1, confirm:1, confirmation:1, reset:1, access:1,
        secret:1, recovery:1, backup:1, challenge:1, invite:1, device:1, user:1,
        one:1, time:1, pin:1, email:1, sms:1
      };
      var keyPrefixes = {
        api:1, access:1, auth:1, secret:1, private:1, session:1, client:1, signing:1,
        master:1, encryption:1
      };
      function isSensitiveQueryKey(raw) {
        var decoded = String(raw || '');
        try { decoded = decodeURIComponent(decoded); } catch (_) {}
        var lower = decoded.toLowerCase();
        if (sensitiveNames[lower] || /_token$/.test(lower)) return true;
        var split = decoded.replace(/([A-Z]+)([A-Z][a-z])/g, '$1_$2').replace(/([a-z0-9])([A-Z])/g, '$1_$2');
        var words = split.toLowerCase().split(/[_\-.\[\]]+/).filter(Boolean);
        if (!words.length) return false;
        for (var i = 0; i < words.length; i++) if (sensitiveWords[words[i]]) return true;
        var last = words[words.length - 1];
        if (last === 'code') {
          for (var j = 0; j < words.length - 1; j++) if (codePrefixes[words[j]]) return true;
        }
        if (last === 'key') {
          for (var k = 0; k < words.length - 1; k++) if (keyPrefixes[words[k]]) return true;
        }
        if (last === 'id') {
          for (var m = 0; m < words.length - 1; m++) if (words[m] === 'session') return true;
        }
        return false;
      }
      function stripUrlFallback(raw) {
        var base = String(raw || '').split(/[?#]/)[0];
        base = base.replace(/^([a-z][a-z0-9+.-]*:\/\/)[^/?#]*@/i, '$1');
        return base.replace(/^[^/?#:]+:[^/?#@]*@/, '');
      }
      function scrubUrlParams(raw, depth) {
        if ((depth || 0) > 2) return stripUrlFallback(raw);
        try {
          var u = new URL(String(raw || ''), window.location.href);
          u.username = '';
          u.password = '';
          u.hash = '';
          var kept = [];
          u.searchParams.forEach(function(val, key) {
            if (isSensitiveQueryKey(key)) return;
            var outVal = /^https?:\/\//i.test(val) ? scrubUrlParams(val, (depth || 0) + 1) : val;
            kept.push(encodeURIComponent(key) + '=' + encodeURIComponent(outVal));
          });
          return u.origin + u.pathname + (kept.length ? '?' + kept.join('&') : '');
        } catch (_) {
          return stripUrlFallback(raw);
        }
      }
      function scrubText(s) {
        var text = String(s || '').replace(/https?:\/\/[^\s"'<>)\]]+/gi, function(m) {
          return scrubUrlParams(m);
        });
        text = text.replace(secretTokenRe, '[REDACTED_TOKEN]');
        text = text.replace(/([?&])([A-Za-z0-9_.\-%]+)=([^&#\s"'<>)\]]*)/g, function(m, sep, key) {
          return isSensitiveQueryKey(key) ? (sep + key + '=[REDACTED]') : m;
        });
        return text;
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
      function diagnostic(data) {
        try { window.webkit.messageHandlers.pcodeConsole.postMessage(data); } catch (_) {}
      }
      document.addEventListener('invalid', function(e) {
        var validity = e.target.validity;
        if (!validity) return;
        var reason = ['valueMissing', 'typeMismatch', 'patternMismatch', 'tooLong', 'tooShort',
                      'rangeUnderflow', 'rangeOverflow', 'stepMismatch', 'badInput', 'customError']
          .find(function(key) { return validity[key]; });
        if (reason) diagnostic({kind: 'validation', reason: reason});
      }, true);
      var unloading = false;
      window.addEventListener('pagehide', function() { unloading = true; });
      window.addEventListener('pageshow', function() { unloading = false; });
      function methodName(method) {
        if (typeof method !== 'string' || method.length > 7) return 'OTHER';
        var name = method.toUpperCase();
        return /^(GET|POST|PUT|PATCH|DELETE|HEAD|OPTIONS)$/.test(name) ? name : 'OTHER';
      }
      // A route shape, not an address: never send hosts, dynamic path segments or queries.
      function route(input) {
        if (input === undefined || input === null) return '';
        try {
          var url = new URL(input instanceof Request ? input.url : input, document.baseURI);
          if (!/^https?:$/.test(url.protocol)) return '';
          return url.pathname.split('/').slice(1, 9).map(s =>
            /^(api|v1|v2|v3|graphql|auth|login|users|settings|profile|search|upload|download)$/.test(s) ? s : '*'
          ).join('/');
        } catch (_) { return ''; }
      }
      // Scrubbed origin + pathname for the local Console drawer (never passed to agent tools).
      function requestUrl(input) {
        if (input === undefined || input === null) return '';
        try {
          var url = new URL(input instanceof Request ? input.url : input, document.baseURI);
          if (!/^https?:$/.test(url.protocol)) return '';
          return url.origin + url.pathname;
        } catch (_) { return ''; }
      }
      // Local dev pages only: the full loopback URL, headers and a capped body excerpt. Swift
      // ignores these unless WebKit itself reports a loopback page and the target is loopback,
      // and redacts secrets there; this gate only avoids collecting them anywhere else.
      function isLoopbackHost(host) {
        host = String(host || '').toLowerCase();
        return host === 'localhost' || /\.localhost$/.test(host) || host === '[::1]' ||
          /^127\.\d{1,3}\.\d{1,3}\.\d{1,3}$/.test(host);
      }
      var localDevPage = /^https?:$/.test(location.protocol) && isLoopbackHost(location.hostname);
      // Several times Swift's 2 KB cap: Swift scrubs secrets before cutting.
      var bodyLimit = 8192;
      function excerptOf(text) {
        if (text.length <= bodyLimit) return text;
        var end = bodyLimit, code = text.charCodeAt(end - 1);
        if (code >= 0xD800 && code <= 0xDBFF) end -= 1; // don't split a surrogate pair
        return text.slice(0, end);
      }
      function localTarget(input) {
        if (!localDevPage || input === undefined || input === null) return '';
        try {
          var url = new URL(input instanceof Request ? input.url : input, document.baseURI);
          if (!/^https?:$/.test(url.protocol) || !isLoopbackHost(url.hostname)) return '';
          url.username = '';
          url.password = '';
          url.hash = '';
          return url.href;
        } catch (_) { return ''; }
      }
      function headerPairs(headers) {
        var out = [];
        try {
          new Headers(headers || undefined).forEach(function(value, name) {
            if (out.length < 30) out.push([String(name), String(value)]);
          });
        } catch (_) {}
        return out;
      }
      function wantsBody(status, type) {
        type = String(type || '').toLowerCase();
        if (/^(image|audio|video|font)\/|octet-stream|pdf|zip|gzip|protobuf|wasm|msgpack|event-stream/.test(type)) return false;
        return status >= 400 || /^text\/|json|xml|javascript|graphql|x-www-form-urlencoded/.test(type);
      }
      // Reads a tee'd copy only up to the cap, so streams and huge bodies never stall the report.
      function readExcerpt(resp) {
        return new Promise(function(resolve) {
          var reader = null, text = '', bytes = 0, settled = false;
          function finish(result) {
            if (settled) return;
            settled = true;
            clearTimeout(timer);
            try { if (reader) reader.cancel(); } catch (_) {}
            resolve(result);
          }
          var timer = setTimeout(function() { finish(null); }, 1500);
          try {
            reader = resp.clone().body.getReader();
            var decoder = new TextDecoder();
            var pump = function() {
              reader.read().then(function(chunk) {
                if (chunk.done) {
                  text += decoder.decode();
                  return finish({text: excerptOf(text), truncated: text.length > bodyLimit});
                }
                bytes += chunk.value.byteLength;
                text += decoder.decode(chunk.value, {stream: true});
                if (bytes > bodyLimit * 2) return finish({text: excerptOf(text), truncated: true});
                pump();
              }, function() { finish(null); });
            };
            pump();
          } catch (_) { finish(null); }
        });
      }
      function xhrExtra(xhr, meta) {
        if (!meta.full) return null;
        try {
          // Redirected to a remote host: keep the strict metadata-only report.
          if (xhr.responseURL && !isLoopbackHost(new URL(xhr.responseURL).hostname)) return null;
        } catch (_) { return null; }
        var extra = {full: meta.full, reqHeaders: meta.reqHeaders || []};
        if (!xhr.status) return extra;
        try {
          extra.resHeaders = String(xhr.getAllResponseHeaders() || '').trim().split(/\r?\n/).slice(0, 30)
            .map(function(line) {
              var i = line.indexOf(':');
              return i > 0 ? [line.slice(0, i).trim(), line.slice(i + 1).trim()] : null;
            }).filter(Boolean);
          var type = xhr.getResponseHeader('content-type') || '';
          extra.contentType = type;
          if (wantsBody(xhr.status, type)) {
            var kind = xhr.responseType, text = null;
            var length = parseInt(xhr.getResponseHeader('content-length') || '0', 10) || 0;
            if (kind === '' || kind === 'text') text = xhr.responseText;
            // Re-serializing is the page's main-thread time: skip large payloads.
            else if (kind === 'json' && xhr.response != null && length <= 262144) text = JSON.stringify(xhr.response);
            if (typeof text === 'string' && text) {
              extra.body = excerptOf(text);
              extra.bodyTruncated = text.length > bodyLimit;
            }
          }
        } catch (_) {}
        return extra;
      }
      function completed(kind, method, status, start, opaque, path, redirected, aborted, url, extra) {
        var end = (extra && extra.end) || performance.now();
        var data = {kind: kind, method: method, status: status, opaque: !!opaque, aborted: !!aborted,
                    route: path || '', url: url || '', redirected: !!redirected,
                    ms: Math.min(3600000, Math.max(0, Math.round(end - start)))};
        if (extra) {
          ['full', 'reqHeaders', 'resHeaders', 'contentType', 'body', 'bodyTruncated'].forEach(function(key) {
            if (extra[key] !== undefined) data[key] = extra[key];
          });
        }
        diagnostic(data);
      }
      if (typeof window.fetch === 'function') {
        var origFetch = window.fetch;
        window.fetch = function(input, init) {
          var start = performance.now();
          var result = origFetch.apply(this, arguments);
          var method = 'OTHER', path = route(input), url = requestUrl(input), signal = null;
          var target = localTarget(input), reqHeaders = [];
          try {
            method = methodName((init && init.method) || (input instanceof Request && input.method) || 'GET');
            signal = (init && init.signal !== undefined) ? init.signal : (input instanceof Request ? input.signal : null);
            if (target) reqHeaders = headerPairs((init && init.headers) || (input instanceof Request ? input.headers : undefined));
          } catch (_) {}
          return result.then(function(resp) {
            var landed = target;
            if (target && resp.redirected) {
              try { landed = isLoopbackHost(new URL(resp.url).hostname) ? target : ''; } catch (_) { landed = ''; }
            }
            // Remote redirect targets keep the strict metadata-only report.
            if (!landed || resp.status === 0) {
              completed('fetch', method, resp.status, start, resp.status === 0, path, resp.redirected, false, url);
              return resp;
            }
            var type = '';
            try { type = resp.headers.get('content-type') || ''; } catch (_) {}
            var extra = {full: target, reqHeaders: reqHeaders, resHeaders: headerPairs(resp.headers),
                         contentType: type, end: performance.now()};
            var report = function() {
              try { completed('fetch', method, resp.status, start, false, path, resp.redirected, false, url, extra); } catch (_) {}
            };
            if (method === 'HEAD' || !wantsBody(resp.status, type)) {
              report();
            } else {
              readExcerpt(resp).then(function(excerpt) {
                if (excerpt) { extra.body = excerpt.text; extra.bodyTruncated = excerpt.truncated; }
                report();
              });
            }
            return resp;
          }, function(err) {
            var aborted = false;
            try {
              var errName = err && err.name;
              var timedOut = errName === 'TimeoutError';
              aborted = !timedOut && (unloading || errName === 'AbortError' || !!(signal && signal.aborted));
            } catch (_) {}
            completed('fetch', method, 0, start, false, path, false, aborted, url,
                      target ? {full: target, reqHeaders: reqHeaders} : null);
            throw err;
          });
        };
      }
      if (typeof XMLHttpRequest !== 'undefined') {
        var xhrState = new WeakMap();
        var origOpen = XMLHttpRequest.prototype.open;
        var origSend = XMLHttpRequest.prototype.send;
        XMLHttpRequest.prototype.open = function(method) {
          var prev = xhrState.get(this);
          if (prev && prev.cleanup) prev.cleanup();
          var result = origOpen.apply(this, arguments);
          xhrState.set(this, {method:methodName(method), path:route(arguments[1]), url:requestUrl(arguments[1]),
                              full:localTarget(arguments[1]), reqHeaders:[]});
          return result;
        };
        if (localDevPage) {
          var origSetRequestHeader = XMLHttpRequest.prototype.setRequestHeader;
          XMLHttpRequest.prototype.setRequestHeader = function(name, value) {
            var result = origSetRequestHeader.apply(this, arguments);
            var meta = xhrState.get(this);
            if (meta && meta.full && meta.reqHeaders.length < 30) meta.reqHeaders.push([String(name), String(value)]);
            return result;
          };
        }
        XMLHttpRequest.prototype.send = function() {
          var xhr = this, meta = xhrState.get(xhr) || {method:'OTHER'}, start = performance.now();
          if (meta.cleanup) meta.cleanup();
          var aborted = false, finished = false;
          function cleanup() {
            xhr.removeEventListener('abort', onAbort);
            xhr.removeEventListener('loadend', done);
            if (meta.cleanup === cleanup) meta.cleanup = null;
          }
          function onAbort() { aborted = true; }
          function done() {
            // If an earlier request's `onload` reused this XHR (`open()` + `send()`), its
            // trailing `loadend` can fire while the new request is still in OPENED (readyState 1).
            if (finished || xhr.readyState !== 4) return;
            finished = true;
            cleanup();
            completed('xhr', meta.method, xhr.status, start, false, meta.path, false, xhr.status === 0 && (aborted || unloading), meta.url, xhrExtra(xhr, meta));
          }
          meta.cleanup = cleanup;
          xhr.addEventListener('abort', onAbort, {once: true});
          xhr.addEventListener('loadend', done);
          try { return origSend.apply(this, arguments); }
          catch (err) {
            if (!finished) {
              finished = true;
              cleanup();
              completed('xhr', meta.method, 0, start, false, meta.path, false, aborted || unloading, meta.url, xhrExtra(xhr, meta));
            }
            throw err;
          }
        };
      }
    })();
    """#

    /// Private-world agent bridge: ref-based snapshots, click/type/scroll, and zero-knowledge field tainting.
    static let agentBridgeJS = #"""
    (function() {
      // Once per document, not per window: when a same-origin page replaces an iframe's initial
      // about:blank, WebKit keeps the window (and anything set on it), but the new document
      // still needs its own token, registration, and taint listeners.
      var bridgeDocs = window.__pcodeBridgeDocs;
      if (!bridgeDocs) {
        bridgeDocs = new WeakSet();
        Object.defineProperty(window, '__pcodeBridgeDocs', { value: bridgeDocs });
      }
      if (bridgeDocs.has(document)) return;
      bridgeDocs.add(document);
      var bridgeDocument = document;
      // Subframes track local taint and fills. Only the main frame exposes agent actions.
      var isTopFrame = window.top === window;
      // Random per-document id, visible only in this content world. Swift uses it to tell which
      // document answered and to refuse a fill once another document has replaced it.
      var frameToken = '';
      if (!isTopFrame) {
        var tokenBytes = new Uint8Array(16);
        crypto.getRandomValues(tokenBytes);
        frameToken = Array.prototype.map.call(tokenBytes, function(b) {
          return ('0' + b.toString(16)).slice(-2);
        }).join('');
      }
      var refs = new Map();
      // Share taint within the private world: a page can adopt a human-filled node from
      // a same-origin frame, changing its ownerDocument without firing another input event.
      var tainted = new WeakSet();
      try {
        if (!window.top.__pcodeTainted) {
          Object.defineProperty(window.top, '__pcodeTainted', { value: tainted });
        }
        tainted = window.top.__pcodeTainted;
      } catch (_) { /* Cross-origin frames keep their own set. */ }
      // Track exact agent-dispatched Event instances per target element (never a global flag),
      // so neither an autofill on another field nor a page/extension listener dispatching a nested
      // synthetic input/change back onto the same element can bypass tainting.
      var agentEvents = new WeakMap();
      try {
        if (!window.top.__pcodeAgentEvents) {
          Object.defineProperty(window.top, '__pcodeAgentEvents', { value: agentEvents });
        }
        agentEvents = window.top.__pcodeAgentEvents;
      } catch (_) { /* Cross-origin frames keep their own map. */ }
      function dispatchAgentEvent(el, event) {
        if (el && el.nodeType === 1 && event) agentEvents.set(event, el);
        try {
          return el.dispatchEvent(event);
        } finally {
          if (event) agentEvents.delete(event);
        }
      }
      // Private-values mode, for tabs that run web extensions: an extension can write a login
      // into any field without firing an event, so an editable value is private unless it is
      // exactly what the agent typed there. Shared across frames like taint.
      var privateValues = window.__pcodePrivateValues === true;
      var agentValues = new WeakMap();
      try {
        if (!window.top.__pcodeAgentValues) {
          Object.defineProperty(window.top, '__pcodeAgentValues', { value: agentValues });
        }
        agentValues = window.top.__pcodeAgentValues;
      } catch (_) { /* Cross-origin frames keep their own map. */ }
      var savedMasks = [];
      var maskedState = null;
      var sensitiveRe = /(passw|passcode|otp|totp|2fa|mfa|pin|cvv|cvc|card.?num|secret|token|verification.?code|security.?code|auth.?code)/i;
      var extensionSchemeStartRe = /^\s*(?:safari-web-extension|webkit-extension|chrome-extension):/i;
      var extensionSchemeRe = /(?:safari-web-extension|webkit-extension|chrome-extension):/i;
      var shadowHostTags = {
        div: 1, span: 1, aside: 1, section: 1, header: 1, footer: 1,
        nav: 1, main: 1, article: 1, blockquote: 1
      };
      var nonExtensionRoles = {
        checkbox: 1, radio: 1, 'switch': 1, slider: 1, progressbar: 1,
        separator: 1, status: 1, alert: 1
      };
      var loginAnchorCache = null;

      function hasExtensionOrigin(el, computedStyle) {
        if (!el || el.nodeType !== 1) return false;
        try {
          if (el.ownerDocument && extensionSchemeStartRe.test(String(el.ownerDocument.URL || ''))) return true;
        } catch (_) {}
        var attrs = ['src', 'href', 'data', 'action', 'formaction'];
        for (var i = 0; i < attrs.length; i++) {
          var val = el.getAttribute(attrs[i]);
          if (val && extensionSchemeStartRe.test(val)) return true;
        }
        try {
          var style = computedStyle;
          if (!style) {
            var inlineBg = el.style && el.style.backgroundImage;
            if (inlineBg && extensionSchemeRe.test(inlineBg)) return true;
            var view = (el.ownerDocument && el.ownerDocument.defaultView) || window;
            style = view.getComputedStyle(el);
          }
          if (style && style.backgroundImage && style.backgroundImage !== 'none' &&
              extensionSchemeRe.test(style.backgroundImage)) {
            return true;
          }
        } catch (_) {}
        return false;
      }

      function collectLoginAnchorsInDoc(doc, anchors) {
        var extra = queryAllDeep(
          doc,
          'input[type="password"], input[autocomplete*="password"], input[autocomplete*="one-time-code"], input[autocomplete*="username"]'
        );
        for (var j = 0; j < extra.length; j++) {
          if (isVisible(extra[j]) && anchors.indexOf(extra[j]) === -1) anchors.push(extra[j]);
        }
        var frames = queryAllDeep(doc, 'iframe, frame');
        for (var f = 0; f < frames.length; f++) {
          try {
            var childDoc = frames[f].contentDocument;
            if (childDoc) collectLoginAnchorsInDoc(childDoc, anchors);
          } catch (_) {}
        }
      }

      function loginAnchors() {
        if (loginAnchorCache) return loginAnchorCache;
        var anchors = [];
        try {
          var f = findLoginFields();
          if (f.username) anchors.push(f.username);
          if (f.password) anchors.push(f.password);
          if (f.otp) anchors.push(f.otp);
          for (var i = 0; i < f.otpBoxes.length; i++) {
            if (anchors.indexOf(f.otpBoxes[i]) === -1) anchors.push(f.otpBoxes[i]);
          }
        } catch (_) {}
        collectLoginAnchorsInDoc(document, anchors);
        var out = [];
        for (var k = 0; k < anchors.length; k++) {
          var box = viewportBox(anchors[k]);
          if (box && box.width > 0 && box.height > 0) {
            out.push({ el: anchors[k], box: box });
          }
        }
        loginAnchorCache = out;
        queueMicrotask(function() { loginAnchorCache = null; });
        return out;
      }

      function nearLoginGeometry(el, box, margin) {
        var anchors = loginAnchors();
        if (!anchors.length || !box) return { near: false, overlaps: false };
        var near = false, overlaps = false;
        for (var i = 0; i < anchors.length; i++) {
          var a = anchors[i];
          if (a.el === el) continue;
          var ab = a.box;
          if (box.left < ab.left + ab.width && box.left + box.width > ab.left &&
              box.top < ab.top + ab.height && box.top + box.height > ab.top) {
            overlaps = true;
            near = true;
            break;
          }
          var horiz = box.left <= ab.left + ab.width + margin && box.left + box.width >= ab.left - margin;
          var vert = box.top <= ab.top + ab.height + margin && box.top + box.height >= ab.top - margin;
          if (horiz && vert) near = true;
        }
        return { near: near, overlaps: overlaps };
      }

      function hasPseudoContent(view, el) {
        try {
          var before = view.getComputedStyle(el, '::before').content;
          if (before && before !== 'none' && before !== 'normal' && before !== '""' && before !== "''") return true;
          var after = view.getComputedStyle(el, '::after').content;
          if (after && after !== 'none' && after !== 'normal' && after !== '""' && after !== "''") return true;
        } catch (_) {}
        return false;
      }

      // Best-effort stripping of extension-injected UI (known extension schemes and closed/unknown
      // shadow hosts next to login fields).
      // Limits: WebKit's agent content world shares the DOM with content scripts and cannot
      // distinguish plain first-party light DOM from light DOM injected without extension URLs;
      // similarly, `el.shadowRoot` is null for both closed shadow hosts and shadow-less elements,
      // so closed-shadow detection relies on valid shadow-host tags / custom elements with empty
      // light DOM and overlay/interactive signals adjacent to login fields. Hard isolation still
      // rests on the per-tab access gate, private-values mode, narrow tainting, and screenshot
      // revalidation/masking.
      // This world may see closed roots too (PCodeBrowserAgentReach.makeAgentWorld), but these
      // heuristics were built for a page's view of a host, where only an open root shows.
      function openShadowRoot(el) {
        var root = el && el.shadowRoot;
        return root && root.mode !== 'closed' ? root : null;
      }
      // The shadow root to read and act inside: open roots, and closed ones on page content.
      // A closed root that loads extension resources is extension UI and stays opaque.
      function shadowOf(el) {
        var root = el && el.shadowRoot;
        if (!root || root.mode !== 'closed') return root || null;
        // A tab running web extensions keeps every closed root opaque: extension UI there can't
        // be told from page content reliably (adopted stylesheets, blob: assets, CSS-in-JS).
        if (privateValues || isExtensionElement(el)) return null;
        try {
          if (root.querySelector('[src*="-extension:" i],[href*="-extension:" i],[data*="-extension:" i]')) return null;
          var styles = root.querySelectorAll('style');
          for (var i = 0; i < styles.length; i++) {
            if (extensionSchemeRe.test(styles[i].textContent || '')) return null;
          }
        } catch (_) { return null; }
        return root;
      }
      function isClosedShadowHostNearLogin(el, computedStyle) {
        if (!el || el.nodeType !== 1 || openShadowRoot(el) || el.isContentEditable) return false;
        var tag = el.localName || '';
        var isCustom = tag.indexOf('-') !== -1;
        if (!isCustom && !shadowHostTags[tag]) return false;
        if (el.childNodes.length !== 0) return false;
        if (!loginAnchors().length) return false;
        var role = (el.getAttribute('role') || '').toLowerCase();
        if (role && nonExtensionRoles[role]) return false;
        var box = viewportBox(el);
        if (!box || box.width <= 0 || box.height <= 0) return false;
        var geom = nearLoginGeometry(el, box, isCustom ? 64 : 40);
        if (!geom.near) return false;
        if (isCustom) return true;
        var view = (el.ownerDocument && el.ownerDocument.defaultView) || window;
        if (hasPseudoContent(view, el)) return false;
        var style = computedStyle || view.getComputedStyle(el);
        if (!style) return false;
        // Never treat viewport-sized modal backdrops, non-interactive decorative overlays, or
        // first-party CSS-icon buttons (background/mask image without an extension scheme) as
        // closed shadow hosts.
        var vw = Math.max(window.innerWidth || 0, 1);
        var vh = Math.max(window.innerHeight || 0, 1);
        if ((box.width >= vw * 0.6 && box.height >= vh * 0.6) || (box.width > 520 && box.height > 520)) return false;
        if (style.pointerEvents === 'none') return false;
        if ((style.backgroundImage && style.backgroundImage !== 'none') ||
            (style.maskImage && style.maskImage !== 'none') ||
            (style.webkitMaskImage && style.webkitMaskImage !== 'none')) return false;
        var positioned = style.position === 'fixed' || style.position === 'absolute';
        var z = parseInt(style.zIndex, 10);
        if (positioned && (geom.overlaps || (Number.isFinite(z) && z > 0))) return true;
        if (el.matches(semanticSelector) || el.hasAttribute('aria-label')) return true;
        return false;
      }

      function isExtensionElement(el, computedStyle) {
        if (!el || el.nodeType !== 1) return false;
        if (el === document.body || el === document.documentElement || el === annotations) return false;
        if (hasExtensionOrigin(el, computedStyle)) return true;
        return isClosedShadowHostNearLogin(el, computedStyle);
      }

      function isInsideExtensionUI(el) {
        for (var node = el; node; node = node.parentElement || (node.getRootNode && node.getRootNode().host)) {
          if (isExtensionElement(node)) return true;
        }
        return false;
      }

      function isSensitive(el) {
        if (!el || el.nodeType !== 1) return false;
        if (tainted.has(el)) return true;
        // The child, not the top window, received trusted edits and native fills.
        if (el.ownerDocument !== bridgeDocument) {
          try {
            if (el.ownerDocument.defaultView.__pcodeBrowser.isSensitive(el)) return true;
          } catch (_) { return true; }
        }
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
        if (isSplitOTPInput(el)) {
          return true;
        }
        return false;
      }

      function isSplitOTPInput(el) {
        if (!el || (el.tagName || '').toLowerCase() !== 'input') return false;
        if (!isTextLike(el) || el.maxLength !== 1) return false;
        var scope = el.form;
        if (!scope) {
          var cur = el;
          for (var depth = 0; depth < 3; depth++) {
            var next = cur.parentElement || (cur.getRootNode && cur.getRootNode().host);
            if (!next || next === document.body || next === document.documentElement) break;
            cur = next;
          }
          scope = cur === el ? el.getRootNode() : cur;
        }
        if (!scope) return false;
        var siblings = queryAllDeep(scope, 'input').filter(function(node) {
          return isTextLike(node) && node.maxLength === 1 && isVisible(node);
        });
        if (siblings.length >= 4 && siblings.length <= 8 && siblings.indexOf(el) !== -1) {
          for (var i = 0; i < siblings.length; i++) tainted.add(siblings[i]);
          return true;
        }
        return false;
      }

      function editableValue(el) {
        return String((el.isContentEditable ? el.textContent : el.value) || '');
      }

      function hasPrivateValue(el) {
        if (!privateValues || !el || el.nodeType !== 1) return false;
        // A select an extension changed (card expiry, country) is private too; its untouched
        // default isn't anyone's fill.
        if (el.tagName === 'SELECT') {
          var changed = Array.prototype.some.call(el.options, function(o) { return o.selected !== o.defaultSelected; });
          return changed && agentValues.get(el) !== el.value;
        }
        if (!el.matches('input,textarea') && !el.isContentEditable) return false;
        if (el.matches('input[type=checkbox],input[type=radio],input[type=file],input[type=submit],' +
            'input[type=button],input[type=reset],input[type=image],input[type=range],input[type=color]')) return false;
        var value = editableValue(el);
        return value !== '' && agentValues.get(el) !== value;
      }

      // Taint editable controls on trusted AND synthetic input/change events unless this exact
      // element has an in-flight agent edit. Survives password show/hide type toggles, textareas,
      // contenteditable, open shadow roots, and same-origin frames.
      function isEditableControl(el) {
        if (!el || el.nodeType !== 1) return false;
        var tag = (el.tagName || '').toLowerCase();
        return tag === 'input' || tag === 'textarea' || tag === 'select' || !!el.isContentEditable;
      }
      function taintEditable(el) {
        if (!el || el.nodeType !== 1) return;
        tainted.add(el);
        if (el.isContentEditable) {
          for (var cur = el.parentElement; cur && cur.isContentEditable; cur = cur.parentElement) {
            tainted.add(cur);
          }
        }
      }
      // Note: open shadow roots created via `attachShadow({ mode: 'open' })` on an existing node
      // after `load` do not fire `MutationObserver` `childList`; we attach listeners via `focusin`,
      // `onEdit` composedPath traversal, and DOM walks (`readPage` / `queryAllDeep`).
      function onEdit(e) {
        if (typeof e.composedPath === 'function') {
          var path = e.composedPath();
          for (var p = 0; p < path.length; p++) {
            if (path[p] && path[p].host && path[p].nodeType === 11) watchRoot(path[p]);
          }
        }
        var target = (typeof e.composedPath === 'function' && e.composedPath()[0]) || e.target;
        if (target && target.nodeType === 3) target = target.parentElement;
        if (!target || target.nodeType !== 1) return;
        if (e.isTrusted) {
          // Native checkbox activation can fire trusted input/change even for a synthetic click.
          if (target.__pcodeChecking || isNativeAgentEdit(target)) return;
          // The `change` a blur fires after the agent's native typing, while the field still
          // holds exactly that text. Any edit by a person fires trusted `input` first.
          if (e.type === 'change' && agentValues.has(target) && agentValues.get(target) === editableValue(target)) return;
          taintEditable(target);
          return;
        }
        if (!isEditableControl(target)) return;
        // Exempt only the exact Event instance dispatched by our own agent operation on this element.
        if (agentEvents.get(e) === target || target.__pcodeChecking) return;
        taintEditable(target);
      }
      // The element the agent is driving with real AppKit input right now (see
      // PCodeBrowserAgentReach.extensionJS). Its trusted edits are the agent's, not a human's;
      // a label's or a contenteditable host's own control counts too.
      var nativeAgentEdit = null;
      function isNativeAgentEdit(target) {
        var el = nativeAgentEdit;
        if (!el || !target) return false;
        return target === el || (el.contains && el.contains(target)) ||
          (el.tagName === 'LABEL' && el.control === target);
      }
      var watchedRoots = new WeakSet();
      function scanTreeForTaintAndShadows(node) {
        if (!node) return;
        if (node.nodeType === 1) {
          if ((node.tagName || '').toLowerCase() === 'input' &&
              (node.getAttribute('type') || '').toLowerCase() === 'password') {
            tainted.add(node);
          }
          if (node.shadowRoot) {
            watchRoot(node.shadowRoot);
            scanTreeForTaintAndShadows(node.shadowRoot);
          }
        }
        if (typeof node.querySelectorAll === 'function') {
          var pws = node.querySelectorAll('input[type="password"]');
          for (var i = 0; i < pws.length; i++) tainted.add(pws[i]);
          var all = node.querySelectorAll('*');
          for (var j = 0; j < all.length; j++) {
            if (all[j].shadowRoot) {
              watchRoot(all[j].shadowRoot);
              scanTreeForTaintAndShadows(all[j].shadowRoot);
            }
          }
        }
      }
      function watchRoot(root) {
        if (!root || watchedRoots.has(root)) return;
        watchedRoots.add(root);
        root.addEventListener('input', onEdit, true);
        root.addEventListener('change', onEdit, true);
        if (typeof MutationObserver === 'function') {
          try {
            var mo = new MutationObserver(function(records) {
              for (var i = 0; i < records.length; i++) {
                var r = records[i];
                if (r.type === 'attributes' && r.attributeName === 'type') {
                  var target = r.target;
                  if (target && target.nodeType === 1) {
                    if ((r.oldValue || '').toLowerCase() === 'password' ||
                        (target.getAttribute('type') || '').toLowerCase() === 'password') {
                      tainted.add(target);
                    }
                  }
                } else if (r.type === 'childList') {
                  for (var j = 0; j < r.addedNodes.length; j++) {
                    scanTreeForTaintAndShadows(r.addedNodes[j]);
                  }
                }
              }
            });
            mo.observe(root, {
              subtree: true,
              childList: true,
              attributes: true,
              attributeFilter: ['type'],
              attributeOldValue: true
            });
          } catch (_) {}
        }
      }
      watchRoot(document);
      document.addEventListener('DOMContentLoaded', function() { scanTreeForTaintAndShadows(document); }, { once: true });
      window.addEventListener('load', function() { scanTreeForTaintAndShadows(document); }, { once: true });
      document.addEventListener('focusin', function(e) {
        if (typeof e.composedPath !== 'function') return;
        var path = e.composedPath();
        for (var i = 0; i < path.length; i++) {
          if (path[i] && path[i].host && path[i].nodeType === 11) {
            watchRoot(path[i]);
            scanTreeForTaintAndShadows(path[i]);
          }
        }
      }, true);

      // Current private text values here and in same-origin frames, so a copy the page made of
      // one (a "Continue as ..." chip, the title, an error) is scrubbed too. A value copied and
      // then cleared from its field can't be caught. Cached for one synchronous pass.
      var privateCache = null;
      function privateCopies() {
        if (!privateValues) return [];
        if (privateCache) return privateCache;
        var out = [];
        var all = queryAllDeep(document, editableSelector);
        for (var i = 0; i < all.length; i++) {
          var el = all[i];
          if (el.tagName === 'IFRAME') {
            try {
              var child = el.contentWindow && el.contentWindow.__pcodeBrowser;
              if (child && child.privateCopies) out = out.concat(child.privateCopies());
            } catch (_) {}
          } else if (el.tagName !== 'SELECT' && hasPrivateValue(el)) {
            var v = editableValue(el);
            if (v.length >= 3) out.push(v);
          }
        }
        privateCache = out;
        queueMicrotask(function() { privateCache = null; });
        return out;
      }

      var editableSelector = 'input, textarea, select, [contenteditable]:not([contenteditable=false]), iframe';

      function queryAllDeep(root, selector) {
        var out = [];
        if (!root || typeof root.querySelectorAll !== 'function') return out;
        var matched = root.querySelectorAll(selector);
        for (var i = 0; i < matched.length; i++) {
          out.push(matched[i]);
        }
        var all = root.querySelectorAll('*');
        for (var j = 0; j < all.length; j++) {
          if (all[j].shadowRoot) {
            watchRoot(all[j].shadowRoot);
            var inner = queryAllDeep(all[j].shadowRoot, selector);
            for (var k = 0; k < inner.length; k++) out.push(inner[k]);
          }
        }
        return out;
      }

      function isVisible(el) {
        if (!el || !el.getBoundingClientRect) return false;
        var view = (el.ownerDocument && el.ownerDocument.defaultView) || window;
        var style = view.getComputedStyle(el);
        if (!style || style.display === 'none' || style.visibility === 'hidden' || style.opacity === '0') {
          return false;
        }
        var r = el.getBoundingClientRect();
        return r.width > 0 && r.height > 0;
      }

      function redact(value) {
        var text = String(value || '');
        // Scrub before clipping or quoting. A truncation boundary can bisect a password.
        filledValues().concat(privateCopies()).forEach(function(v) { text = text.split(v).join('[REDACTED]'); });
        return text;
      }

      function labelFor(el, noText) {
        function caption(node) {
          // An ancestor's innerText can include a tainted editor or a textarea's default.
          if (!node || isSensitive(node) || node.isContentEditable || node.matches('input,textarea,select') ||
              node.querySelector('textarea,[contenteditable]') || node.shadowRoot) return '';
          return node.innerText || '';
        }
        var ids = (el.getAttribute('aria-labelledby') || '').trim();
        var label = ids && ids.split(/\s+/).map(function(id) {
          return caption(el.getRootNode().getElementById(id));
        }).join(' ').trim();
        label = label || el.getAttribute('aria-label') || caption(el.labels && el.labels[0]) ||
          el.getAttribute('alt') || el.getAttribute('placeholder') || el.getAttribute('title');
        if (!label && !noText && !isSensitive(el)) {
          label = el.matches('input[type=submit],input[type=button],input[type=reset]') ? el.value : caption(el);
        }
        return redact(label).replace(/\s+/g, ' ').trim().slice(0, 100);
      }

      // Identity belongs to a node, not its position. A stale ref must never target a replacement.
      var nodeRefs = new WeakMap();
      var nextRef = 1;
      function refFor(el) {
        if (isInsideExtensionUI(el)) return null;
        var key = nodeRefs.get(el);
        if (!key) {
          key = '@e' + nextRef++;
          nodeRefs.set(el, key);
        }
        refs.set(key, el);
        return key;
      }

      function resolveRef(raw) {
        var key = String(raw || '').trim();
        if (!key.startsWith('@')) key = '@' + key;
        var el = refs.get(key);
        if (el && isInsideExtensionUI(el)) {
          refs.delete(key);
          return null;
        }
        try {
          // isConnected stays true in a detached frame's old document.
          for (var node = el; node && node.isConnected;) {
            var doc = node.ownerDocument;
            if (doc === document) return el;
            node = doc.defaultView && doc.defaultView.frameElement;
            if (!node || node.contentDocument !== doc) break;
          }
        } catch (_) {}
        refs.delete(key);
        return null;
      }

      function inViewport(el) {
        var r = el.getBoundingClientRect();
        var view = el.ownerDocument.defaultView;
        while (view) {
          if (r.bottom <= 0 || r.right <= 0 || r.top >= view.innerHeight || r.left >= view.innerWidth) return false;
          if (view === window) return true;
          var frame = view.frameElement;
          if (!frame) return false;
          var box = frame.getBoundingClientRect();
          var x = box.left + frame.clientLeft, y = box.top + frame.clientTop;
          r = { top: y + r.top, bottom: y + r.bottom, left: x + r.left, right: x + r.right };
          view = frame.ownerDocument.defaultView;
        }
        return false;
      }

      function disabled(el) {
        return el.matches(':disabled') || !!el.closest('[inert],[aria-disabled=true]');
      }

      function describe(el) {
        var tag = el.localName;
        var role = el.getAttribute('role') || (tag === 'input' ? 'input:' + el.type :
          el.matches('a[href]') ? 'link' : /^h[1-6]$/.test(tag) ? 'heading' : tag);
        var line = '[' + redact(role).replace(/\s+/g, ' ').slice(0, 40) + '] ' + JSON.stringify(labelFor(el));
        if (disabled(el)) line += ' disabled';
        if (el.required) line += ' required';
        if (!isSensitive(el) && !hasPrivateValue(el) && el.matches('input,textarea,select') && el.matches(':user-invalid')) line += ' invalid';
        if (el.tagName === 'SELECT' && !isSensitive(el)) {
          line += ' options=' + JSON.stringify(Array.from(el.options).slice(0, 12).map(o => redact(o.value).slice(0, 40)));
        }
        if (el.readOnly) line += ' readonly';
        if (el.matches(':focus')) line += ' focused';
        ['checked', 'expanded', 'pressed', 'selected', 'current', 'invalid', 'required'].forEach(function(name) {
          var state = el.getAttribute('aria-' + name);
          if (state) line += ' ' + name + '=' + redact(state).replace(/\s+/g, ' ').slice(0, 24);
        });
        if (el.matches('input,textarea,select') || el.isContentEditable) {
          if (isSensitive(el) || hasPrivateValue(el)) line += ' value=[REDACTED]';
          else if (el.matches('input[type=checkbox],input[type=radio]')) line += el.checked ? ' checked' : ' unchecked';
          else if (el.value && el.type !== 'file') line += ' value=' + JSON.stringify(redact(el.value).slice(0, 60));
        }
        if (el.ownerDocument !== document) line += ' (frame)';
        if (el.getRootNode().host) line += ' (shadow)';
        return line;
      }

      var semanticSelector = 'a[href],button,input:not([type=hidden]),textarea,select,summary,dialog,h1,h2,h3,h4,h5,h6,' +
        '[tabindex]:not([tabindex="-1"]),[contenteditable]:not([contenteditable=false]),' +
        '[role]:not([role=presentation]):not([role=none]):not([role=generic])';

      // Walk the composed tree once, including assigned slots. Never mutate the page to hide
      // editors, and never fall back to reading a cross-origin or uninstrumented document.
      function readPage(scope, root) {
        var controls = [], text = [], dialog = false, frames = [];
        var stack = [{ node: document.body, scoped: !root, dialog: false }];
        while (stack.length) {
          var item = stack.pop(), el = item.node;
          if (!el) continue;
          var inside = item.scoped || el === root;
          var include = inside && (scope !== 'dialog' || item.dialog);
          if (el.nodeType === 3) {
            if (include && item.visible) text.push(el.data);
            continue;
          }
          if (el.nodeType !== 1 || el.matches('script,style,noscript,template,[aria-hidden=true]')) continue;
          if (isExtensionElement(el)) continue;
          var style = el.ownerDocument.defaultView.getComputedStyle(el);
          if (style.display === 'none' || style.opacity === '0' || style.contentVisibility === 'hidden') continue;
          var visible = style.visibility === 'visible' && (scope !== 'viewport' || inViewport(el));
          var isDialog = el.matches('dialog[open],[role=dialog],[role=alertdialog]') && isVisible(el);
          if (isDialog) {
            dialog = true;
            include = inside;
          }
          if (include && visible) {
            if (el.localName === 'br' || !style.display.startsWith('inline')) text.push('\n');
            if (el.matches(semanticSelector) && isVisible(el)) controls.push(el);
          }
          if (el.matches('input,textarea,select') || isSensitive(el) || hasPrivateValue(el)) continue;
          if (el.shadowRoot) watchRoot(el.shadowRoot);
          var children = (shadowOf(el) || el).childNodes;
          if (el.localName === 'slot' && el.assignedNodes) {
            var assigned = el.assignedNodes({ flatten: true });
            if (assigned.length) children = assigned;
          } else if (el.matches('iframe,frame')) {
            if (!isVisible(el)) continue;
            try {
              var child = el.contentDocument;
              // Another origin's document: its own bridge reads it, and Swift merges that in.
              if (!child && include && visible && el.contentWindow) frames.push(el);
              if (!child || !child.defaultView.__pcodeBrowser?.isSensitive) continue;
              children = [child.body];
            } catch (_) { continue; }
          }
          for (var i = children.length - 1; i >= 0; i--) {
            stack.push({ node: children[i], scoped: inside, dialog: item.dialog || isDialog, visible: visible });
          }
        }
        return { controls: controls, dialog: dialog, frames: frames,
          text: redact(text.join('')).replace(/[^\S\n]+/g, ' ').replace(/ *\n\s*/g, '\n').trim() };
      }

      function containsText(haystack, needle) {
        return haystack.toLowerCase().includes(String(needle).toLowerCase());
      }

      var agentSensitiveNames = {
        code:1, token:1, access_token:1, id_token:1, refresh_token:1, auth:1, key:1,
        sig:1, signature:1, password:1, passwd:1, pwd:1, pass:1, passcode:1, secret:1,
        reset:1, reset_token:1, otp:1, totp:1, mfa:1, '2fa':1, pin:1, jwt:1, session:1,
        sessionid:1, sid:1, jsessionid:1, phpsessid:1, code_verifier:1, magic:1,
        magic_link:1, credential:1, credentials:1, apikey:1, bearer:1, cookie:1,
        nonce:1, assertion:1, saml:1, ticket:1, grant:1, cvv:1, cvc:1
      };
      var agentSensitiveWords = {
        token:1, secret:1, password:1, passwd:1, pwd:1, passcode:1, otp:1, totp:1,
        mfa:1, '2fa':1, apikey:1, jwt:1, bearer:1, credential:1, credentials:1,
        signature:1, cookie:1, magic:1, reset:1, saml:1, jsessionid:1, phpsessid:1, verifier:1
      };
      var agentCodePrefixes = {
        auth:1, authorization:1, verify:1, verification:1, security:1, otp:1, totp:1,
        mfa:1, '2fa':1, pass:1, login:1, confirm:1, confirmation:1, reset:1, access:1,
        secret:1, recovery:1, backup:1, challenge:1, invite:1, device:1, user:1,
        one:1, time:1, pin:1, email:1, sms:1
      };
      var agentKeyPrefixes = {
        api:1, access:1, auth:1, secret:1, private:1, session:1, client:1, signing:1,
        master:1, encryption:1
      };
      function isAgentSensitiveQueryKey(raw) {
        var decoded = String(raw || '');
        try { decoded = decodeURIComponent(decoded); } catch (_) {}
        var lower = decoded.toLowerCase();
        if (agentSensitiveNames[lower] || /_token$/.test(lower)) return true;
        var split = decoded.replace(/([A-Z]+)([A-Z][a-z])/g, '$1_$2').replace(/([a-z0-9])([A-Z])/g, '$1_$2');
        var words = split.toLowerCase().split(/[_\-.\[\]]+/).filter(Boolean);
        if (!words.length) return false;
        for (var i = 0; i < words.length; i++) if (agentSensitiveWords[words[i]]) return true;
        var last = words[words.length - 1];
        if (last === 'code') {
          for (var j = 0; j < words.length - 1; j++) if (agentCodePrefixes[words[j]]) return true;
        }
        if (last === 'key') {
          for (var k = 0; k < words.length - 1; k++) if (agentKeyPrefixes[words[k]]) return true;
        }
        if (last === 'id') {
          for (var m = 0; m < words.length - 1; m++) if (words[m] === 'session') return true;
        }
        return false;
      }
      function stripAgentUrlFallback(raw) {
        var base = String(raw || '').split(/[?#]/)[0];
        base = base.replace(/^([a-z][a-z0-9+.-]*:\/\/)[^/?#]*@/i, '$1');
        return base.replace(/^[^/?#:]+:[^/?#@]*@/, '');
      }
      function scrubAgentUrl(raw, depth) {
        if ((depth || 0) > 2) return stripAgentUrlFallback(raw);
        try {
          var u = new URL(String(raw || ''));
          if (u.protocol === 'http:' || u.protocol === 'https:') {
            u.username = '';
            u.password = '';
            u.hash = '';
            var kept = [];
            u.searchParams.forEach(function(val, key) {
              if (isAgentSensitiveQueryKey(key)) return;
              var outVal = /^https?:\/\//i.test(val) ? scrubAgentUrl(val, (depth || 0) + 1) : val;
              kept.push(encodeURIComponent(key) + '=' + encodeURIComponent(outVal));
            });
            return u.origin + u.pathname + (kept.length ? '?' + kept.join('&') : '');
          }
          return u.origin !== 'null' ? (u.origin + u.pathname) : stripAgentUrlFallback(raw);
        } catch (_) {
          return stripAgentUrlFallback(raw);
        }
      }

      // Polls must not allocate refs or consume a changes_only baseline.
      function probe(params = {}) {
        var page = readPage('page', null);
        var lines = page.controls.map(describe);
        var content = lines.join('\n') + '\n' + page.text;
        var safeUrl = scrubAgentUrl(location.href);
        var matched = (!params.text || containsText(content, params.text)) &&
          (!params.gone || !containsText(content, params.gone)) &&
          (!params.url_contains || safeUrl.includes(params.url_contains)) &&
          (typeof params.dialog !== 'boolean' || page.dialog === params.dialog);
        if (params.ref) {
          var el = resolveRef(params.ref);
          var visible = !!el && page.controls.includes(el);
          matched = matched && (params.state === 'hidden' ? !visible :
            visible && (params.state !== 'enabled' || !disabled(el)));
        }
        return { ok: true, matched: matched, summary: 'dialog=' + page.dialog + '\n' +
          lines.join('\n').slice(0, 2000) + '\n' + page.text.slice(0, 1000) };
      }

      // `window.frames` indices from this window down to `win`. Every step is allowed across
      // origins (parent, frames, length, index access and identity), so it works for any frame.
      function relativeFramePath(win) {
        var path = [];
        try {
          for (var depth = 0; win && win !== window && depth < 16; depth++) {
            var parent = win.parent, index = -1;
            if (!parent || parent === win) return null;
            for (var i = 0; i < parent.frames.length; i++) {
              if (parent.frames[i] === win) { index = i; break; }
            }
            if (index < 0) return null;
            path.unshift(index);
            win = parent;
          }
        } catch (_) { return null; }
        return win === window ? path : null;
      }

      // Keep a few independent baselines so a scoped find doesn't consume the page diff.
      var baselines = new Map();
      function snapshot(params = {}) {
        for (var key of refs.keys()) resolveRef(key);
        var root = params.ref ? resolveRef(params.ref) : null;
        if (params.ref && !root) return { ok: false, error: 'Stale or unknown ref. Run browser_snapshot again.' };
        var scope = params.scope || 'page', query = String(params.query || '').trim();
        var page = readPage(scope, root);
        var rows = new Map();
        page.controls.forEach(function(el) {
          var line = describe(el);
          if (!query || containsText(line, query)) {
            var ref = refFor(el);
            if (ref) rows.set(ref, line);
          }
        });
        var text = page.text;
        if (query) text = text.split('\n').filter(function(s) { return containsText(s, query); }).join('\n');
        var id = JSON.stringify([scope, root && nodeRefs.get(root), query.toLowerCase()]);
        var offset = Math.max(0, Math.floor(Number(params.offset) || 0));
        var last = baselines.get(id);
        var before = params.changes_only && last && (offset ? last.before : last.current);
        var lines = [];
        rows.forEach(function(line, ref) {
          if (!before || before.rows.get(ref) !== line) lines.push(ref + ' ' + line);
        });
        if (before) before.rows.forEach(function(_, ref) {
          if (!rows.has(ref)) lines.push(ref + ' [removed]');
        });
        if (!offset) {
          baselines.set(id, { current: { rows: rows, text: text }, before: before });
          if (baselines.size > 6) baselines.delete(baselines.keys().next().value);
        }
        if (before) {
          // Never replay old text: a field can become sensitive between snapshots.
          var oldLines = new Set(before.text.split('\n'));
          text = text.split('\n').filter(function(s) { return !oldLines.has(s); }).join('\n');
        }
        var end = offset + 120, result = lines.slice(offset, end);
        if (lines.length > end) result.push('[truncated: ' + lines.length + ' rows; next offset=' + end + ']');
        if (text.length > 4000) text = text.slice(0, 4000) + '\n[truncated: narrow the scope or query]';
        var pageResult = { ok: true, url: scrubAgentUrl(location.href), title: redact(document.title), elements: result.join('\n'), text: text };
        // Visible cross-origin frames in scope, as window.frames index paths from this window.
        pageResult.frames = page.frames.map(function(el) { return relativeFramePath(el.contentWindow); })
          .filter(function(path) { return path !== null; });
        if (params.workflow) {
          pageResult.destinations = {};
          for (var ref of Array.from(rows.keys()).slice(offset, end)) {
            var el = resolveRef(ref), link = el.closest('a[href]'), form = el.form;
            pageResult.destinations[ref] = JSON.stringify([el.ownerDocument.URL, link?.href, link?.target,
              form?.action, form?.method, form?.target, el.formAction, el.formMethod, el.formTarget]);
          }
        }
        return pageResult;
      }

      function setNativeValue(el, value, composed = false, isAgent = false) {
        var view = el.ownerDocument.defaultView;
        var proto = el.tagName === 'TEXTAREA'
          ? view.HTMLTextAreaElement.prototype
          : view.HTMLInputElement.prototype;
        var desc = Object.getOwnPropertyDescriptor(proto, 'value');
        if (desc && desc.set) {
          desc.set.call(el, value);
        } else {
          el.value = value;
        }
        var inputEvt = new Event('input', { bubbles: true, composed: composed });
        var changeEvt = new Event('change', { bubbles: true });
        if (isAgent) {
          dispatchAgentEvent(el, inputEvt);
          dispatchAgentEvent(el, changeEvt);
        } else {
          el.dispatchEvent(inputEvt);
          el.dispatchEvent(changeEvt);
        }
      }

      function collectMaskTargets(doc) {
        var targets = [];
        var seen = new Set();
        function addTarget(node) {
          if (!seen.has(node)) {
            seen.add(node);
            targets.push(node);
          }
        }
        var all = queryAllDeep(doc, editableSelector);
        for (var i = 0; i < all.length; i++) {
          var el = all[i];
          if (!isVisible(el)) continue;
          var tag = (el.tagName || '').toLowerCase();
          if (tag === 'iframe') {
            // Mask cross-origin iframes (e.g., Stripe/Auth0/Okta login/payment embeds) during capture.
            var childDoc = null;
            try { childDoc = el.contentDocument; } catch (_) { childDoc = null; }
            if (!childDoc) {
              addTarget(el);
              continue;
            }
            // Same-origin frame: mask its sensitive fields too, asking its own bridge first since
            // only it knows what it filled. Mask the whole frame if that fails.
            try {
              var childBridge = el.contentWindow && el.contentWindow.__pcodeBrowser;
              var inner = childBridge && childBridge.maskTargets
                ? childBridge.maskTargets()
                : collectMaskTargets(childDoc);
              for (var j = 0; j < inner.length; j++) addTarget(inner[j]);
            } catch (_) {
              addTarget(el);
            }
          } else if (isSensitive(el) || hasPrivateValue(el)) {
            addTarget(el);
          }
        }
        // Also mask visible extension-injected overlays/shadow hosts so inline vault popups
        // never appear unmasked in screenshots.
        var allEls = queryAllDeep(doc, '*');
        for (var e = 0; e < allEls.length; e++) {
          var node = allEls[e];
          if (seen.has(node)) continue;
          var view = (node.ownerDocument && node.ownerDocument.defaultView) || window;
          var style = view.getComputedStyle(node);
          if (!style || style.display === 'none' || style.visibility === 'hidden' || style.opacity === '0') continue;
          var r = node.getBoundingClientRect();
          if (r.width <= 0 || r.height <= 0) continue;
          if (isExtensionElement(node, style)) {
            addTarget(node);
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
      // Includes what the bridges of same-origin child frames filled, since this page can read
      // and copy those too.
      function ownFilledValues() {
        var out = [];
        filledRefs = filledRefs.filter(function(ref) { return !!ref.deref(); });
        filledRefs.forEach(function(ref) {
          var v = String(ref.deref().value || '');
          if (v.length >= 3 && out.indexOf(v) === -1) out.push(v);
        });
        return out;
      }
      // Cached for one synchronous pass (a snapshot calls this per element); cleared on the
      // next microtask, so a later fill is always seen.
      var filledCache = null;
      function filledValues() {
        if (filledCache) return filledCache;
        var out = ownFilledValues();
        // Frame elements, including inside shadow roots and <object>. Cross-origin children
        // throw and are skipped.
        var frameEls = [];
        (function collect(root) {
          var els = root.querySelectorAll('*');
          for (var j = 0; j < els.length; j++) {
            var tag = els[j].tagName;
            if (tag === 'IFRAME' || tag === 'FRAME' || tag === 'OBJECT') frameEls.push(els[j]);
            if (els[j].shadowRoot) collect(els[j].shadowRoot);
          }
        })(document);
        for (var i = 0; i < frameEls.length; i++) {
          try {
            var childWindow = frameEls[i].contentWindow;
            var childBridge = childWindow && childWindow.__pcodeBrowser;
            if (!childBridge || !childBridge.filledValues) continue;
            childBridge.filledValues().forEach(function(v) {
              if (out.indexOf(v) === -1) out.push(v);
            });
          } catch (_) {}
        }
        filledCache = out;
        queueMicrotask(function() { filledCache = null; });
        return out;
      }
      // A document whose own origin is opaque (sandboxed iframe, CSP `sandbox`, srcdoc frames
      // whose URL origin differs) is never described as fillable and never filled.
      function hasOwnOrigin() {
        try {
          return self.origin !== 'null' && self.origin === location.origin;
        } catch (_) {
          return false;
        }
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
        var pos = a.compareDocumentPosition(b);
        if (!(pos & Node.DOCUMENT_POSITION_DISCONNECTED)) {
          return !!(pos & Node.DOCUMENT_POSITION_FOLLOWING);
        }
        function rootChain(node) {
          var chain = [node];
          var cur = node;
          while (cur && cur.getRootNode) {
            var r = cur.getRootNode();
            if (r && r.host) {
              chain.push(r.host);
              cur = r.host;
            } else {
              break;
            }
          }
          return chain;
        }
        var ca = rootChain(a);
        var cb = rootChain(b);
        for (var i = 0; i < ca.length; i++) {
          for (var j = 0; j < cb.length; j++) {
            if (ca[i] === cb[j]) continue;
            var p = ca[i].compareDocumentPosition(cb[j]);
            if (!(p & Node.DOCUMENT_POSITION_DISCONNECTED)) {
              return !!(p & Node.DOCUMENT_POSITION_FOLLOWING);
            }
          }
        }
        return false;
      }

      // Finds the username, current-password, and OTP fields a password manager should fill.
      // Signup/change-password forms (only `new-password` fields) yield no password field.
      function findLoginFields() {
        var inputs = queryAllDeep(document, 'input').filter(function(el) {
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

      function failure(error) { return { ok: false, error: error }; }
      function success(message) { return { ok: true, message: message }; }
      var staleRef = 'Unknown or stale ref. Run browser_snapshot again.';
      var privateField = 'Refused to interact with a sensitive field. Call browser_request_human.';
      var stalePoint = 'No matching screenshot or layout changed. Take another browser_screenshot.';

      function protectedTarget(el) {
        for (var node = el; node; node = node.parentElement || node.getRootNode().host) {
          if (isSensitive(node) || isExtensionElement(node) || node.type === 'file') return true;
          if (node.tagName === 'LABEL' && node.control &&
              (isSensitive(node.control) || isExtensionElement(node.control) || node.control.type === 'file')) return true;
        }
        return false;
      }

      // Frame borders and CSS scaling affect both screenshot coordinates and the inspector overlay.
      function frameBox(frame) {
        var r = frame.getBoundingClientRect();
        var sx = r.width / frame.offsetWidth, sy = r.height / frame.offsetHeight;
        return { x: r.left + frame.clientLeft * sx, y: r.top + frame.clientTop * sy, sx: sx, sy: sy };
      }
      function viewportBox(el) {
        var r = el.getBoundingClientRect();
        var x = r.left, y = r.top, w = r.width, h = r.height;
        for (var view = el.ownerDocument.defaultView; view !== window; view = view.parent) {
          if (!view || !view.frameElement) return null;
          var f = frameBox(view.frameElement);
          x = f.x + x * f.sx; y = f.y + y * f.sy;
          w *= f.sx; h *= f.sy;
        }
        return { left: x, top: y, width: w, height: h };
      }

      // Keep only geometry and weak identities, never copied text or values. A hit must match
      // the captured node and box at every frame/shadow boundary, not just the window size.
      var capture = null;
      function forgetLayout() {
        if (capture) capture.observer.disconnect();
        capture = null;
      }
      function rememberLayout() {
        forgetLayout();
        var boxes = new WeakMap();
        // An unchanged box can become the top hit when a dialog disappears. Invalidate on
        // DOM/stacking changes too, even when the newly exposed target didn't move at all.
        var observer = new MutationObserver(forgetLayout);
        function visit(root) {
          observer.observe(root, { subtree: true, childList: true, characterData: true,
            attributes: true, attributeFilter: ['class', 'style', 'hidden', 'open', 'inert'] });
          for (var el of root.querySelectorAll('*')) {
            var r = el.getBoundingClientRect(), view = el.ownerDocument.defaultView;
            if (r.width && r.height && r.bottom > 0 && r.right > 0 &&
                r.left < view.innerWidth && r.top < view.innerHeight && isVisible(el)) {
              boxes.set(el, r);
              if (el.tagName === 'IFRAME' && el.contentDocument) visit(el.contentDocument);
            }
            if (shadowOf(el)) visit(shadowOf(el));
          }
        }
        visit(document);
        capture = { observer: observer, boxes: boxes, width: innerWidth, height: innerHeight, x: scrollX, y: scrollY };
      }
      function clickAt(x, y) {
        if (!Number.isFinite(x) || !Number.isFinite(y) || x < 0 || y < 0 || x >= innerWidth || y >= innerHeight)
          return failure('Expected viewport CSS pixel coordinates.');
        if (capture && capture.observer.takeRecords().length) forgetLayout();
        if (!capture || capture.width !== innerWidth || capture.height !== innerHeight ||
            capture.x !== scrollX || capture.y !== scrollY) return failure(stalePoint);
        var root = document;
        while (root) {
          var el = root.elementFromPoint(x, y);
          if (!el || el === root.host) return failure(stalePoint);
          var before = capture.boxes.get(el), now = el.getBoundingClientRect();
          if (!before || before.left !== now.left || before.top !== now.top ||
              before.width !== now.width || before.height !== now.height) return failure(stalePoint);
          if (isInsideExtensionUI(el)) return failure('Refused to interact with browser extension UI.');
          if (protectedTarget(el)) return failure(privateField);
          if (el.tagName === 'IFRAME') {
            if (!el.contentDocument) return failure('Cannot click inside a cross-origin frame.');
            var f = frameBox(el);
            x = (x - f.x) / f.sx; y = (y - f.y) / f.sy;
            root = el.contentDocument;
          } else if (shadowOf(el)) {
            root = shadowOf(el);
          } else {
            forgetLayout();
            return activate(el, { clientX: x, clientY: y });
          }
        }
        return failure(stalePoint);
      }

      var annotations = null;
      function annotate(enabled) {
        if (annotations) {
          annotations.remove();
          if (capture) capture.observer.takeRecords(); // Ignore our own overlay removal.
        }
        annotations = null;
        if (enabled) {
          annotations = document.createElement('div');
          annotations.setAttribute('aria-hidden', 'true');
          annotations.style.cssText = 'all:initial!important;position:fixed!important;inset:0!important;pointer-events:none!important;z-index:2147483647!important;overflow:hidden!important';
          var layer = annotations.attachShadow({ mode: 'closed' });
          for (var control of readPage('viewport', null).controls) refFor(control);
          for (var ref of refs.keys()) {
            var el = resolveRef(ref);
            if (!el || !isVisible(el)) continue;
            var r = viewportBox(el);
            if (!r || r.left + r.width <= 0 || r.top + r.height <= 0 || r.left >= innerWidth || r.top >= innerHeight) continue;
            var label = document.createElement('span');
            label.textContent = ref;
            label.style.cssText = 'position:absolute;background:#5025af;color:white;border:1px solid white;padding:1px 3px;font:bold 12px monospace;pointer-events:none';
            label.style.left = Math.max(0, r.left) + 'px';
            label.style.top = Math.max(0, r.top - 15) + 'px';
            layer.appendChild(label);
          }
          document.documentElement.appendChild(annotations);
        }
        return success(enabled ? 'Added ref labels.' : 'Removed ref labels.');
      }

      function center(el) {
        el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
        var r = el.getBoundingClientRect();
        return { clientX: r.left + r.width / 2, clientY: r.top + r.height / 2 };
      }
      function mouse(el, type, point, buttons) {
        var view = el.ownerDocument.defaultView;
        var enter = type.endsWith('enter');
        var EventClass = type.startsWith('pointer') ? view.PointerEvent : view.MouseEvent;
        return el.dispatchEvent(new EventClass(type, {
          ...point, view: view, bubbles: !enter, cancelable: !enter, composed: !enter,
          pointerType: 'mouse', pointerId: 1, isPrimary: true, buttons: buttons || 0,
          detail: /^(mousedown|mouseup|click)$/.test(type) ? 1 : 0
        }));
      }
      function hover(el, point) {
        for (var type of ['pointerover', 'pointerenter', 'mouseover', 'mouseenter', 'pointermove', 'mousemove']) {
          mouse(el, type, point);
        }
      }
      function activate(el, point) {
        if (el.closest(':disabled,[inert]')) return failure('Control is disabled.');
        point = point || center(el);
        hover(el, point);
        var down = mouse(el, 'pointerdown', point, 1);
        if (down && mouse(el, 'mousedown', point, 1)) {
          var focus = el.closest('input,textarea,select,button,a[href],[tabindex],[contenteditable]');
          if (focus) focus.focus({ preventScroll: true });
        }
        mouse(el, 'pointerup', point);
        if (down) mouse(el, 'mouseup', point);
        if (!el.isConnected) return failure(staleRef);
        // A single MouseEvent performs native activation (including checkbox toggling).
        var toggle = el.matches('input[type=checkbox],input[type=radio]');
        if (toggle) el.__pcodeChecking = true;
        try { mouse(el, 'click', point); }
        finally { if (toggle) delete el.__pcodeChecking; }
        return success('Clicked element.');
      }

      function drag(el, target) {
        if (!target || !isVisible(target)) return failure(staleRef);
        if (protectedTarget(target)) return failure(privateField);
        var view = el.ownerDocument.defaultView;
        if (target.ownerDocument !== el.ownerDocument) return failure('Cannot drag across documents.');
        var data = new view.DataTransfer();
        function send(node, type, point) {
          return node.dispatchEvent(new view.DragEvent(type, {
            ...point, dataTransfer: data, bubbles: true, composed: true, cancelable: true
          }));
        }
        var start = center(el);
        if (!send(el, 'dragstart', start)) return failure('Drag cancelled.');
        var end = center(target);
        send(target, 'dragenter', end);
        send(target, 'dragover', end);
        send(target, 'drop', end);
        send(el, 'dragend', end);
        return success('Dispatched drag and drop.');
      }

      function implicitSubmit(form) {
        var controls = Array.from(form.elements);
        var submit = controls.find(node => node.type === 'submit' || node.type === 'image');
        if (submit) {
          if (!submit.matches(':disabled')) submit.click();
        } else if (controls.filter(node => node.tagName === 'INPUT' &&
            /^(text|search|tel|url|email|password|date|month|week|time|datetime-local|number)$/.test(node.type)).length <= 1) {
          form.requestSubmit();
        }
      }

      function press(el, key) {
        if (typeof key !== 'string' || !key) return failure('Expected a key.');
        center(el);
        el.focus();
        if (protectedTarget(el)) return failure(privateField);
        var view = el.ownerDocument.defaultView;
        var parts = key.split('+');
        key = parts.pop();
        var modifiers = new Set(parts);
        if (key === 'Space') key = ' ';
        var code = key === ' ' ? 'Space' : /^[a-z]$/i.test(key) ? 'Key' + key.toUpperCase() : key;
        function send(type) {
          return el.dispatchEvent(new view.KeyboardEvent(type, {
            key: key, code: code, bubbles: true, cancelable: true, composed: true,
            shiftKey: modifiers.has('Shift'), altKey: modifiers.has('Alt'),
            metaKey: modifiers.has('Meta'), ctrlKey: modifiers.has('Control')
          }));
        }
        if (send('keydown') && el.isConnected && !protectedTarget(el)) {
          if (key === 'Tab') {
            var container = el.closest('dialog[open],[aria-modal=true]') || el.getRootNode();
            var stops = Array.from(container.querySelectorAll(semanticSelector)).filter(node =>
              node.tabIndex >= 0 && isVisible(node) && !disabled(node));
            var next = stops[stops.indexOf(el) + (modifiers.has('Shift') ? -1 : 1)];
            if (next && !protectedTarget(next)) next.focus();
          } else if (key === 'Escape' && el.closest('dialog[open]')) {
            var dialog = el.closest('dialog[open]');
            if (dialog.dispatchEvent(new view.Event('cancel', {cancelable:true}))) dialog.close();
          } else if (key === ' ' && el.matches('input[type=checkbox],input[type=radio]')) activate(el);
          else if ((key === 'Enter' && el.matches('button,a[href],input[type=submit],input[type=button]')) ||
                   (key === ' ' && el.matches('button'))) el.click();
          else if (key === 'Enter' && el.tagName === 'INPUT' && el.form) implicitSubmit(el.form);
        }
        send('keyup');
        return success('Dispatched key events.');
      }

      function enterText(el, text) {
        center(el);
        el.focus();
        if (!el.isConnected || !isVisible(el)) return failure(staleRef);
        if (protectedTarget(el)) return failure(privateField);
        if (el.matches(':disabled') || el.readOnly) return failure('Control is not editable.');
        if (el.isContentEditable) {
          el.textContent = text;
          dispatchAgentEvent(el, new Event('input', { bubbles: true, composed: true }));
        } else {
          setNativeValue(el, text, true, true);
        }
        // Only an exact echo counts as the agent's: a page that rewrote it may have put anything there.
        if (editableValue(el) === text) agentValues.set(el, text);
        return success('Updated text.');
      }

      function updateField(el, action, value, validateOnly) {
        if (!el || !isVisible(el)) return failure(staleRef);
        if (protectedTarget(el)) return failure(privateField);
        if (el.matches(':disabled') || el.readOnly) return failure('Control is not editable.');
        if (action === 'fill_form') {
          action = el.tagName === 'SELECT' ? 'select' : el.matches('input[type=checkbox],input[type=radio]') ? 'check' : 'type';
        }
        if (action === 'check') {
          if (!el.matches('input[type=checkbox],input[type=radio]') || typeof value !== 'boolean')
            return failure('Expected a checkbox or radio and boolean checked state.');
          if (!value && el.type === 'radio' && el.checked) return failure('Select another radio instead.');
          if (!validateOnly && el.checked !== value) {
            var result = activate(el);
            if (!result.ok) return result;
            if (el.checked !== value) return failure('Checked state did not change.');
          }
        } else if (action === 'select') {
          if (el.matches('[role=combobox],[role=listbox]') && el.tagName !== 'SELECT') {
            var list = el.getRootNode().getElementById(el.getAttribute('aria-controls')) || el;
            var choices = Array.from(list.querySelectorAll('[role=option]')).filter(o =>
              isVisible(o) && !disabled(o) && !protectedTarget(o) && labelFor(o) === value);
            if (choices.length !== 1) return failure('Open the list and choose a unique visible option.');
            return validateOnly ? success('Found option.') : activate(choices[0]);
          }
          if (el.tagName !== 'SELECT' || typeof value !== 'string') return failure('Expected a select and option value.');
          var enabled = Array.from(el.options).filter(o => !o.matches(':disabled'));
          var options = enabled.filter(o => o.value === value);
          if (!options.length) options = enabled.filter(o => o.label.trim() === value);
          if (options.length !== 1) return failure('Choose a unique enabled option by value or label.');
          var option = options[0];
          if (!validateOnly) {
            center(el);
            el.selectedIndex = option.index;
            dispatchAgentEvent(el, new Event('input', { bubbles: true, composed: true }));
            dispatchAgentEvent(el, new Event('change', { bubbles: true }));
            if (el.value === option.value) agentValues.set(el, el.value);
          }
        } else {
          if (typeof value !== 'string' || !(el.isContentEditable || el.tagName === 'TEXTAREA' ||
              (el.tagName === 'INPUT' && /^(text|search|tel|url|email|number|date|datetime-local|month|week|time)$/.test(el.type))))
            return failure('Expected a text field and string value.');
          if (!validateOnly) return enterText(el, value);
        }
        return success('Updated control.');
      }

      function interact(action, params) {
        try {
          if (action === 'annotate') return annotate(params.enabled === true);
          if (action === 'click_at') return clickAt(params.x, params.y);
          if (action === 'fill_form') {
            if (!Array.isArray(params.fields) || !params.fields.length || params.fields.length > 30) return failure('Expected 1–30 form fields.');
            // Preflight every field before making edits; recheck after each page event handler.
            for (var validateOnly of [true, false]) {
              for (var field of params.fields) {
                var result = updateField(resolveRef(field.ref), action, field.value, validateOnly);
                if (!result.ok) return result;
              }
            }
            return success('Filled ' + params.fields.length + ' fields.');
          }
          var el = resolveRef(params.ref);
          if (!el || !isVisible(el)) return failure(staleRef);
          if (action === 'scroll_to') { center(el); return success('Scrolled to element.'); }
          if (protectedTarget(el)) return failure(privateField);
          if (action === 'hover') { hover(el, center(el)); return success('Dispatched hover events.'); }
          if (action === 'drag') return drag(el, resolveRef(params.target));
          if (action === 'press') return press(el, params.key);
          if (action === 'check') return updateField(el, action, params.checked, false);
          if (action === 'select') return updateField(el, action, params.value, false);
          return failure('Unsupported browser action.');
        } catch (_) {
          return failure('Could not perform browser action. Refresh the snapshot and retry.');
        }
      }

      window.__pcodeBrowser = {
        interact: interact,
        // `opaque` marks a document whose own origin is opaque: its fields still count for the
        // auth-wall check, but it is never a fill target.
        describeLoginForm: function() {
          var f = findLoginFields();
          return {
            ok: true,
            origin: window.location.origin,
            href: window.location.href,
            opaque: !hasOwnOrigin(),
            username: !!f.username,
            password: !!f.password,
            otp: !!f.otp
          };
        },
        // Subframe fill discovery. Booleans and sizes only, never field values, and the origin
        // rather than the full URL. `visible` means a fill target intersects the top-level
        // viewport right now (so not hidden or off-screen).
        describeFrame: function() {
          if (!hasOwnOrigin()) return Promise.resolve({ ok: false, opaque: true });
          var f = findLoginFields();
          var shape = {
            ok: true,
            token: frameToken,
            origin: window.location.origin,
            username: !!f.username,
            password: !!f.password,
            otp: !!f.otp,
            width: window.innerWidth,
            height: window.innerHeight,
            visible: false
          };
          var target = f.password || f.username || f.otp;
          if (!target || typeof IntersectionObserver !== 'function') {
            return Promise.resolve(shape);
          }
          return new Promise(function(resolve) {
            var done = false;
            var observer = new IntersectionObserver(function(entries) {
              if (done) return;
              done = true;
              observer.disconnect();
              shape.visible = entries.some(function(e) {
                return e.isIntersecting && e.intersectionRect.width > 0 && e.intersectionRect.height > 0;
              });
              resolve(shape);
            });
            observer.observe(target);
            setTimeout(function() {
              if (done) return;
              done = true;
              observer.disconnect();
              resolve(shape);
            }, 1000);
          });
        },
        // Same-origin parent frames call these while masking a screenshot or redacting a snapshot.
        maskTargets: function() {
          return collectMaskTargets(document);
        },
        privateCopies: function() {
          return privateCopies();
        },
        filledValues: function() {
          return filledValues();
        },
        // Called only from the native Fill button. Every target is tainted before its value is
        // written, and nothing read back from the page is returned. A subframe also has to be the
        // same document Swift picked (`expectedToken`), not just the same origin.
        fillCredentials: function(expectedOrigin, username, password, totp, expectedToken) {
          var sameDocument = isTopFrame && expectedToken === undefined ? true : expectedToken === frameToken;
          if (!hasOwnOrigin() || window.location.origin !== expectedOrigin || !sameDocument) {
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
          var inputs = queryAllDeep(document, 'input[type="password"], input[autocomplete*="password"], input[autocomplete*="one-time-code"]');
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
            var targets = collectMaskTargets(document);
            var targetBoxes = new Map();
            var rects = [];
            var unresolved = 0;
            for (var i = 0; i < targets.length; i++) {
              var el = targets[i];
              var box = viewportBox(el);
              if (!box || !Number.isFinite(box.left) || !Number.isFinite(box.top) ||
                  !Number.isFinite(box.width) || !Number.isFinite(box.height)) {
                unresolved++;
              } else {
                targetBoxes.set(el, box);
                if (box.width > 0 && box.height > 0 &&
                    box.left + box.width > 0 && box.top + box.height > 0 &&
                    box.left < window.innerWidth && box.top < window.innerHeight) {
                  rects.push({ x: box.left, y: box.top, width: box.width, height: box.height });
                }
              }
              var alreadyMasked = false;
              for (var k = 0; k < savedMasks.length; k++) {
                if (savedMasks[k].el === el) { alreadyMasked = true; break; }
              }
              if (alreadyMasked) continue;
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
            maskedState = {
              scrollX: window.scrollX,
              scrollY: window.scrollY,
              innerWidth: window.innerWidth,
              innerHeight: window.innerHeight,
              boxes: targetBoxes
            };
            if (isTopFrame) rememberLayout();
            return {
              ok: true,
              viewport_width: window.innerWidth,
              viewport_height: window.innerHeight,
              rects: rects,
              unresolved_target_count: unresolved
            };
          } else {
            var newUnmasked = 0;
            var layoutChanged = !maskedState ||
              maskedState.scrollX !== window.scrollX ||
              maskedState.scrollY !== window.scrollY ||
              maskedState.innerWidth !== window.innerWidth ||
              maskedState.innerHeight !== window.innerHeight;
            try {
              var currentTargets = collectMaskTargets(document);
              for (var c = 0; c < currentTargets.length; c++) {
                var curEl = currentTargets[c];
                var prevBox = maskedState && maskedState.boxes.get(curEl);
                if (!prevBox) {
                  newUnmasked++;
                  layoutChanged = true;
                  continue;
                }
                var nowBox = viewportBox(curEl);
                if (!nowBox ||
                    Math.abs(nowBox.left - prevBox.left) > 1 ||
                    Math.abs(nowBox.top - prevBox.top) > 1 ||
                    Math.abs(nowBox.width - prevBox.width) > 1 ||
                    Math.abs(nowBox.height - prevBox.height) > 1) {
                  layoutChanged = true;
                }
              }
            } catch (_) {
              newUnmasked = 1;
              layoutChanged = true;
            }
            for (var j = 0; j < savedMasks.length; j++) {
              var item = savedMasks[j];
              item.el.style.setProperty('filter', item.filter[0], item.filter[1]);
              item.el.style.setProperty('color', item.color[0], item.color[1]);
              item.el.style.setProperty('-webkit-text-fill-color', item.fill[0], item.fill[1]);
              item.el.style.setProperty('text-shadow', item.shadow[0], item.shadow[1]);
            }
            savedMasks = [];
            maskedState = null;
            if (capture) capture.observer.takeRecords(); // Ignore our own mask restoration.
            return { ok: true, new_unmasked_targets: newUnmasked, layout_or_masks_changed: layoutChanged };
          }
        },
        isSensitive: function(el) {
          return el.ownerDocument !== bridgeDocument || isSensitive(el);
        },
        // Drops stale refs, snapshot diff baselines, and click_at layout state after an auth
        // handoff resumes. Never clears taint, filledRefs, or agentValues.
        resetAgentState: function() {
          refs.clear();
          nodeRefs = new WeakMap();
          baselines.clear();
          forgetLayout();
          return { ok: true };
        },
        snapshot: snapshot,
        probe: probe,
        // For the inspector's overlay only: scrolls the target into view (as click/type would)
        // and reports its box and label. Never reads a field's value or an editor's text, and
        // leaves the page alone for a type that `type` would refuse.
        peek: function(ref, kind) {
          var el = resolveRef(ref);
          if (!el) return { ok: false };
          var tag = (el.tagName || '').toLowerCase();
          var role = el.getAttribute('role') || '';
          if (kind === 'type'
              && ((tag !== 'input' && tag !== 'textarea' && !el.isContentEditable) || isSensitive(el))) {
            return { ok: false };
          }
          var editable = el.isContentEditable || /^(textbox|searchbox|combobox)$/i.test(role);
          try {
            el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
          } catch (_) {
            el.scrollIntoView({ block: 'center', inline: 'center' });
          }
          if (kind === 'handoff') {
            // A short native animation follows the target through layout changes without
            // polling the page during handoff or replacing its own focus styles.
            el.animate([{outline: '3px solid orange', outlineOffset: '4px'},
                        {outline: '3px solid orange', outlineOffset: '4px', offset: 0.85},
                        {outline: '3px solid transparent', outlineOffset: '4px'}], 6000);
            return { ok: true };
          }
          var r = viewportBox(el);
          if (!r) return { ok: false };
          return {
            ok: true,
            x: r.left,
            y: r.top,
            width: r.width,
            height: r.height,
            label: labelFor(el, editable),
            tag: tag,
            role: role
          };
        },
        upload: function(ref) {
          var el = resolveRef(ref);
          if (!(el instanceof HTMLInputElement) || el.type !== 'file' || !el.isConnected ||
              disabled(el) || el.webkitdirectory) return failure('Choose an enabled file input on this page.');
          el.click();
          return {ok:true};
        },
        click: function(ref) {
          var el = resolveRef(ref);
          if (!el) return { ok: false, error: 'Unknown ref ' + ref + '. Run browser_snapshot first.' };
          if (!isVisible(el)) return failure(staleRef);
          return activate(el);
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
          var result = enterText(el, String(text));
          if (!result.ok) return result;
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
      // Internals for PCodeBrowserAgentReach.extensionJS (native input and frame routing), which
      // runs next in this same private world. Never reachable from the page.
      Object.defineProperty(window.__pcodeBrowser, 'kit', { value: {
        document: bridgeDocument, token: frameToken, isTopFrame: isTopFrame,
        resolveRef: resolveRef, isVisible: isVisible, isSensitive: isSensitive, disabled: disabled,
        protectedTarget: protectedTarget, center: center, viewportBox: viewportBox, frameBox: frameBox,
        shadowOf: shadowOf, editableValue: editableValue, agentValues: agentValues,
        relativeFramePath: relativeFramePath, failure: failure, success: success, redact: redact,
        staleRef: staleRef, privateField: privateField,
        setNativeAgentEdit: function(el) { nativeAgentEdit = el || null; }
      } });
      // Subframes answer agent actions too: Swift routes a frame-qualified ref (`@f3:e2`) to the
      // registered WKFrameInfo, so only Swift (never the page or another frame) can call them.
      if (!isTopFrame) {
        // Register this document with Swift. The handler exists only in this content world, so a
        // page can't post to it; Swift takes the frame and its origin from WebKit, not from here.
        // Only http(s) documents: about:blank and srcdoc children inherit their parent's origin,
        // and a page creating many of them could otherwise push a real login frame out.
        var isWebDocument = location.protocol === 'http:' || location.protocol === 'https:';
        if (!isWebDocument) return;
        try {
          window.webkit.messageHandlers.pcodeFrame.postMessage({ token: frameToken });
        } catch (_) {}
        // Swift forgets every frame when the main frame commits, including on a back/forward
        // cache restore, where this script doesn't run again. Register once more then.
        window.addEventListener('pageshow', function(e) {
          // The window can outlive this document (initial about:blank reuse); only it re-registers.
          if (!e.persisted || document !== bridgeDocument) return;
          try {
            window.webkit.messageHandlers.pcodeFrame.postMessage({ token: frameToken });
          } catch (_) {}
        });
      }
    })();
    """#
}
