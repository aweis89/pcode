import AppKit
import Combine
import GhosttyKit
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

/// A presentation: selection, navigation and layout belong here, not on the
/// application resources shared with the other windows.
final class PCodeWorkspace: ObservableObject {
    let resources: Resources
    private var resourceSubscription: AnyCancellable?
    private var spacesSubscription: AnyCancellable?
    private let sharedOwner: PCodeWorkspace?
    var serviceOwner: PCodeWorkspace { sharedOwner ?? self }
    /// Do not use the key window to find a background session's host. The
    /// service owner may be detached while other presentations are visible.
    var presentations: [PCodeWorkspace] {
        let visible = resources.activePresentations()
        return visible.isEmpty && window == nil ? [self] : visible
    }
    @Published var presentedSpaceID: UUID?
    var previousSpaceID: UUID?
    var restoringSpace = false
    var waitingForSceneRestore = false

    private(set) var panes: [PCodeSessionPane] {
        get { resources.panes }
        set {
            let oldValue = resources.panes
            resources.panes = newValue
            MainActor.assumeIsolated {
                guard browserRegistry.started else { return }
                for pane in oldValue where !panes.contains(where: { $0 === pane }) {
                    let owner = presentation(for: pane)
                    let project = projectPath(for: pane)
                    let home = owner.includesProject(project) ? owner.activeSpaceID
                        : browserRegistry.spaces.first { $0.includesProject(project) }?.id ?? activeSpaceID
                    let destination = browserRegistry.globalStore(for: home)
                    pane.browserStore.retireTabs(to: destination, activate: owner.browserFocusStore === pane.browserStore)
                    for workspace in presentations where workspace.browserFocusStore === pane.browserStore {
                        workspace.browserFocusStore = nil
                    }
                }
                browserRegistry.sync(workspace: self)
            }
            for workspace in presentations { workspace.projectGroupsCache.observe(panes: panes) }
            paneTitles.observe(panes: panes)
            syncDetachedHostStatuses()
            publishHistory()
        }
    }
    /// Sessions listed as open with no pcode running for them: not yet shown
    /// since launch (lazy restore) or hibernated while idle in the background.
    /// Selecting one starts it in a pane (`wake`).
    private(set) var dormant: [PCodeSessionInfo] {
        get { resources.dormant }
        set {
            resources.dormant = newValue
            syncDetachedHostStatuses()
            publishHistory()
        }
    }
    /// Sessions open here, live or dormant.
    var openSessionIDs: Set<String> {
        Set(panes.compactMap(\.sessionID)).union(dormant.map(\.id))
    }
    @Published var selected: UUID? {
        didSet {
            if selected != oldValue {
                pendingSplit = nil
                hideDrawerForTerminalSpace()
                if selected == alongsideID || selected == nil { alongsideID = nil }
            }
        }
    }
    @Published var alongsideID: UUID?
    private var pendingSplit: String?
    var alongsidePane: PCodeSessionPane? {
        guard let alongsideID, alongsideID != selected else { return nil }
        return panes.first { $0.id == alongsideID }
    }

    func dismissAlongside() {
        alongsideID = nil
        selectedPane?.focusInput()
    }

    /// Only the main pane hosts the overview. Promote an interactive secondary pane
    /// through normal selection, but never switch sessions for a background request.
    @MainActor
    func prepareForAgentOverview(_ pane: PCodeSessionPane) {
        if Self.shouldPromoteForAgentOverview(
            pane.id, selected: selected, alongside: alongsideID, peeked: peek.target?.paneID
        ), panes.contains(where: { $0 === pane }) {
            select(pane)
        }
        if selectedPane === pane { dismissDockedConductorIfNeeded() }
    }

    static func shouldPromoteForAgentOverview(
        _ target: UUID, selected: UUID?, alongside: UUID?, peeked: UUID?
    ) -> Bool {
        target != selected && (target == alongside || target == peeked)
    }

    let spaceSwipe = PCodeSpaceSwipeProgress()
    @Published var spaceLayout = PCodeSpaceLayout() {
        didSet {
            if spaceLayout.focused != .sessions { peekPromotion = nil }
            hideDrawerForTerminalSpace()
            if oldValue.fractionKey != spaceLayout.fractionKey, spaceLayout.right != nil {
                spaceFraction = UserDefaults.standard.object(forKey: spaceLayout.fractionKey) as? Double ?? 0.5
            }
            if linkLayoutReturn?.holds(for: spaceLayout) == false { linkLayoutReturn = nil }
            if oldValue.visible.contains(.browser) != spaceLayout.visible.contains(.browser) {
                if !spaceLayout.visible.contains(.browser), !isGlobalBrowserPoppedOut {
                    MainActor.assumeIsolated { clearGlobalBrowserSplit() }
                }
                notifyGlobalBrowserVisibilityChanged()
            }
        }
    }
    @Published var spaceFraction: CGFloat = 0.5 {
        didSet {
            UserDefaults.standard.set(Double(spaceFraction), forKey: spaceLayout.fractionKey)
            // Resizing makes a link-made split the person's own.
            if spaceFraction != oldValue { linkLayoutReturn = nil }
        }
    }
    /// A split a clicked link made, undone once its tabs are closed (`openSessionLink`).
    var linkLayoutReturn: PCodeLinkLayoutReturn? {
        didSet {
            guard (linkLayoutReturn == nil) != (linkLayoutReturnWatch == nil) else { return }
            linkLayoutReturnWatch = linkLayoutReturn == nil ? nil : MainActor.assumeIsolated {
                browserRegistry.$entries.dropFirst().sink { [weak self] _ in
                    // `@Published` fires before the change lands.
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self else { return }
                            self.restoreLinkLayoutIfDone(liveTabIDs: Set(self.browserRegistry.entries.map(\.id)))
                        }
                    }
                }
            }
        }
    }
    private var linkLayoutReturnWatch: AnyCancellable?
    // Commands target the focused space; mounting uses the visible pair.
    var showingGlobalBrowser: Bool { spaceLayout.focused == .browser }
    @Published var pinnedTerminalID: UUID? {
        didSet { hideDrawerForTerminalSpace() }
    }
    var terminalPane: PCodeSessionPane? {
        guard let pane = panes.first(where: { $0.id == pinnedTerminalID }) ?? selectedPane,
              includesProject(projectPath(for: pane)), otherOwner(of: pane) == nil else { return nil }
        return pane
    }

    // A Ghostty NSView can have only one parent. Move it, never mirror it.
    private func hideDrawerForTerminalSpace() {
        if spaceLayout.visible.contains(.terminal), let pane = terminalPane, pane.shellVisible {
            pane.shellVisible = false
        }
    }

    var showingBoard: Bool { spaceLayout.focused == .board }
    /// Shared by the title bar, browser sidebar and page overlay. Publish only threshold crossings.
    @Published var browserToolbarFitsAddress = true

    var browserOwnsSidebar: Bool {
        spaceLayout.visible.contains(.browser) && !spaceLayout.visible.contains(.sessions)
    }
    /// When true, `globalBrowserStore` is hosted in its own detached macOS window.
    @Published var isGlobalBrowserPoppedOut = false {
        didSet {
            if oldValue != isGlobalBrowserPoppedOut {
                notifyGlobalBrowserVisibilityChanged()
            }
        }
    }
    /// Rotate the owner on unmount, even when SwiftUI coalesces Browser → Browser switches.
    @MainActor lazy var globalBrowserSplit = PCodeBrowserSplit()
    /// Active tabs and stores mounted in the global Browser's split view (empty when unsplit).
    @Published private(set) var globalBrowserSplitState = PCodeGlobalBrowserSplitState() {
        didSet {
            if oldValue != globalBrowserSplitState {
                notifyGlobalBrowserVisibilityChanged()
            }
        }
    }
    var globalBrowserSplitTabIDs: Set<UUID> { globalBrowserSplitState.tabIDs }
    var globalBrowserSplitStoreIDs: Set<UUID> { globalBrowserSplitState.storeIDs }
    @MainActor var browserRegistry: PCodeBrowserRegistry { resources.browserRegistry }
    @Published var browserFocusStore: PCodeInspectorBrowserStore? {
        didSet {
            if oldValue !== browserFocusStore {
                notifyGlobalBrowserVisibilityChanged()
            }
        }
    }

    /// True when `globalBrowserStore` is currently mounted in the Browser space or popped-out Browser window.
    var isGlobalBrowserVisible: Bool {
        guard spaceLayout.visible.contains(.browser) || isGlobalBrowserPoppedOut else { return false }
        if browserFocusStore == nil { return true }
        return MainActor.assumeIsolated {
            let store = globalBrowserStore
            return browserFocusStore === store || globalBrowserSplitStoreIDs.contains(store.storeID)
        }
    }

    private func notifyGlobalBrowserVisibilityChanged() {
        MainActor.assumeIsolated {
            // Activation publishes the final focus and split together at the end.
            guard browserRegistry.started, !restoringSpace else { return }
            browserRegistry.globalBrowserVisibilityDidChange()
        }
    }

    var browserCurrentProjectPath: String? {
        selectedPane.map { projectPath(for: $0) }
    }
    /// The Browser's ⌘T palette (⌃⌘G starts it in tab mode), and which window shows it.
    @Published var browserPalette: PCodeBrowserPaletteRequest?
    /// The app-wide ⌘K palette, while it is up.
    @Published var commandPalette: PCodeCommandPaletteRequest?
    /// The palette's choice, run once its sheet has finished closing.
    var pendingCommandPaletteAction: PCodeCommandPalette.Action?
    /// The projectless browser assistant (`BrowserAssistantPanel`); its process starts on first use.
    @MainActor private lazy var sharedBrowserAssistant = PCodeBrowserAssistant(source: .init(
        stores: { [weak self] in self?.assistantBrowserStores ?? [] },
        currentTabID: { [weak self] in self?.presentations.first?.displayedBrowserStore.activeTab.id }
    ))
    @MainActor var browserAssistant: PCodeBrowserAssistant { serviceOwner.sharedBrowserAssistant }
    private var globalBrowserWindowController: PCodeGlobalBrowserWindowController?
    /// File > New Browser Window windows, each with its own tabs (`PCodeBrowserWindows.swift`).
    @MainActor var browserWindowControllers: [PCodeBrowserWindowController] = []
    var browserWindowTerminateObserver: NSObjectProtocol?
    /// Persistent global Conductor pane (kept outside `panes` so it never lists in the sidebar).
    /// Even a hidden docked card stays mounted. Only its presenter may expose
    /// the pane to SwiftUI. The conversation itself survives a window close.
    private(set) var conductorPane: PCodeSessionPane? {
        get { resources.conductorPresenter === self ? resources.conductorPane : nil }
        set {
            resources.conductorPane = newValue
            syncKeepAwake()
        }
    }
    private var conductorHost: PCodeWorkspace { resources.conductorPresenter ?? serviceOwner }

    @MainActor
    private func claimConductor() {
        guard resources.conductorPresenter !== self else { return }
        resources.conductorPresenter?.releaseConductor()
        resources.conductorPresenter = self
        resources.objectWillChange.send()
    }

    @MainActor
    func releaseConductor() {
        guard resources.conductorPresenter === self else { return }
        dismissConductor(recordHistory: false)
        if let controller = conductorWindowController {
            conductorWindowController = nil
            controller.closeProgrammatically()
        }
        isConductorPoppedOut = false
        resources.conductorPresenter = nil
        objectWillChange.send()
    }
    /// When true (and not popped out), shows the Conductor side card in `detailPane`.
    @Published var showingConductor = false
    /// When true, Conductor is hosted in its own detached macOS window.
    @Published var isConductorPoppedOut = false
    /// Width fraction of the docked Conductor side card (persisted across drags/launches).
    @Published var conductorWidthFraction: CGFloat = PCodeConductorLayout.loadFraction()
    /// Passthrough view tracking the docked Conductor card's bounds for Full Keyboard Access focus checks.
    weak var conductorCardBoundsView: NSView?
    /// Temporarily suppresses `select(_:)` auto-focus when a Conductor RPC switches sessions in split mode.
    private var suppressNextSelectFocus = false
    /// Active scope for Conductor queries (`All projects` vs `Current project`).
    @Published var conductorScope: PCodeConductorScope = PCodeConductor.loadScope()
    /// Explicitly chosen project path in Conductor's project dropdown (scoped to `conductorProfileID`).
    @Published var conductorSelectedProjectPath: String?
    /// Project whose activity disclosure is open in the docked or popped-out Conductor.
    @Published var expandedCoordinationPath: String?
    /// Account profile ID used by Conductor (defaults to Default profile).
    var conductorProfileID: UUID {
        get { resources.conductorProfileID }
        set { resources.conductorProfileID = newValue }
    }
    private var conductorWindowController: PCodeConductorWindowController?
    private weak var conductorPreviousResponder: NSResponder?
    /// Shared discovery and recent page of `allHistory`, newest first: every starred,
    /// unseen, open, and hosted session, plus each project's newest `recentLimit`
    /// others (`remainingRecentCounts` counts the rest).
    private(set) var history: [PCodeSessionInfo] {
        get { resources.history }
        set { resources.history = newValue }
    }
    /// Per project, how many recent sessions `history` leaves out.
    private(set) var remainingRecentCounts: [String: Int] {
        get { resources.remainingRecentCounts }
        set { resources.remainingRecentCounts = newValue }
    }
    var allHistoryChanged: PassthroughSubject<Void, Never> { resources.allHistoryChanged }
    /// Every saved session with a turn (or a live host), newest first. Not
    /// published: the sidebar redraws from its slice, `history`.
    private(set) var allHistory: [PCodeSessionInfo] {
        get { resources.allHistory }
        set {
            resources.allHistory = newValue
            resources.stableSessionOrder.invalidateHistory()
            historyByID = Dictionary(allHistory.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            resources.activeDiskGeneration &+= 1
            allHistoryChanged.send()
        }
    }
    /// Archived sessions (`archived_at` in `session.json`), newest first: the
    /// Archived Sessions sheet lists them; nothing else in the app does.
    private(set) var archivedHistory: [PCodeSessionInfo] {
        get { resources.archivedHistory }
        set { resources.archivedHistory = newValue }
    }
    /// Whether the Archived Sessions sheet is up.
    @Published var showingArchivedSessions = false
    /// Live background hosts not currently open in a pane, published only when the detached subset changes.
    private(set) var detachedHostStatuses: [String: PCodeHostStatus] {
        get { resources.detachedHostStatuses }
        set {
            let oldValue = resources.detachedHostStatuses
            resources.detachedHostStatuses = newValue
            if Set(detachedHostStatuses.keys) != Set(oldValue.keys) { publishHistory() }
        }
    }
    private var allHostStatuses: [String: PCodeHostStatus] {
        get { resources.allHostStatuses }
        set {
            resources.allHostStatuses = newValue
            for workspace in presentations { workspace.projectGroupsCache.invalidate() }
        }
    }
    private var historyByID: [String: PCodeSessionInfo] {
        get { resources.historyByID }
        set {
            resources.historyByID = newValue
            for workspace in presentations { workspace.projectGroupsCache.invalidate() }
        }
    }
    /// `projectGroups`' last build (see `PCodeProjectGroupsCache` for what clears it).
    let projectGroupsCache = PCodeProjectGroupsCache()

    /// The saved session with this exact ID, if the history list has it.
    func savedSessionInfo(_ id: String) -> PCodeSessionInfo? { historyByID[id] }
    private var hostWatcherSubscription: AnyCancellable?
    var taskWatcher: PCodeTaskWatcher { resources.taskWatcher }
    private var taskWatcherSubscription: AnyCancellable?
    private var trackedWorkWatcher: PCodeTrackedWorkWatcher { resources.trackedWorkWatcher }
    private var trackedWorkSubscription: AnyCancellable?
    var trackedWorkIndex: PCodeTrackedWorkIndex { resources.trackedWorkIndex }

    func trackedWork(for sessionID: String) -> [PCodeTrackedWorkItem] {
        trackedWorkIndex.bySession[sessionID] ?? []
    }

    var notificationWatcher: PCodeNotificationWatcher { resources.notificationWatcher }
    private(set) var trafficCues: [String: PCodeSessionTraffic.Cue] {
        get { resources.trafficCues }
        set { resources.trafficCues = newValue }
    }
    /// Active `notify_user` attention flags persisted per session (`attention.json`).
    private(set) var sessionAttention: [String: PCodeSessionAttention] {
        get { resources.sessionAttention }
        set {
            let oldValue = resources.sessionAttention
            resources.sessionAttention = newValue
            // Covers dismiss/reply, a new turn, and removals discovered by history reload.
            for (id, old) in oldValue where newValue[id]?.id != old.id {
                MainActor.assumeIsolated { notificationWatcher.resolve(sessionID: id, id: old.id) }
            }
        }
    }
    private(set) var tasksByProject: [String: [PCodeTask]] {
        get { resources.tasksByProject }
        set { resources.tasksByProject = newValue }
    }
    var scheduleWatcher: PCodeScheduleWatcher { resources.scheduleWatcher }
    private var scheduleWatcherSubscription: AnyCancellable?
    /// Scheduled prompts per project folder, as `pcode schedules` last wrote them.
    private(set) var schedulesByProject: [String: [PCodeSchedule]] {
        get { resources.schedulesByProject }
        set { resources.schedulesByProject = newValue }
    }
    @Published var editingSchedule: PCodeScheduleEditTarget?
    @Published var collapsedScheduleFolders: Set<String> = []
    /// Tests build workspaces over the real state directories: they must never fire a schedule.
    private static let firesSchedules = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
    private lazy var scheduleTicker = PCodeScheduleTicker { project, done in
        DispatchQueue.global(qos: .utility).async {
            let dir = FileManager.default.fileExists(atPath: project) ? project : NSHomeDirectory()
            _ = PCodeNativeCommands.runPcode(["schedules", "run-due", "-C", project], directory: dir, timeout: 60)
            DispatchQueue.main.async(execute: done)
        }
    }
    @Published var boardProjectPath: String?
    @Published var boardSearch = ""
    var workMonitor: PCodeWorkMonitor { resources.workMonitor }
    var reviewItems: [String: PCodeReviewItem] {
        get { resources.reviewItems }
        set {
            resources.reviewItems = newValue
            let actionable = Set(newValue.compactMap { $0.value.snapshot.status.needsAction ? $0.key : nil })
            if actionable != resources.actionableReviewIDs {
                resources.actionableReviewIDs = actionable
                publishHistory()
            } else {
                for workspace in presentations {
                    if let id = workspace.selectedPane?.sessionID, actionable.contains(id) {
                        workspace.captureSelectedPosition()
                    }
                }
            }
        }
    }
    @Published var reviewTarget: PCodeReviewTarget?
    @Published var inProgressTarget: PCodeInProgressTarget?
    @Published var showingQuickAddTask = false
    @Published var quickAddProjectPath: String?
    @Published var editingTask: PCodeTaskEditTarget?
    /// Unsent text in a backlog task's start box (Peek or popup), by task ID. Not published:
    /// each box reads it once when it appears.
    var taskStartDrafts: [String: String] {
        get { resources.taskStartDrafts }
        set { resources.taskStartDrafts = newValue }
    }
    @Published var expandedBacklogFolders: Set<String> = []

    let ghostty: Ghostty.App
    let peek = PCodePeekController()
    /// Dedicated publisher for `peek.target` so sidebar rows can outline the peeked item
    /// without firing `PCodeWorkspace.objectWillChange`.
    let peekTargetMirror: PCodePeekTargetMirror
    /// The sidebar row a click chose, highlighted ahead of its session being shown.
    let pendingSelection = PCodePendingSelection()
    /// Pane title changes, for the sidebar's short-id map (`PCodeSidebarTitleDetail`).
    var paneTitles: PCodePaneTitleSignal { resources.paneTitles }
    /// Transient handoff when a peeked session is clicked/opened into the active scrollback.
    @Published private(set) var peekPromotion: PCodePeekPromotion?
    var usageStore: PCodeUsageStore { resources.usageStore }

    func clearPeekPromotion(token: UUID) {
        if peekPromotion?.token == token {
            peekPromotion = nil
        }
    }
    let sessionSearch = PCodeSessionSearchModel()
    /// The sidebar shows session search instead of the project list.
    @Published private(set) var sessionSearchActive = false
    private weak var preSearchResponder: NSView?
    private var preSearchSpace: PCodeSurface?
    @Published var usagePopoverShown = false

    func toggleUsagePopover() {
        usagePopoverShown.toggle()
    }

    func showUsagePopover() {
        usagePopoverShown = true
    }
    /// Whether the workspace window is on screen; set by its controller.
    var windowVisible: () -> Bool = { false }
    /// The same, for SwiftUI views (`pcodeWindowOnScreen`); kept current by `syncOcclusion`.
    let windowVisibility = PCodeWindowVisibility()
    /// The workspace window, for confirmation sheets; set by its controller.
    weak var window: NSWindow?
    private var observers: [NSObjectProtocol] = []
    private var typographySizeSubscription: AnyCancellable?
    private var ghosttyOverrideSubscription: AnyCancellable?
    private var lastTypographySize: Double = PCodeTypography.shared.size
    private static let openKey = "PCodeWorkspaceOpenSessions"
    private static let openTouchedKey = "PCodeWorkspaceOpenTouched"
    /// A one-time copy of the open list from before open sessions expired (`sweepExpiredOpen`).
    private static let openBackupKey = "PCodeWorkspaceOpenSessions.backupPreExpiry"
    private static let selectedKey = "PCodeWorkspaceSelectedSession"
    private static let unseenKey = "PCodeWorkspaceUnseenSessions"
    private static let lastSeenKey = "PCodeWorkspaceLastSeenPositions"
    private static let lastSeenTurnsKey = "PCodeWorkspaceLastSeenTurns"
    private static let lastSeenTurnsSeededKey = "PCodeWorkspaceLastSeenTurnsSeeded"
    private static let stoppedUnseenAbsorbedKey = "PCodeWorkspaceStoppedUnseenAbsorbed"
    private static let hostUnseenDismissedKey = "PCodeWorkspaceHostUnseenDismissed"
    private static let acknowledgedFailuresKey = "PCodeWorkspaceAcknowledgedFailures"
    private static let failuresSeededKey = "PCodeWorkspaceFailuresSeeded"
    private static let archivedFailuresSeededKey = "PCodeWorkspaceArchivedFailuresSeeded"

    /// Sessions whose latest response hasn't been looked at in this app.
    private(set) var unseenIDs: Set<String> {
        get { resources.unseenIDs }
        set {
            let oldValue = resources.unseenIDs
            resources.unseenIDs = newValue
            if unseenIDs != oldValue {
                for id in oldValue.subtracting(unseenIDs) {
                    resolveAlerts(sessionID: id, kinds: ["failed", "completed"])
                }
                UserDefaults.standard.set(Array(unseenIDs), forKey: Self.unseenKey)
                publishHistory()
            }
        }
    }

    /// Sessions whose `session.json` says `"running"` without a live host, where `.lock`
    /// is still held (e.g. a plain CLI `pcode` session mid-turn). Probed off-main in `reloadHistory`.
    private(set) var lockedRunningIDs: Set<String> {
        get { resources.lockedRunningIDs }
        set {
            resources.lockedRunningIDs = newValue
            resources.activeDiskGeneration &+= 1
        }
    }

    /// Failures explicitly cleared by the user (or seeded on first migration), keyed by
    /// session ID -> `PCodeSidebarStatus.failureToken(turns:status:)`.
    private(set) var acknowledgedFailures: [String: String] {
        get { resources.acknowledgedFailures }
        set {
            let oldValue = resources.acknowledgedFailures
            resources.acknowledgedFailures = newValue
            if acknowledgedFailures != oldValue {
                resources.activeDiskGeneration &+= 1
                UserDefaults.standard.set(acknowledgedFailures, forKey: Self.acknowledgedFailuresKey)
                publishHistory()
            }
        }
    }







    /// The sidebar lists only unread sessions, flat. Not kept across launches.
    @Published var unreadFilterOn = false {
        didSet { if unreadFilterOn != oldValue { unreadFilterSticky = nil } }
    }
    /// The row opened from the filtered list, kept there until another is selected.
    @Published private(set) var unreadFilterSticky: String?
    /// How the sidebar groups sessions: status sections (default), project folders, or none.
    @Published var sidebarGroupMode: PCodeSidebarGroupMode = {
        if let raw = UserDefaults.standard.string(forKey: PCodeWorkspace.sidebarGroupModeKey),
           let parsed = PCodeSidebarGroupMode(rawValue: raw) {
            return parsed
        }
        return .status
    }() {
        didSet {
            if sidebarGroupMode != oldValue {
                UserDefaults.standard.set(sidebarGroupMode.rawValue, forKey: Self.sidebarGroupModeKey)
                statusGroupSticky = selectedPane.flatMap { statusPosition(for: $0) }
                publishHistory()
            }
        }
    }
    /// Whether rows sit in status sections (Inbox, Running, ...), where the selected row is
    /// pinned in place so reading it does not move it.
    var showsStatusSections: Bool {
        sidebarGroupMode == .status || (sidebarGroupMode == .project && sidebarSortMode == .byStatus)
    }
    @Published var sidebarSortMode = PCodeSidebarSortMode.preference(
        UserDefaults.standard.string(forKey: PCodeWorkspace.sidebarSortModeKey)
    ) {
        didSet {
            if sidebarSortMode != oldValue {
                UserDefaults.standard.set(sidebarSortMode.rawValue, forKey: Self.sidebarSortModeKey)
                if sidebarGroupMode == .project {
                    statusGroupSticky = selectedPane.flatMap { statusPosition(for: $0) }
                    publishHistory()
                }
            }
        }
    }
    /// Preserve the selected queue position without changing live status or read state.
    @Published private(set) var statusGroupSticky: PCodeSidebarStickyRow?
    /// Bumped when Next/Previous Unread finds nothing, so the sidebar menu can nudge.
    @Published private(set) var nothingUnreadSignal = 0
    /// Since when the selected pane has been continuously viewed, for the read dwell.
    private var viewedSince: Date?
    private var dwellWork: DispatchWorkItem?
    private var badgeSubscription: AnyCancellable?
    private var profileConfigSubscription: AnyCancellable?
    private var pictureInPictureReturnSubscription: AnyCancellable?

    init(ghostty: Ghostty.App, sharing owner: PCodeWorkspace? = nil) {
        sharedOwner = owner?.serviceOwner
        resources = owner?.resources ?? Resources()
        self.ghostty = ghostty
        self.peekTargetMirror = PCodePeekTargetMirror(peek: peek)
        resourceSubscription = resources.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        projectGroupsCache.observe(objectWillChange)
        projectGroupsCache.observe(panes: panes)
        MainActor.assumeIsolated {
            spacesSubscription = browserRegistry.$state.dropFirst().sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            projectGroupsCache.observe(PCodeProfileStore.shared.$config)
            profileConfigSubscription = PCodeProfileStore.shared.$config
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.projectGroupsCache.invalidate()
                    if let self, !self.activeSpace.projectScope.profileIDs.isEmpty { self.reconcileSpaceMembership() }
                    self?.objectWillChange.send()
                }
        }
        PCodeStartupTrace.mark("workspace init")
        sidebar.host = self
        PCodeWorkspaceMode.warmLoginShellCache()
        peek.onTargetChange = { [weak self] in
            guard let self else { return }
            // A peeked pane was on screen too (stamped as the peek starts and ends).
            if let previous = self.lastPeekedPaneID, let pane = self.panes.first(where: { $0.id == previous }) {
                pane.lastShownAt = Date()
            }
            self.lastPeekedPaneID = self.peek.target?.paneID
            if let id = self.lastPeekedPaneID, let pane = self.panes.first(where: { $0.id == id }) {
                pane.lastShownAt = Date()
            }
            self.syncOcclusion()
            if !self.peek.isShowing {
                self.sidebar.scheduleHideIfPointerOutside()
                // Put a peeked pane back at the size it will have when shown.
                self.schedulePresize()
            }
        }
        peek.windowProvider = { [weak self] in self?.window }
        peek.canOpenOnHover = { [weak self] in
            guard let self else { return false }
            return self.sidebar.menuTrackingDepth == 0 && !self.isConductorSplitOverlay
        }
        peek.handleEscape = { [weak self] in
            guard let self else { return .dismissPeek }
            if let win = self.window,
               let input = win.firstResponder as? NSTextInputClient,
               input.hasMarkedText() {
                return .passThrough
            }
            if let paneID = self.peek.target?.paneID,
               let pane = self.panes.first(where: { $0.id == paneID }),
               let composer = pane.composer {
                if composer.completion.isOpen {
                    composer.completion.close()
                    return .consumed
                }
                if composer.modelPopover != nil {
                    composer.dismissModelPopover()
                    return .consumed
                }
                if composer.filePicker != nil {
                    composer.dismissFilePicker()
                    return .consumed
                }
                if composer.transcript.dismissFindBar() {
                    return .consumed
                }
                if composer.btwCompletion.isOpen {
                    composer.btwCompletion.dismiss()
                    return .consumed
                }
                if composer.btwPopoverOpen {
                    return .passThrough
                }
                if composer.btwDrawer.isOpen {
                    composer.closeBtw()
                    return .consumed
                }
                if composer.uiPopoverOpenCount > 0 {
                    return .passThrough
                }
            }
            if let win = self.window,
               let children = win.childWindows,
               children.contains(where: { $0.isVisible && ($0.className.contains("Popover") || $0 is PCodeFloatingPanel) }) {
                return .passThrough
            }
            return .dismissPeek
        }
        peek.onRestoreFocus = { [weak self] in
            guard let self, !self.showingDirectoryPicker,
                  self.window?.isKeyWindow == true
            else { return }
            // A Peek opened from session search hands the keyboard back to its field.
            if self.sessionSearchActive { return MainActor.assumeIsolated { self.sessionSearch.focus() } }
            guard let pane = self.selectedPane else { return }
            DispatchQueue.main.async { pane.focusInput() }
        }
        let center = NotificationCenter.default
        // Ensure menu tracking observers are installed before the first sidebar hover/menu click.
        _ = PCodeMenuTracking.shared
        observers.append(center.addObserver(
            forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.sidebar.menuDidBeginTracking()
        })
        observers.append(center.addObserver(
            forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.sidebar.menuDidEndTracking()
        })
        observers.append(center.addObserver(
            forName: NSWindow.didEndSheetNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self, let sheetWindow = note.object as? NSWindow,
                  sheetWindow === self.window else { return }
            self.sidebar.scheduleHideIfPointerOutside()
        })
    }

    /// The application host starts these once, never when constructing a presentation.
    func startApplicationServices() {
        guard sharedOwner == nil, reconcileTimer == nil else { return }
        typographySizeSubscription = PCodeTypography.shared.$size
            .map(PCodeTypography.clampSize)
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] newSize in
                guard let self else { return }
                let apply = {
                    let delta = Int((newSize - self.lastTypographySize).rounded())
                    self.lastTypographySize = newSize
                    guard delta != 0 else { return }
                    self.applyFontSizeDelta(delta, reset: newSize == PCodeTypography.defaultSize)
                }
                if Thread.isMainThread {
                    apply()
                } else {
                    DispatchQueue.main.async(execute: apply)
                }
            }
        ghosttyOverrideSubscription = PCodeTypography.shared.ghosttyOverridePublisher
            .sink { [weak self] _ in
                self?.ghostty.reloadConfig()
            }
        // Anything the sidebar redraws for can change the unread count.
        badgeSubscription = objectWillChange
            .debounce(for: .milliseconds(120), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateDockBadge() }
        pictureInPictureReturnSubscription = NotificationCenter.default
            .publisher(for: PCodeBrowserTab.pictureInPictureReturnRequest)
            .sink { [weak self] note in
                guard let tab = note.object as? PCodeBrowserTab else { return }
                MainActor.assumeIsolated { self?.returnFromPictureInPicture(tab) }
            }
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: Ghostty.Notification.ghosttyCloseSurface, object: nil, queue: .main
        ) { [weak self] note in
            guard let view = note.object as? Ghostty.SurfaceView else { return }
            let processAlive = note.userInfo?["process_alive"] as? Bool ?? false
            // Posted from inside the surface's own close callback, which is
            // still using it: free it (or ask about it) on the next turn.
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, let view else { return }
                self.surfaceClosed(view, processAlive: processAlive)
            }
        })
        observers.append(center.addObserver(
            forName: PCodeWorkspace.sessionChanged, object: nil, queue: .main
        ) { [weak self] note in
            guard let self, let view = note.object as? Ghostty.SurfaceView,
                  let pane = self.panes.first(where: { $0.surface === view }) else { return }
            self.presentation(for: pane).sessionReported(pane, sessionID: view.pcodeSession, hostID: view.pcodeHost)
        })
        observers.append(center.addObserver(
            forName: PCodeProfileStore.profileWillBeDeletedNotification,
            object: PCodeProfileStore.shared,
            queue: nil
        ) { [weak self] note in
            guard let self, let deletedID = note.userInfo?["profileID"] as? UUID else { return }
            MainActor.assumeIsolated {
                if self.conductorProfileID == deletedID {
                    self.setConductorProfile(PCodeProfile.defaultID)
                }
            }
        })
        hostWatcherSubscription = PCodeHostWatcher.shared.$statuses
            .receive(on: DispatchQueue.main)
            .sink { [weak self] statuses in
                self?.handleHostStatusesUpdate(statuses)
            }
        taskWatcherSubscription = taskWatcher.$itemsByProject
            .receive(on: DispatchQueue.main)
            .sink { [weak self] map in
                guard let self, self.tasksByProject != map else { return }
                self.tasksByProject = map
            }
        trackedWorkSubscription = trackedWorkWatcher.$itemsByProject
            .receive(on: DispatchQueue.main)
            .sink { [weak self] snapshots in
                guard let self else { return }
                self.resources.trackedWorkIndex = PCodeTrackedWorkIndex(snapshots: snapshots, previous: self.trackedWorkIndex)
            }
        scheduleWatcherSubscription = scheduleWatcher.$itemsByProject
            .receive(on: DispatchQueue.main)
            .sink { [weak self] map in
                self?.schedulesChanged(map)
            }
        if Self.firesSchedules {
            scheduleTicker.start()
            workMonitor.start(self)
        }
        notificationWatcher.onTraffic = { [weak self] event in
            MainActor.assumeIsolated {
                self?.showTraffic(event)
            }
        }
        notificationWatcher.onEvent = { [weak self] event in
            MainActor.assumeIsolated {
                self?.handleNotificationEvent(event)
            }
        }
        notificationWatcher.isForeground = { [weak self] in
            NSApp.isActive && !NSApp.isHidden && self?.presentations.contains(where: { $0.windowVisible() }) == true
        }
        notificationWatcher.isViewingSession = { [weak self] sessionID in
            self?.presentations.contains { workspace in
                guard let pane = workspace.selectedPane, pane.sessionID == sessionID else { return false }
                return workspace.isViewed(pane)
            } == true
        }
        notificationWatcher.onOpenSession = { event in
            MainActor.assumeIsolated {
                guard !event.sessionID.isEmpty, let target = PCodeWorkspaceController.navigationWorkspace() else { return }
                let pane = target.openSessionFromNotification(
                    sessionID: event.sessionID,
                    workspacePath: event.workspace,
                    event: event)
                let owner = pane.map { target.presentation(for: $0) } ?? target
                owner.window?.makeKeyAndOrderFront(nil)
            }
        }
        notificationWatcher.onPeek = { [weak self] event in
            guard let workspace = self?.presentations.first else { return }
            if let pane = workspace.panes.first(where: { $0.sessionID == event.sessionID }) {
                workspace.peek.peekFromMenu(workspace.peekTarget(for: pane))
            } else if let info = workspace.notificationInfo(sessionID: event.sessionID) {
                workspace.peek.peekFromMenu(workspace.peekTarget(for: info))
            }
        }
        notificationWatcher.sessionLabel = { [weak self] sessionID in
            self?.notificationCardLabel(sessionID: sessionID) ?? (nil, nil)
        }
        notificationWatcher.onSendReply = { [weak self] event, answer, inline in
            await self?.replyToSessionAttention(event, answer: answer, inline: inline) ?? false
        }
        MainActor.assumeIsolated { notificationWatcher.start() }
        reconcileTimer = Timer.scheduledTimer(
            withTimeInterval: Self.reconcileInterval, repeats: true
        ) { [weak self] _ in
            // Scheduled on the main run loop.
            MainActor.assumeIsolated { self?.reconcilePanes() }
        }
        // A backstop, not a deadline: let the system batch its wakeups.
        reconcileTimer?.tolerance = 1
    }

    /// pcode reported the session and host a pane holds: from its terminal
    /// (`pcode;session;...`), or from a native composer's host.
    func sessionReported(_ pane: PCodeSessionPane, sessionID: String?, hostID: String?) {
        if let sessionID, !sessionID.isEmpty, let pendingList = resources.pendingTakenTasks.removeValue(forKey: pane.id) {
            var reloaded = Set<String>()
            for pending in pendingList {
                _ = try? PCodeTaskStore.bindSession(sessionID, id: pending.taskID, projectPath: pending.project)
                if reloaded.insert(pending.project).inserted {
                    taskWatcher.reload(projectPath: pending.project)
                }
            }
        }
        let old = pane.sessionID
        pane.sessionID = sessionID
        // `/new` or `/resume` swapped sessions: the previous one's response time, label and lineage no longer apply.
        if let old, old != sessionID {
            pane.clearLastResponseDate()
            pane.openedLabel = nil
            pane.forkedFrom = nil
            pane.launchedTaskID = nil
            if sessionID == nil { pane.resetSessionStartedAt() }
        }
        pane.hostID = hostID
        if let hostID { pane.lastHostID = hostID }
        pane.noteSessionReported()
        sessionIDChanged(pane, from: old)
        syncDetachedHostStatuses()
        saveOpen()
        if pane.id == selected { saveSelected() }
        scheduleHistoryReload()
    }

    private var reconcileTimer: Timer?
    private static let reconcileInterval: TimeInterval = 5
    /// How often the reconcile tick rereads saved sessions. History otherwise
    /// reloads only on this window's own events, so sessions updated elsewhere
    /// (a terminal, another window, a worker) went missing or kept a stale age.
    private static let historyReconcileInterval: TimeInterval = 30
    /// How long a new pane's pcode gets to start before its terminal is judged.
    private static let reconcileGrace: TimeInterval = 10

    /// Close panes whose pcode has exited when their close never arrived.
    ///
    /// A pane normally closes on Ghostty's close-surface notification, and the
    /// sidebar lists every pane as open. When that notification is lost, the
    /// pane outlives its process: an empty transcript, listed as open forever
    /// and reopened on the next launch. This backstop checks each terminal
    /// directly rather than trusting the event.
    @MainActor
    func reconcilePanes(now: Date = Date()) {
        let dead = panes.filter { pane in
            // A native pane has no terminal process to judge; its composer watches the host.
            guard let surface = pane.surface else { return false }
            return now.timeIntervalSince(pane.createdAt) > Self.reconcileGrace && Self.processGone(surface)
        }
        dead.forEach(close)
        hibernateIdlePanes(now: now)
        // Nobody sees the sidebar while the window is hidden; `syncOcclusion`
        // reloads when it shows again. Keep polling while unhosted CLI locks are
        // held so Keep Awake releases promptly once they finish with the display off.
        if (presentations.contains(where: { $0.windowVisibility.onScreen }) || !lockedRunningIDs.isEmpty),
           now.timeIntervalSince(resources.lastHistoryReload) >= Self.historyReconcileInterval {
            reloadHistory()
        }
    }

    // MARK: Hibernation

    /// `defaults write <app id> PCodeHibernateMinutes -float <n>`: how long a
    /// pane may sit idle out of sight before its pcode is stopped (0: never).
    /// Short because a host and its `claude` children hold 400 MB or more, and
    /// waking one forks from the spare in about 0.1 s.
    static var hibernateMinutes: Double {
        UserDefaults.standard.object(forKey: "PCodeHibernateMinutes") as? Double ?? 5
    }

    /// `defaults write <app id> PCodeLazyRestore -bool false` starts every
    /// reopened session at launch, as before, instead of when first selected.
    static var lazyRestore: Bool {
        UserDefaults.standard.object(forKey: "PCodeLazyRestore") as? Bool ?? true
    }

    /// Whether a pane out of sight should be hibernated: nothing it shows or
    /// runs would be lost. `work` is nil when the pane can't tell. Pure, for tests.
    static func shouldHibernate(
        hiddenFor: TimeInterval,
        after: TimeInterval,
        ready: Bool,
        activity: PCodeSessionPane.Activity,
        hostState: String?,
        work: PCodePaneWork?,
        hasShell: Bool,
        turns: Int
    ) -> Bool {
        guard after > 0, hiddenFor >= after, ready, activity == .idle, !hasShell else { return false }
        // A session with no turn would be deleted by its host on the way out.
        guard turns > 0, hostState == "idle" else { return false }
        return work?.isQuiet == true
    }

    /// Stop pcode in panes left idle out of sight, keeping them listed as open.
    @MainActor
    private func hibernateIdlePanes(now: Date) {
        guard !restarting, hasRestored else { return }
        let after = Self.hibernateMinutes * 60
        let mounted = Set(presentations.flatMap { [$0.selected, $0.peek.target?.paneID, $0.alongsideID, $0.pinnedTerminalID].compactMap { $0 } })
        for pane in panes {
            if mounted.contains(pane.id) || otherOwner(of: pane) != nil {
                pane.lastShownAt = now
                noteShown(pane)
                continue
            }
            guard !pane.hibernating,
                  Self.shouldHibernate(
                    hiddenFor: now.timeIntervalSince(pane.lastShownAt),
                    after: after,
                    ready: pane.isReady,
                    activity: pane.activity,
                    hostState: pane.hostStatus?.state,
                    work: pane.work,
                    hasShell: pane.shell != nil,
                    turns: info(for: pane)?.turns ?? 0)
            else { continue }
            hibernate(pane)
        }
    }

    /// Have the host stop once this pane lets go (`release`), then let go:
    /// the pane becomes a dormant row that `wake` starts again.
    @MainActor
    private func hibernate(_ pane: PCodeSessionPane) {
        guard let sessionID = pane.sessionID, let info = info(for: pane) else { return }
        pane.hibernating = true
        let hostID = pane.hostID ?? pane.hostStatus?.hostID
        let hostPID = pane.hostStatus?.pid
        let after = Self.hibernateMinutes * 60
        PCodeHostControlRPC.release(sessionID: sessionID, hostID: hostID) { [weak self, weak pane] ok in
            guard let self, let pane else { return }
            pane.hibernating = false
            guard ok else {
                // A host too old for `release`, or unreachable: try again a full period on.
                pane.lastShownAt = Date()
                return
            }
            // Still out of sight, still quiet, and still this session: nothing
            // changed while the request was out.
            let stillIdle = !self.restarting && pane.id != self.selected && pane.id != self.peek.target?.paneID
                && pane.id != self.alongsideID && self.otherOwner(of: pane) == nil
                && Date().timeIntervalSince(pane.lastShownAt) >= after
                && pane.shell == nil && pane.work?.isQuiet == true && pane.sessionID == sessionID
            guard stillIdle, let index = self.panes.firstIndex(where: { $0 === pane }) else {
                // Shown or busy again: take the release back, so the host neither
                // stops when this pane later lets go nor keeps its worktree then.
                PCodeHostControlRPC.release(sessionID: sessionID, hostID: hostID, cancel: true) { _ in }
                return
            }
            if let hostPID { self.resources.releasing[sessionID] = hostPID }
            // Listed as dormant first, so the session is never briefly a detached host.
            self.dormant.append(info)
            self.peek.clearHover(paneID: pane.id)
            self.panes.remove(at: index)
            // As `close` lets go of a pane, but leaving its host to `release`.
            // Out of `panes` first: a terminal's close notification finds no pane.
            if let surface = pane.surface { PCode.retire(surface) }
            pane.detachAgentHandlers()
            pane.composer?.stop()
            self.saveOpen()
        }
    }

    /// Whether `view`'s command has exited: Ghostty saw it exit, or no process
    /// has its terminal as controlling terminal any more.
    @MainActor
    static func processGone(
        _ view: Ghostty.SurfaceView,
        ttyInUse: (String) -> Bool? = PCodeWorkspace.ttyInUse
    ) -> Bool {
        guard view.surface != nil else { return false }  // Already freed: closing.
        if view.processExited { return true }
        guard let tty = view.surfaceModel?.ttyName, !tty.isEmpty else { return false }
        return ttyInUse(tty) == false  // nil (could not tell): leave it to the notification.
    }

    /// Whether any process has the terminal at `path` as its controlling
    /// terminal; nil when that can't be read.
    static func ttyInUse(_ path: String) -> Bool? {
        let device = path.hasPrefix("/") ? path : "/dev/\(path)"
        var info = Darwin.stat()
        guard Darwin.lstat(device, &info) == 0, (info.st_mode & S_IFMT) == S_IFCHR else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_TTY, Int32(info.st_rdev)]
        var size = 0
        // Asked with no buffer, the kernel answers with room to spare.
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, u_int(mib.count), &buffer, &size, nil, 0) == 0 else { return nil }
        return size >= MemoryLayout<kinfo_proc>.stride
    }

    private func syncDetachedHostStatuses() {
        let openIDs = openSessionIDs
        let detached = allHostStatuses.filter { !openIDs.contains($0.key) }
        if detached != detachedHostStatuses {
            detachedHostStatuses = detached
        }
    }

    private func handleHostStatusesUpdate(_ statuses: [String: PCodeHostStatus]) {
        let previous = allHostStatuses
        allHostStatuses = statuses
        for (id, host) in statuses where host.isWorking && previous[id]?.isWorking != true {
            reopenBoardTasks(sessionID: id)
        }
        let openIDs = openSessionIDs
        let prevDetached = previous.filter { !openIDs.contains($0.key) }
        let newDetached = statuses.filter { !openIDs.contains($0.key) }

        if newDetached != detachedHostStatuses {
            detachedHostStatuses = newDetached
        }

        // Open panes announce their own transitions. A first host snapshot (or a host
        // restart) is a baseline, never a newly completed turn.
        for (id, old) in prevDetached where old.waitingForUser {
            if newDetached[id]?.hostID != old.hostID || newDetached[id]?.waitingForUser != true {
                resolveAlerts(sessionID: id, kinds: ["approval"])
            }
        }
        for (id, host) in newDetached {
            guard let old = prevDetached[id], old.hostID == host.hostID else { continue }
            if !old.waitingForUser && host.waitingForUser {
                announceTransition(sessionID: id, title: host.title, kind: "approval")
            } else if !host.isWorking, old.isWorking || host.turns > old.turns,
                      hostReportsUnseen(host), host.outcome == "done" || host.isFailedOutcome {
                announceTransition(sessionID: id, title: host.title, kind: host.isFailedOutcome ? "failed" : "completed")
            }
        }

        // Persist unseen responses from detached hosts so the badge survives host idle-stop
        // and non-selected pane opens (`reopen()`).
        for (id, host) in newDetached where hostReportsUnseen(host) && !unseenIDs.contains(id) {
            unseenIDs.insert(id)
        }
        // A dormant row shows its host's state while one runs (still letting go
        // after hibernating, or a terminal attached to it elsewhere).
        let dormantIDs = dormant.map(\.id)
        for id in dormantIDs where statuses[id].map(hostReportsUnseen) == true && !unseenIDs.contains(id) {
            unseenIDs.insert(id)
        }
        // Reopened open panes (e.g. across app restart) also inherit a background host's unseen flag
        // unless the user is actively viewing that pane right now.
        for pane in panes {
            guard let id = pane.sessionID, let host = statuses[id],
                  hostReportsUnseen(host) else { continue }
            let owner = presentation(for: pane)
            if !owner.isViewed(pane) { owner.markUnseen(pane) }
        }
        // Starting a new turn clears any previous error acknowledgment and prior attention flag.
        // Require an observed idle -> working transition (`previous[id]?.isWorking == false`)
        // and a short grace window so a fast mid-turn `notify_user` arriving ahead of the poll
        // or a reconnect to an already-working host never wipes live attention.
        let now = Date()
        for (id, host) in statuses where host.isWorking {
            if acknowledgedFailures[id] != nil {
                acknowledgedFailures.removeValue(forKey: id)
            }
            if previous[id]?.isWorking == false,
               sessionAttention[id] != nil,
               now.timeIntervalSince(resources.liveAttentionReceivedAt[id] ?? .distantPast) > 2.5
            {
                resources.attentionGeneration &+= 1
                sessionAttention.removeValue(forKey: id)
            }
        }
        resources.hostUnseenDismissed = PCodeUnread.pruneDismissedHosts(resources.hostUnseenDismissed, liveStatuses: statuses)
        if dormantIDs.contains(where: { previous[$0] != statuses[$0] }) {
            resources.objectWillChange.send()
        }
        syncActivityTracker()

        // Reload history when a newly-seen detached host isn't in history yet, a detached host
        // disappears (cleaning up zero-turn stopped hosts / refreshing finished metadata), or a
        // detached host finishes a turn.
        let appearedUnknown = newDetached.keys.contains { previous[$0] == nil && historyByID[$0] == nil }
        let disappeared = prevDetached.keys.contains { newDetached[$0] == nil && !openIDs.contains($0) }
        let turnFinished = newDetached.contains { id, host in
            guard let prev = prevDetached[id] else { return false }
            return host.turns != prev.turns
        }
        if appearedUnknown || disappeared || turnFinished {
            scheduleHistoryReload()
        }
    }

    deinit {
        reconcileTimer?.invalidate()
        sidebar.stopMonitoring()
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    private var appearanceObserver: NSKeyValueObservation?

    /// Follow macOS light/dark: each surface needs the scheme set on it, as
    /// Ghostty's own windows do for their surface trees, for a
    /// `theme = light:…,dark:…` config to switch it (and for pcode in it to
    /// hear the change, as a mode 2031 report).
    func followAppearance() {
        guard sharedOwner == nil else { return }
        appearanceObserver = NSApplication.shared.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.syncColorScheme() }
        }
    }

    func syncColorScheme() {
        for pane in panes { pane.surfaces.forEach(PCode.applyColorScheme) }
    }

    /// Posted by a surface whose `pcodeSession` changed.
    static let sessionChanged = Notification.Name("com.pcode.workspace.sessionChanged")

    var selectedPane: PCodeSessionPane? { panes.first { $0.id == selected } }

    // MARK: Window navigation

    @Published var navigation = PCodeNavigationHistory()
    private var replayingNavigation = false
    var navigationGeneration = 0

    @MainActor var navigationBackTitle: String? { navigation.next(.back, valid: canRestore)?.title }
    @MainActor var navigationForwardTitle: String? { navigation.next(.forward, valid: canRestore)?.title }
    @MainActor var canNavigateBack: Bool { navigationBackTitle != nil }
    @MainActor var canNavigateForward: Bool { navigationForwardTitle != nil }
    @MainActor func navigateBack() { navigate(.back) }
    @MainActor func navigateForward() { navigate(.forward) }

    @MainActor private func navigationLocation() -> PCodeNavigationLocation? {
        let pane = selectedPane
        let board = showingBoard ? effectiveBoardProjectPath : nil
        let conductor = showingConductor && !isConductorPoppedOut
            ? PCodeNavigationLocation.Conductor(profile: conductorProfileID, scope: conductorScope,
                                                project: conductorSelectedProjectPath) : nil
        guard pane != nil || board != nil || conductor != nil else { return nil }
        let inspector = pane.map { PCodeNavigationLocation.Inspector($0) }
        let title: String
        if conductor != nil {
            title = "Conductor"
        } else if let board {
            title = "Board · \((board as NSString).lastPathComponent)"
        } else if let inspector, inspector.open, inspector.tab == .files,
                  let file = inspector.mode == .source ? inspector.source : inspector.diff {
            title = (file as NSString).lastPathComponent
        } else {
            title = pane.map { displayTitle(for: $0) } ?? "Session"
        }
        return .init(paneID: pane?.id, sessionID: pane?.sessionID, board: board,
                     boardSearch: showingBoard ? boardSearch : "", conductor: conductor,
                     inspector: inspector, position: pane?.navigationPosition?(), title: title,
                     responder: window?.firstResponder as? NSView, alongsideID: alongsidePane?.id)
    }

    /// Called by explicit navigation commands, not by observers of selected or activeFilePath.
    func leaveNavigationLocation() {
        guard !resources.restoring, !replayingNavigation else { return }
        MainActor.assumeIsolated {
            navigationGeneration &+= 1
            navigation.leave(navigationLocation())
        }
    }

    @MainActor private func navigationPane(_ location: PCodeNavigationLocation) -> PCodeSessionPane? {
        panes.first { $0.id == location.paneID || (location.sessionID != nil && $0.sessionID == location.sessionID) }
    }

    @MainActor private func canRestore(_ location: PCodeNavigationLocation) -> Bool {
        if let board = location.board { return !board.isEmpty && includesProject(board) && PCodeTaskBoardVisibility.shared.enabled }
        if location.conductor != nil { return !isConductorPoppedOut }
        let pane = navigationPane(location)
        if let pane {
            guard includesProject(projectPath(for: pane)), otherOwner(of: pane) == nil else { return false }
        } else if !dormant.contains(where: { $0.id == location.sessionID && includesProject($0.normalizedProjectPath) }) {
            return false
        }
        if let inspector = location.inspector, inspector.open, inspector.tab == .files,
           inspector.mode == .source, let path = inspector.source,
           pane?.filesStore.openBuffers.contains(where: { $0.path == path && !$0.isMissingOnDisk }) != true {
            return FileManager.default.fileExists(atPath: path)
        }
        return true
    }

    @MainActor private func navigate(_ direction: PCodeNavigationHistory.Direction) {
        guard !replayingNavigation else { return }
        navigationGeneration &+= 1
        let generation = navigationGeneration
        guard let destination = navigation.next(direction, valid: canRestore) else { return }
        if navigationPane(destination) == nil, let id = destination.sessionID,
           let info = dormant.first(where: { $0.id == id }) {
            // Keep both stacks untouched until the host lets go. A newer navigation
            // or a closed destination must not resurrect the dormant pane.
            afterHostRelease(id) { [weak self] in
                guard let self, self.navigationGeneration == generation,
                      self.canRestore(destination),
                      self.dormant.contains(where: { $0.id == id }) || self.navigationPane(destination) != nil,
                      self.open(self.historyByID[id] ?? info, select: false) != nil else { return }
                self.commitNavigation(direction)
            }
            return
        }
        commitNavigation(direction)
    }

    @MainActor private func commitNavigation(_ direction: PCodeNavigationHistory.Direction) {
        replayingNavigation = true
        defer { replayingNavigation = false }
        // Restoring invokes ordinary workspace commands. Don't hold an inout access to
        // the published stacks while those commands notify observers.
        var history = navigation
        history.move(direction, from: navigationLocation()) { canRestore($0) && restoreNavigation($0) }
        navigation = history
    }

    @MainActor private func restoreNavigation(_ location: PCodeNavigationLocation) -> Bool {
        let pane = navigationPane(location)
        if let pane, !includesProject(projectPath(for: pane)) || otherOwner(of: pane) != nil { return false }
        guard pane != nil || location.board != nil || location.conductor != nil else { return false }
        endSessionSearch()
        peek.dismiss(restoreFocus: false)
        showingDirectoryPicker = false
        if location.conductor == nil { dismissDockedConductorIfNeeded() }
        if let pane {
            if pane !== selectedPane || showingBoard || showingGlobalBrowser {
                select(pane)
            }
            pendingSplit = nil
            alongsideID = panes.first {
                $0.id == location.alongsideID && $0 !== pane && includesProject(projectPath(for: $0)) && otherOwner(of: $0) == nil
            }?.id
            location.inspector?.restore(in: pane)
        }
        if let board = location.board {
            openBoard(for: board)
            boardSearch = location.boardSearch
        } else {
            if showingBoard { spaceLayout.activate(.sessions) }
        }
        if let conductor = location.conductor {
            setConductorProfile(conductor.profile)
            conductorSelectedProjectPath = conductor.project
            setConductorScope(conductor.scope)
            showConductor()
        }
        let generation = navigationGeneration
        DispatchQueue.main.async { [weak self, weak pane] in
            guard let self, self.navigationGeneration == generation else { return }
            if let pane, self.selectedPane === pane, let position = location.position {
                pane.restoreNavigationPosition(position)
            }
            if let view = location.responder, let window = self.window, view.window === window,
               !view.isHiddenOrHasHiddenAncestor {
                window.makeFirstResponder(view)
            }
        }
        return true
    }

    // MARK: Global browser & session transfer

    /// True when the Browser is mounted full-width inside the main workspace window.
    var isGlobalBrowserFullWidth: Bool {
        showingGlobalBrowser && !isGlobalBrowserPoppedOut
    }

    /// The popped-out Browser window has the keyboard.
    @MainActor
    var isPoppedOutBrowserKey: Bool {
        isGlobalBrowserPoppedOut && globalBrowserWindowController?.window?.isKeyWindow == true
    }

    /// Detached workspace-level browser store (`projectPath: nil`, no agent attached).
    /// Outlives individual sessions and can be viewed full-width or popped out into its own window.
    @MainActor
    var globalBrowserStore: PCodeInspectorBrowserStore {
        browserRegistry.globalStore(for: activeSpaceID)
    }

    /// Every store whose tabs the user can share with the browser assistant.
    @MainActor
    var assistantBrowserStores: [PCodeInspectorBrowserStore] {
        panes.map(\.browserStore) + browserRegistry.globalStores
    }

    /// Opens the browser assistant aimed at `tabIDs` (empty: the tab current at Send), with
    /// an optional page selection and a prefilled prompt. Tabs are captured only at Send.
    @MainActor
    func askBrowserAgent(tabIDs: [UUID], selection: String? = nil, prompt: String = "") {
        // The panel lives beside the Browser: bring it (and the tab asked about) forward,
        // also when asked from a session's inspector browser.
        if let first = tabIDs.first, browserRegistry.entries.contains(where: { $0.id == first }) {
            showBrowserTab(first)
        } else if !showingGlobalBrowser || isGlobalBrowserPoppedOut {
            openGlobalBrowser()
        }
        browserAssistant.ask(tabIDs: tabIDs, selection: selection, prompt: prompt)
    }

    @MainActor
    func toggleGlobalBrowser() {
        peek.dismiss(restoreFocus: false)
        showingDirectoryPicker = false
        if isGlobalBrowserPoppedOut, let controller = globalBrowserWindowController {
            if controller.window?.isKeyWindow == true {
                controller.window?.performClose(nil)
            } else {
                controller.present()
            }
            return
        }
        if showingGlobalBrowser {
            dismissGlobalBrowser()
        } else {
            openGlobalBrowser()
        }
    }

    /// Opt-in "Follow active session" for the detached Browser. Passive following should
    /// neither raise the window nor create empty tabs.
    @MainActor
    func revealBrowserSession(_ id: UUID) {
        guard displayedBrowserStore.canAutomaticallySwitchTabs else { return }
        if let entry = browserRegistry.mostRecentTab(sessionID: id), entry.canAutomaticallySelect,
           entry.belongs(to: activeSpace), otherBrowserOwner(of: entry.store) == nil {
            browserFocusStore = entry.store
            entry.store.selectTab(entry.id)
            browserRegistry.touch(entry.id)
        }
    }

    @MainActor
    func openGlobalBrowser() {
        // Selecting a sidebar tab changes focus, not the lifetime of an inline sign-in.
        presentGlobalBrowser()
    }

    /// Shows what the Browser has focused without touching the layout or the keyboard: a
    /// popped-out Browser comes forward but doesn't become key. The caller lays out panes.
    @MainActor
    func revealGlobalBrowserInPlace() {
        presentGlobalBrowser(activateSpace: false)
    }

    @MainActor
    private func endBitwardenProfile() {
        if #available(macOS 15.4, *), PCodeBitwardenBrowser.shared.hasProtectedTabs {
            PCodeBitwardenBrowser.shared.end()
        }
    }

    @MainActor
    func presentGlobalBrowser(activateSpace: Bool = true) {
        peek.dismiss(restoreFocus: false)
        showingDirectoryPicker = false
        if isGlobalBrowserPoppedOut, let controller = globalBrowserWindowController {
            if activateSpace { controller.present() } else { controller.window?.orderFront(nil) }
            return
        }
        if #available(macOS 15.4, *), PCodeBitwardenBrowser.shared.inlineStore(for: displayedBrowserStore.activeTab) != nil {
            browserPalette = nil
        } else if displayedBrowserStore.activeTab.isPlaceholder, displayedBrowserStore.canAutomaticallySwitchTabs {
            if let last = browserRegistry.entries.first(where: {
                $0.canAutomaticallySelect && $0.belongs(to: activeSpace) && otherBrowserOwner(of: $0.store) == nil
            }) {
                last.store.selectTab(last.id)
                browserFocusStore = last.store
            } else if globalBrowserStore.canAutomaticallySwitchTabs {
                browserFocusStore = nil
                let profile = globalBrowserStore.profileForNewTab(emptySpaceProfileID)
                if globalBrowserStore.activeTab.historyProfileID != profile.id {
                    globalBrowserStore.newTab(profileID: profile.id)
                }
            }
        }
        if activateSpace, spaceLayout.focused != .browser { spaceLayout.activate(.browser) }
        window?.makeKeyAndOrderFront(nil)
    }

    @MainActor
    func updateGlobalBrowserSplit(tabIDs: Set<UUID>, owner: UUID) {
        var next = globalBrowserSplitState
        next.update(tabIDs: tabIDs, owner: owner) { [self] id in
            browserSplitTab(id)?.store.storeID
        }
        if next != globalBrowserSplitState {
            globalBrowserSplitState = next
        }
    }

    @MainActor
    func clearGlobalBrowserSplit(owner: UUID? = nil) {
        if owner == nil { globalBrowserSplit = PCodeBrowserSplit() }
        var next = globalBrowserSplitState
        next.clear(owner: owner)
        if next != globalBrowserSplitState {
            globalBrowserSplitState = next
        }
    }

    @MainActor
    func isPoppedOutBrowserDisplaying(store: PCodeInspectorBrowserStore) -> Bool {
        globalBrowserSplitState.isPoppedOutDisplaying(
            store: store,
            isPoppedOut: isGlobalBrowserPoppedOut,
            displayedStore: displayedBrowserStore
        )
    }

    @MainActor
    func isPoppedOutBrowserDisplaying(tabID: UUID) -> Bool {
        globalBrowserSplitState.isPoppedOutDisplaying(
            tabID: tabID,
            isPoppedOut: isGlobalBrowserPoppedOut,
            displayedStore: displayedBrowserStore
        )
    }

    @MainActor
    func dismissGlobalBrowser() {
        guard showingGlobalBrowser else { return }
        clearGlobalBrowserSplit()
        spaceLayout.remove(.browser)
        guard spaceLayout.focused == .sessions else { return }
        if let pane = selectedPane {
            DispatchQueue.main.async { [weak pane] in
                pane?.focusInput()
            }
        } else {
            launcherFocusTrigger += 1
        }
    }

    @MainActor
    func popOutGlobalBrowser() {
        peek.dismiss(restoreFocus: false)
        showingDirectoryPicker = false
        clearGlobalBrowserSplit()
        let store = displayedBrowserStore
        // Unmount from the main window before mounting in the pop-out window so `WKWebView`
        // never fights over two superviews.
        spaceLayout.remove(.browser)
        isGlobalBrowserPoppedOut = true
        if let existing = globalBrowserWindowController {
            existing.present()
            return
        }
        let controller = PCodeGlobalBrowserWindowController(
            workspace: self,
            store: store,
            ghostty: ghostty
        ) { [weak self] in
            MainActor.assumeIsolated {
                self?.globalBrowserWindowDidClose()
            }
        }
        globalBrowserWindowController = controller
        controller.present()
    }

    @MainActor
    func dockGlobalBrowser() {
        if let controller = globalBrowserWindowController {
            globalBrowserWindowController = nil
            controller.closeProgrammatically()
        }
        clearGlobalBrowserSplit()
        if browserPalette?.poppedOut == true { browserPalette = nil }
        isGlobalBrowserPoppedOut = false
        showingDirectoryPicker = false
        spaceLayout.activate(.browser)
        window?.makeKeyAndOrderFront(nil)
    }

    @MainActor
    private func globalBrowserWindowDidClose() {
        globalBrowserWindowController = nil
        clearGlobalBrowserSplit()
        if browserPalette?.poppedOut == true { browserPalette = nil }
        isGlobalBrowserPoppedOut = false
    }

    @MainActor
    func teardownGlobalBrowser() {
        endBitwardenProfile()
        if let controller = globalBrowserWindowController {
            globalBrowserWindowController = nil
            controller.closeProgrammatically()
        }
        clearGlobalBrowserSplit()
        browserPalette = nil
        isGlobalBrowserPoppedOut = false
        spaceLayout.remove(.browser)
    }

    // MARK: Global Conductor

    /// Active profile ID for Conductor, falling back to Default if the saved profile no longer exists.
    @MainActor
    func effectiveConductorProfileID(profileStore: PCodeProfileStore = .shared) -> UUID {
        profileStore.profile(id: conductorProfileID)?.id ?? PCodeProfile.defaultID
    }

    /// Sidebar project groups belonging to Conductor's active profile.
    @MainActor
    func conductorProjectGroups(profileStore: PCodeProfileStore = .shared) -> [PCodeProjectGroup] {
        PCodeConductor.filterProjects(
            projectGroups,
            forProfile: conductorProfileID,
            profileStore: profileStore
        )
    }

    /// Sidebar project groups belonging to Conductor's active profile (using the shared profile store).
    @MainActor
    var conductorProjectGroups: [PCodeProjectGroup] {
        conductorProjectGroups(profileStore: .shared)
    }

    /// Normalized path of the active project for Conductor within its selected profile, if any.
    @MainActor
    func conductorFocusedProjectPath(profileStore: PCodeProfileStore = .shared) -> String? {
        conductorFocusedProjectPath(in: conductorProjectGroups(profileStore: profileStore))
    }

    /// `conductorFocusedProjectPath` among already-built Conductor project `groups`.
    @MainActor
    private func conductorFocusedProjectPath(in groups: [PCodeProjectGroup]) -> String? {
        PCodeConductor.resolveFocusedProject(
            eligible: groups,
            explicitPath: conductorSelectedProjectPath,
            selectedPanePath: selectedPane.map { projectPath(for: $0) },
            boardPath: showingBoard ? effectiveBoardProjectPath : nil
        )
    }

    /// Normalized path of the currently focused project in Conductor's active profile, if any.
    @MainActor
    var conductorFocusedProjectPath: String? {
        conductorFocusedProjectPath(profileStore: .shared)
    }

    /// Display name of the currently focused project in Conductor's active profile, if any.
    @MainActor
    func conductorFocusedProjectName(profileStore: PCodeProfileStore = .shared) -> String? {
        let groups = conductorProjectGroups(profileStore: profileStore)
        return Self.conductorProjectName(
            path: conductorFocusedProjectPath(in: groups),
            in: groups,
            profileName: { profileStore.profile(id: $0)?.name })
    }

    /// Display name for a Conductor project `path`: its group's name, else centralized project display name.
    static func conductorProjectName(
        path: String?,
        in groups: [PCodeProjectGroup],
        profileName: (UUID) -> String? = { _ in nil }
    ) -> String? {
        guard let path, !path.isEmpty else { return nil }
        if let group = groups.first(where: { $0.path == path }) {
            return group.name
        }
        return PCodeProjectGroup.displayName(forPath: path, profileName: profileName)
    }

    /// Conductor's projects, focused project and scoped fleet counts from a single
    /// `conductorProjectGroups` build, for views that would otherwise build it repeatedly.
    @MainActor
    func conductorScopeSnapshot(profileStore: PCodeProfileStore = .shared) -> PCodeConductorScopeSnapshot {
        let groups = conductorProjectGroups(profileStore: profileStore)
        let path = conductorFocusedProjectPath(in: groups)
        let isProjectScope = conductorScope == .currentProject
        return PCodeConductorScopeSnapshot(
            projects: groups,
            focusedProjectPath: path,
            focusedProjectName: Self.conductorProjectName(
                path: path,
                in: groups,
                profileName: { profileStore.profile(id: $0)?.name }),
            isProjectScope: isProjectScope,
            fleet: .capture(from: self, groups: groups, projectPath: isProjectScope ? path : nil)
        )
    }

    /// Display name of the currently focused project in Conductor's active profile, if any.
    @MainActor
    var conductorFocusedProjectName: String? {
        conductorFocusedProjectName(profileStore: .shared)
    }

    var isConductorRunning: Bool {
        resources.conductorPane?.activity == .running || resources.conductorPane?.composer?.isBusy == true
    }

    func unreadCount(in group: PCodeProjectGroup) -> Int {
        group.unreadCount(unseenIDs)
    }

    func setConductorScope(_ scope: PCodeConductorScope) {
        if scope == .all {
            conductorSelectedProjectPath = nil
        }
        conductorScope = scope
        PCodeConductor.saveScope(scope)
    }

    /// Scope Conductor to a specific project path, or `nil` for all projects in the active profile.
    @MainActor
    func selectConductorProject(_ path: String?, recordHistory: Bool = true) {
        if recordHistory, showingConductor,
           path.map(Self.normalizePath) != conductorSelectedProjectPath || (path == nil && conductorScope != .all) {
            leaveNavigationLocation()
        }
        if let raw = path, !raw.isEmpty {
            conductorSelectedProjectPath = Self.normalizePath(raw)
            setConductorScope(.currentProject)
        } else {
            conductorSelectedProjectPath = nil
            setConductorScope(.all)
        }
    }

    /// Normalized path of the project currently displayed in the main window (the open Board's
    /// project when visible, otherwise the selected session pane's project).
    var activeWindowProjectPath: String? {
        PCodeConductor.resolveActiveWindowProject(
            showingBoard: showingBoard,
            boardPath: showingBoard ? effectiveBoardProjectPath : nil,
            selectedPanePath: selectedPane.map { projectPath(for: $0) }
        )
    }

    /// Open Conductor pre-scoped to `projectPath` and its resolved account profile.
    @MainActor
    func openConductor(forProject projectPath: String) {
        let normalized = Self.normalizePath(projectPath)
        guard !normalized.isEmpty else {
            showConductor(followActiveProject: true)
            return
        }
        PCodeProfileStore.shared.reload()
        let targetProfileID = PCodeProfileStore.shared.profile(forProject: normalized).id
        let switching = targetProfileID != conductorProfileID
        if switching { setConductorProfile(targetProfileID, recordHistory: true) }
        selectConductorProject(normalized, recordHistory: !switching)
        showConductor()
    }

    @MainActor
    func setConductorProfile(_ profileID: UUID, recordHistory: Bool = false) {
        let resolved = PCodeProfileStore.shared.profile(id: profileID)?.id ?? PCodeProfile.defaultID
        guard resolved != conductorProfileID else { return }
        claimConductor()
        if recordHistory && showingConductor { leaveNavigationLocation() }
        conductorProfileID = resolved
        PCodeConductor.saveProfileID(resolved)
        conductorSelectedProjectPath = nil
        let nextScope = PCodeConductor.resolveScopeAfterProfileSwitch(
            currentScope: conductorScope,
            activeWindowProjectPath: activeWindowProjectPath,
            targetProfileID: resolved,
            config: PCodeProfileStore.shared.config
        )
        if nextScope != conductorScope {
            setConductorScope(nextScope)
        }
        resources.conductorProfileSwitchGeneration &+= 1
        let generation = resources.conductorProfileSwitchGeneration
        resources.conductorPendingStopSessionID = nil

        let hadPaneOrVisible = conductorPane != nil || showingConductor || isConductorPoppedOut
        if let existing = conductorPane {
            let oldHostID = existing.hostID ?? existing.launchHostID
            let oldSessionID = existing.sessionID
            existing.composer?.stop()
            resources.conductorCancellable = nil
            conductorPane = nil

            if let oldSessionID, !oldSessionID.isEmpty {
                resources.conductorStoppingSessionIDs.insert(oldSessionID)
            }
            if oldHostID != nil || oldSessionID != nil {
                DispatchQueue.global(qos: .userInitiated).async { [weak owner = serviceOwner] in
                    let pids = Self.stopHost(hostID: oldHostID, sessionID: oldSessionID)
                    let deadline = Date().addingTimeInterval(5)
                    while Date() < deadline, pids.contains(where: { kill($0, 0) == 0 }) {
                        usleep(50_000)
                    }
                    guard let oldSessionID, !oldSessionID.isEmpty else { return }
                    DispatchQueue.main.async { [weak owner] in
                        guard let self = owner?.conductorHost else { return }
                        self.resources.conductorStoppingSessionIDs.remove(oldSessionID)
                        if self.resources.conductorPendingStopSessionID == oldSessionID {
                            self.resources.conductorPendingStopSessionID = nil
                        }
                        let waiters = self.resources.conductorStopWaiters.removeValue(forKey: oldSessionID) ?? []
                        for waiter in waiters { waiter() }
                    }
                }
            }
        }
        guard hadPaneOrVisible else { return }

        let activateFreshPane: () -> Void = { [weak owner = serviceOwner] in
            guard let self = owner?.resources.conductorPresenter,
                  self.resources.conductorProfileSwitchGeneration == generation else { return }
            self.resources.conductorPendingStopSessionID = nil
            let fresh = self.ensureConductorPane(attachExistingHost: false)
            if self.showingConductor || self.isConductorPoppedOut {
                DispatchQueue.main.async { [weak fresh] in
                    fresh?.composer?.focus()
                }
            }
        }

        // Only wait for a background stop if we're switching right back to a session currently stopping.
        if let nextSaved = PCodeConductor.loadSessionID(forProfile: resolved),
           resources.conductorStoppingSessionIDs.contains(nextSaved)
        {
            resources.conductorPendingStopSessionID = nextSaved
            resources.conductorStopWaiters[nextSaved, default: []].append(activateFreshPane)
        } else {
            activateFreshPane()
        }
    }

    /// Lazily create and start the persistent global Conductor pane.
    @MainActor
    @discardableResult
    func ensureConductorPane(attachExistingHost: Bool = true) -> PCodeSessionPane {
        claimConductor()
        if let existing = conductorPane { return existing }
        let profileID = effectiveConductorProfileID()
        let directory = PCodeConductor.ensureDirectoryExists(profileID: profileID)
        var savedSessionID = PCodeConductor.loadSessionID(forProfile: profileID)
        if let sid = savedSessionID {
            let sessionDir = PCodeSessionInfo.root.appendingPathComponent(sid, isDirectory: true)
            let infoURL = sessionDir.appendingPathComponent("session.json", isDirectory: false)
            var validForProfile = FileManager.default.fileExists(atPath: sessionDir.path)
            if validForProfile,
               let data = try? Data(contentsOf: infoURL),
               let info = try? JSONDecoder().decode(PCodeSessionInfo.self, from: data)
            {
                validForProfile = PCodeProfilesConfig.normalizedPath(info.workspace)
                    == PCodeProfilesConfig.normalizedPath(directory)
            }
            if !validForProfile {
                savedSessionID = nil
                PCodeConductor.saveSessionID(nil, forProfile: profileID)
            }
        }
        let existingHostID = attachExistingHost
            ? savedSessionID.flatMap { sid in
                PCodeSessionInfo.liveHostTarget(forSessionID: sid)?.hostID
            }
            : nil
        let launchHostID = existingHostID ?? Self.newHostID()
        let seed = PCodeConductor.makeSeed(profileID: profileID)
        let session = PCodeComposerSession(
            directory: directory,
            resumeSessionID: savedSessionID,
            launchHostID: launchHostID,
            existingHostID: existingHostID,
            projectPath: nil,
            seed: seed,
            isConductor: true,
            conductorProfileID: profileID
        )
        let pane = PCodeSessionPane(
            composer: session,
            directory: directory,
            projectPath: nil,
            sessionID: savedSessionID,
            restoringHost: existingHostID != nil
        )
        pane.launchHostID = launchHostID
        session.onSessionReported = { [weak pane] sessionID, hostID in
            if let hostID, !hostID.isEmpty {
                pane?.hostID = hostID
                pane?.lastHostID = hostID
            }
            if let sessionID, !sessionID.isEmpty {
                pane?.sessionID = sessionID
                PCodeConductor.saveSessionID(sessionID, forProfile: profileID)
            }
        }
        session.onConversationReset = { [weak pane, weak session] in
            PCodeConductor.saveSessionID(nil, forProfile: profileID)
            if let pane, let session, !session.hasSentInput {
                pane.resetToBlank()
            } else {
                pane?.sessionID = nil
            }
        }
        session.onCloseRequested = { [weak owner = serviceOwner] in
            Task { @MainActor [weak owner] in
                owner?.conductorHost.dismissConductor()
            }
        }
        // The docked card stays mounted off-screen while hidden; hold focus requests until
        // it is showing (or popped out) rather than focusing an invisible composer.
        session.canTakeFocus = { [weak owner = serviceOwner] in
            guard let self = owner?.conductorHost else { return false }
            return MainActor.assumeIsolated { self.showingConductor || self.isConductorPoppedOut }
        }
        session.onEscape = { [weak owner = serviceOwner] in
            guard let self = owner?.conductorHost else { return false }
            return MainActor.assumeIsolated {
                guard self.canDismissConductorOnEscape(
                    in: self.window,
                    isOverlay: self.isConductorSplitOverlay,
                    requireConductorFocus: false
                ) else { return false }
                self.dismissConductor()
                return true
            }
        }
        session.conductorContextProvider = { [weak owner = serviceOwner] in
            guard let self = owner?.conductorHost else { return [:] }
            return MainActor.assumeIsolated {
                PCodeConductorWorkspaceRPC.contextPayload(for: self)
            }
        }
        session.onWorkspaceAction = { [weak owner = serviceOwner, weak session] action, params, completion in
            DispatchQueue.main.async { [weak owner, weak session] in
                guard let self = owner?.conductorHost else {
                    completion(["ok": false, "error": "Pcode.app workspace is no longer available."])
                    return
                }
                guard let session, self.conductorPane?.composer === session else {
                    completion(["ok": false, "error": "Conductor switched profiles; action ignored."])
                    return
                }
                let result = PCodeConductorWorkspaceRPC.handle(
                    action: action,
                    params: params,
                    workspace: self
                )
                completion(result)
            }
        }
        pane.onActivityChange = { [weak owner = serviceOwner] in
            owner?.syncKeepAwake()
        }
        resources.conductorCancellable = Publishers.Merge(
            pane.objectWillChange,
            session.objectWillChange
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak owner = serviceOwner] _ in
            owner?.conductorHost.objectWillChange.send()
        }
        conductorPane = pane
        session.start()
        return pane
    }

    @MainActor
    func toggleConductor() {
        if isConductorPoppedOut, let controller = conductorWindowController {
            if controller.window?.isKeyWindow == true {
                controller.window?.performClose(nil)
            } else {
                controller.present()
            }
            return
        }
        if showingConductor && spaceLayout.visible.contains(.sessions) {
            dismissConductor()
        } else {
            showConductor(followActiveProject: true)
        }
    }

    @MainActor
    func showConductor(followActiveProject: Bool = false) {
        claimConductor()
        if isConductorPoppedOut, let controller = conductorWindowController {
            controller.present()
            return
        }
        spaceLayout.activate(.sessions)
        if !showingConductor {
            leaveNavigationLocation()
            conductorPreviousResponder = window?.firstResponder
        }
        PCodeProfileStore.shared.reload()
        if followActiveProject {
            let target = PCodeConductor.resolveGlobalOpenTarget(
                currentProfileID: conductorProfileID,
                activeWindowProjectPath: activeWindowProjectPath,
                isConductorRunning: isConductorRunning,
                config: PCodeProfileStore.shared.config
            )
            if target.profileID != conductorProfileID {
                setConductorProfile(target.profileID)
            }
            if target.scopeToAllProjects {
                setConductorScope(.all)
            }
        } else if PCodeProfileStore.shared.profile(id: conductorProfileID) == nil {
            setConductorProfile(PCodeProfile.defaultID)
        }
        peek.dismiss(restoreFocus: false)
        // Docked Conductor takes the right edge the `/btw` side card uses (Ctrl+Q reopens it).
        if let composer = selectedPane?.composer, composer.btwDrawer.isOpen {
            composer.closeBtw()
        }
        showingConductor = true
        // Never attach to or race a Conductor host for this profile that is still stopping in the background
        // (e.g. when `setConductorProfile` returned early because `conductorPane` was nil while hidden).
        if resources.conductorPendingStopSessionID == nil,
           conductorPane == nil,
           let nextSaved = PCodeConductor.loadSessionID(forProfile: effectiveConductorProfileID()),
           resources.conductorStoppingSessionIDs.contains(nextSaved)
        {
            resources.conductorProfileSwitchGeneration &+= 1
            let generation = resources.conductorProfileSwitchGeneration
            resources.conductorPendingStopSessionID = nextSaved
            resources.conductorStopWaiters[nextSaved, default: []].append { [weak owner = serviceOwner] in
                guard let self = owner?.resources.conductorPresenter,
                      self.resources.conductorProfileSwitchGeneration == generation else { return }
                self.resources.conductorPendingStopSessionID = nil
                guard self.showingConductor || self.isConductorPoppedOut else { return }
                let fresh = self.ensureConductorPane(attachExistingHost: false)
                DispatchQueue.main.async { [weak fresh] in
                    fresh?.composer?.focus()
                }
            }
            return
        }
        guard resources.conductorPendingStopSessionID == nil else { return }
        let pane = ensureConductorPane()
        DispatchQueue.main.async { [weak pane] in
            pane?.composer?.focus()
        }
    }

    /// Run `body` while suppressing `select(_:)` auto-focus when `condition` is true.
    func withSelectFocusSuppressed<T>(when condition: Bool, _ body: () -> T) -> T {
        guard condition else { return body() }
        let previous = suppressNextSelectFocus
        suppressNextSelectFocus = true
        defer { suppressNextSelectFocus = previous }
        return body()
    }

    /// Only a focused Sessions pane gives its narrow overlay keyboard priority.
    var isConductorSplitOverlay: Bool {
        spaceLayout.focused == .sessions && showingConductor && !isConductorPoppedOut
            && detailSize.width > 0
            && PCodeConductorLayout.shouldUseOverlay(totalWidth: detailSize.width)
    }

    /// True while keyboard focus is inside the docked Conductor card (composer, transcript,
    /// or any header/empty-state control focused via Full Keyboard Access).
    var isConductorFocused: Bool {
        guard spaceLayout.focused == .sessions, showingConductor, !isConductorPoppedOut,
              let pane = conductorPane,
              let responder = window?.firstResponder
        else { return false }
        if pane.ownsFocus(responder) { return true }
        if let view = responder as? NSView,
           let cardView = conductorCardBoundsView,
           view.window === cardView.window,
           !view.isHiddenOrHasHiddenAncestor,
           selectedPane?.ownsFocus(view) != true
        {
            let cardFrame = cardView.convert(cardView.bounds, to: nil)
            let viewFrame = view.convert(view.bounds, to: nil)
            let center = NSPoint(x: viewFrame.midX, y: viewFrame.midY)
            return cardFrame.contains(center)
        }
        return false
    }

    /// True when pressing Escape in `window` should dismiss docked Conductor.
    ///
    /// In side-by-side split mode, Escape only dismisses Conductor when focus is inside
    /// Conductor (so pressing Escape in the active session on the left never closes it).
    /// In narrow overlay mode, Escape closes Conductor regardless of focus.
    @MainActor
    func canDismissConductorOnEscape(
        in window: NSWindow?,
        isOverlay: Bool,
        requireConductorFocus: Bool = true
    ) -> Bool {
        let hasMarkedText = (window?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true
        let hasAttachedSheetOrChildWindow = window.map {
            $0.attachedSheet != nil || ($0.childWindows?.contains(where: { $0.isVisible }) == true)
        } ?? false
        let hasKeyboardPickerOrOverlay = window.map {
            PCode.keyboardPicker(in: $0) != nil || PCode.keyboardOverlay(in: $0) != nil
        } ?? false
        let hasBlockingWorkspaceOverlay = showingDirectoryPicker
            || showingQuickAddTask
            || editingTask != nil
            || peek.isShowing
            || sessionSearchOwnsEscape
            || hasKeyboardPickerOrOverlay
        let hasActiveConductorPopoverOrMenu = conductorPane?.composer?.hasActivePopoverOrMenu == true
        let hasFindBarOrTranscriptSelection: Bool = {
            guard let scroll = conductorPane?.transcriptScrollView else { return false }
            if scroll.isFindBarVisible { return true }
            let doc = scroll.transcriptDocumentView
            return window?.firstResponder === doc && doc.selection != nil
        }()
        return PCodeConductorEscapePolicy.shouldDismiss(
            showingConductor: showingConductor,
            isPoppedOut: isConductorPoppedOut,
            isOverlay: isOverlay,
            requireConductorFocus: requireConductorFocus,
            isConductorFocused: isConductorFocused,
            hasMarkedText: hasMarkedText,
            hasAttachedSheetOrChildWindow: hasAttachedSheetOrChildWindow,
            hasBlockingWorkspaceOverlay: hasBlockingWorkspaceOverlay,
            hasActiveConductorPopoverOrMenu: hasActiveConductorPopoverOrMenu,
            hasFindBarOrTranscriptSelection: hasFindBarOrTranscriptSelection
        )
    }

    @MainActor
    func dismissConductor(recordHistory: Bool = true) {
        guard showingConductor else { return }
        if recordHistory { leaveNavigationLocation() }
        let wasConductorFocused = isConductorFocused
        let conductorResponder = wasConductorFocused ? window?.firstResponder : nil
        showingConductor = false
        let previous = conductorPreviousResponder
        conductorPreviousResponder = nil
        // If focus is already live outside Conductor (e.g. user pressed ⌥⌘K while working
        // in the active session beside Conductor), keep their current responder intact.
        if !wasConductorFocused,
           let responder = window?.firstResponder as? NSView,
           !responder.isHiddenOrHasHiddenAncestor,
           conductorPane?.ownsFocus(responder) != true
        {
            return
        }
        let showingSessionPane = spaceLayout.focused == .sessions
        if let previous,
           let window,
           let prevView = previous as? NSView,
           prevView.window === window,
           !prevView.isHiddenOrHasHiddenAncestor,
           (!showingSessionPane || selectedPane == nil || selectedPane?.ownsFocus(prevView) == true),
           previous !== window.firstResponder,
           window.makeFirstResponder(previous)
        {
            return
        }
        if showingSessionPane {
            selectedPane?.focusInput()
        }
        // The docked card stays mounted off-screen while hidden, so never leave typing
        // going into its invisible composer.
        if let window, let responder = window.firstResponder,
           responder === conductorResponder || conductorPane?.ownsFocus(responder) == true
        {
            window.makeFirstResponder(nil)
        }
    }

    /// `PCodeConductorBtwPolicy`: whether `pane`'s `/btw` side card may open now.
    @MainActor
    func btwWillOpen(in pane: PCodeSessionPane, explicit: Bool) -> Bool {
        let paneVisible = spaceLayout.focused == .sessions && selectedPane === pane
        switch PCodeConductorBtwPolicy.decision(
            conductorDocked: showingConductor && !isConductorPoppedOut,
            paneVisible: paneVisible,
            explicit: explicit
        ) {
        case .open:
            return true
        case .dismissConductorThenOpen:
            dismissConductor()
            return true
        case .skip:
            return false
        }
    }

    @MainActor
    func dismissDockedConductorIfNeeded() {
        if showingConductor && !isConductorPoppedOut {
            dismissConductor(recordHistory: false)
        }
    }

    @MainActor
    func popOutConductor() {
        _ = ensureConductorPane()
        showingConductor = false
        conductorPreviousResponder = nil
        isConductorPoppedOut = true
        if let existing = conductorWindowController {
            existing.present()
            return
        }
        let controller = PCodeConductorWindowController(
            workspace: self,
            ghostty: ghostty
        ) { [weak self] in
            MainActor.assumeIsolated {
                self?.conductorWindowDidClose()
            }
        }
        conductorWindowController = controller
        controller.present()
    }

    @MainActor
    func dockConductor() {
        if let controller = conductorWindowController {
            conductorWindowController = nil
            controller.closeProgrammatically()
        }
        isConductorPoppedOut = false
        showConductor()
    }

    @MainActor
    private func conductorWindowDidClose() {
        conductorWindowController = nil
        isConductorPoppedOut = false
    }

    @MainActor
    func newConductorConversation(prompt: String? = nil) {
        claimConductor()
        let trimmed = prompt?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextPrompt = (trimmed?.isEmpty == false) ? trimmed : nil
        let profileID = effectiveConductorProfileID()
        if let existing = conductorPane, let composer = existing.composer {
            // Check `.failed` before `isBusy` so a failed host with a queued outbox can still recover.
            if case .failed = composer.connection {
                let oldHostID = existing.hostID ?? existing.launchHostID
                let oldSessionID = existing.sessionID
                composer.stop()
                resources.conductorCancellable = nil
                conductorPane = nil
                PCodeConductor.saveSessionID(nil, forProfile: profileID)
                if oldHostID != nil || oldSessionID != nil {
                    DispatchQueue.global(qos: .utility).async {
                        _ = Self.stopHost(hostID: oldHostID, sessionID: oldSessionID)
                    }
                }
                let fresh = ensureConductorPane(attachExistingHost: false)
                if let nextPrompt {
                    _ = fresh.composer?.submitPrompt(nextPrompt)
                }
                DispatchQueue.main.async { [weak fresh] in
                    fresh?.composer?.focus()
                }
                return
            }
            if composer.isBusy {
                composer.showToast("Wait for Conductor to finish or press Ctrl+C before starting a new conversation.")
                return
            }
            if nextPrompt != nil, !composer.state.startupError.isEmpty {
                composer.showToast("Fix the startup error before starting a new conversation.")
                return
            }
            if let nextPrompt {
                composer.resetConversationAndSubmit(nextPrompt)
            } else {
                composer.sendSessionCommand("/new")
            }
            composer.focus()
            return
        }
        PCodeConductor.saveSessionID(nil, forProfile: profileID)
        let fresh = ensureConductorPane()
        if let nextPrompt {
            _ = fresh.composer?.submitPrompt(nextPrompt)
        }
    }

    @MainActor
    func submitConductorPrompt(_ prompt: String, forProject projectPath: String? = nil) {
        if let projectPath, !projectPath.isEmpty {
            openConductor(forProject: projectPath)
        } else if !showingConductor && !isConductorPoppedOut {
            showConductor()
        }
        if let pendingID = resources.conductorPendingStopSessionID {
            let generation = resources.conductorProfileSwitchGeneration
            resources.conductorStopWaiters[pendingID, default: []].append { [weak self] in
                guard let self, self.resources.conductorProfileSwitchGeneration == generation,
                      let pane = self.conductorPane
                else { return }
                _ = pane.composer?.submitPrompt(prompt)
                pane.composer?.focus()
            }
            return
        }
        let pane = ensureConductorPane()
        _ = pane.composer?.submitPrompt(prompt)
        pane.composer?.focus()
    }

    /// Ask Conductor to inspect Inbox sessions and report which are actually done vs need attention.
    @MainActor
    func summarizeInbox(projectName: String? = nil, projectPath: String? = nil) {
        submitConductorPrompt(
            PCodeConductor.summarizeInboxPrompt(projectName: projectName),
            forProject: projectPath
        )
    }

    // MARK: Session Attention & Notifications (`notify_user`)

    private func showTraffic(_ event: PCodeSessionTraffic) {
        let cues = event.cues(now: Date())
        guard let expires = cues.values.first?.expires else { return }
        trafficCues.merge(cues) { old, new in old.expires > new.expires ? old : new }
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, expires.timeIntervalSinceNow)) { [weak self] in
            guard let self else { return }
            // A newer exchange may have reused either endpoint.
            self.trafficCues = self.trafficCues.filter { $0.value.expires > expires }
        }
    }

    private func resolveAlerts(sessionID: String, kinds: Set<String>) {
        MainActor.assumeIsolated {
            for event in notificationWatcher.history where event.sessionID == sessionID && kinds.contains(event.kind)
                && !notificationWatcher.resolvedIDs.contains(event.id) {
                notificationWatcher.resolve(sessionID: sessionID, id: event.id)
            }
        }
    }

    @discardableResult
    private func announceTransition(sessionID: String, title: String, kind: String) -> Bool {
        if kind == "completed" { workMonitor.settled(sessionID, in: self) }
        guard !sessionID.isEmpty, notificationWatcher.isViewingSession?(sessionID) != true,
              sessionAttention[sessionID] == nil,
              Date().timeIntervalSince(resources.liveAttentionReceivedAt[sessionID] ?? .distantPast) > 2.5,
              // The host writes attention.json before the watcher sees the explicit request.
              PCodeSessionAttention.load(sessionID: sessionID) == nil else { return false }
        let message: String
        switch kind {
        case "approval": message = "Waiting for your input."
        case "failed": message = "The turn failed."
        default: message = "The turn finished."
        }
        let event = PCodeSessionAttention(
            id: UUID().uuidString, sessionID: sessionID, kind: kind, message: message,
            workspace: historyByID[sessionID]?.workspace ?? "", title: title,
            createdAt: ISO8601DateFormatter().string(from: Date()))
        MainActor.assumeIsolated { notificationWatcher.deliver(event) }
        return true
    }

    func attention(for sessionID: String?) -> PCodeSessionAttention? {
        guard let sessionID, !sessionID.isEmpty else { return nil }
        return sessionAttention[sessionID]
    }

    @MainActor
    func handleNotificationEvent(_ event: PCodeSessionAttention) {
        guard !event.sessionID.isEmpty else { return }
        if event.kind == "info" { resources.liveAttentionReceivedAt[event.sessionID] = Date() }
        if event.isPersistentAttention {
            resources.attentionGeneration &+= 1
            resources.dismissedAttentionIDs.removeValue(forKey: event.sessionID)
            resources.liveAttentionReceivedAt[event.sessionID] = Date()
            if sessionAttention[event.sessionID] != event {
                sessionAttention[event.sessionID] = event
            }
        }
    }

    @MainActor
    func dismissAttention(for sessionID: String) {
        guard !sessionID.isEmpty else { return }
        resources.attentionGeneration &+= 1
        if let existing = sessionAttention.removeValue(forKey: sessionID), !existing.id.isEmpty {
            resources.dismissedAttentionIDs[sessionID] = existing.id
        }
        resources.liveAttentionReceivedAt.removeValue(forKey: sessionID)
        // Single local unlink; deleting synchronously avoids racing an overlapping reloadHistory.
        if let dismissed = resources.dismissedAttentionIDs[sessionID],
           PCodeSessionAttention.load(sessionID: sessionID)?.id == dismissed {
            _ = PCodeSessionAttention.clear(sessionID: sessionID)
        }
    }

    @MainActor
    @discardableResult
    func openSessionFromNotification(
        sessionID: String,
        workspacePath: String = "",
        allowWorkspaceFallback: Bool = true,
        event: PCodeSessionAttention? = nil
    ) -> PCodeSessionPane? {
        guard !sessionID.isEmpty else { return allowWorkspaceFallback ? selectedPane : nil }
        let project = panes.first(where: { $0.sessionID == sessionID }).map { projectPath(for: $0) }
            ?? notificationInfo(sessionID: sessionID)?.normalizedProjectPath ?? ""
        let target = destination(for: sessionID, project: project)
        if target !== self {
            return target.openSessionFromNotification(
                sessionID: sessionID,
                workspacePath: workspacePath,
                allowWorkspaceFallback: allowWorkspaceFallback,
                event: event)
        }
        defer { if isConductorSplitOverlay { dismissConductor(recordHistory: false) } }
        if isGlobalBrowserFullWidth { dismissGlobalBrowser() }
        let openedPane: PCodeSessionPane?
        if let pane = panes.first(where: { $0.sessionID == sessionID }) {
            select(pane)
            openedPane = pane
        } else if let info = notificationInfo(sessionID: sessionID) {
            openedPane = open(info, select: true)
        } else if allowWorkspaceFallback, !workspacePath.isEmpty {
            let norm = Self.normalizePath(workspacePath)
            if let pane = panes.first(where: { self.projectPath(for: $0) == norm }) {
                select(pane)
                openedPane = pane
            } else {
                openedPane = nil
            }
        } else {
            openedPane = nil
        }
        if let pane = openedPane, let event, pane.sessionID == sessionID {
            applyNotificationViewModeRoute(event, to: pane)
        }
        return openedPane
    }

    /// Open a session from a review sheet, review notification, or past PR row, landing on Results.
    @MainActor
    @discardableResult
    func openSessionForReview(
        sessionID: String,
        allowWorkspaceFallback: Bool = false
    ) -> PCodeSessionPane? {
        guard let pane = openSessionFromNotification(
            sessionID: sessionID,
            allowWorkspaceFallback: allowWorkspaceFallback
        ) else { return nil }
        pane.openForReview()
        return pane
    }

    @MainActor
    private func applyNotificationViewModeRoute(_ event: PCodeSessionAttention, to pane: PCodeSessionPane) {
        switch event.kind {
        case "worker_question":
            pane.openForWorkerQuestion()
        case "question":
            pane.flushDeferredInspectorEvents()
            if let waitingWorker = pane.agentsStore.agents.first(where: {
                $0.isActive && !($0.pendingQuestion?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            }) {
                pane.openForWorkerQuestion(agentID: waitingWorker.id)
            }
        case "review":
            pane.openForReview()
        default:
            break
        }
    }

    private func notificationInfo(sessionID: String) -> PCodeSessionInfo? {
        if let info = historyByID[sessionID] ?? allHistory.first(where: { $0.id == sessionID }) { return info }
        if PCodeSessionAttention.isSafeSessionID(sessionID) {
            let sessionDir = PCodeSessionInfo.root.appendingPathComponent(sessionID, isDirectory: true)
            let infoURL = sessionDir.appendingPathComponent("session.json", isDirectory: false)
            if !PCodeSessionAttention.isSymlink(sessionDir),
               !PCodeSessionAttention.isSymlink(infoURL),
               let data = try? Data(contentsOf: infoURL),
               let info = try? JSONDecoder().decode(PCodeSessionInfo.self, from: data),
               info.id == sessionID
            {
                return info
            }
        }
        return nil
    }

    @MainActor
    @discardableResult
    private func replyToSessionAttention(_ event: PCodeSessionAttention, answer: String, inline: Bool) async -> Bool {
        let sessionID = event.sessionID
        guard !answer.isEmpty, !sessionID.isEmpty,
              let current = sessionAttention[sessionID], current.isPersistentAttention,
              current.id == event.id,
              PCodeSessionAttention.load(sessionID: sessionID)?.id == current.id else { return false }
        let existing = panes.first { $0.sessionID == sessionID }
        guard existing != nil || PCodeNativeComposer.enabled else { return false }
        guard let pane = existing ?? notificationInfo(sessionID: sessionID).flatMap({ open($0, select: false) }),
              pane.sessionID == sessionID else { return false }
        if let composer = pane.composer {
            // Never queue an answer behind a trust prompt or reconnect. A newly opened
            // pane can take a few seconds to attach, during which the question can change.
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while composer.connection == .starting && ContinuousClock.now < deadline {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return false }
            }
            guard composer.connection == .attached, pane.composer === composer,
                  panes.contains(where: { $0 === pane }), pane.sessionID == sessionID,
                  sessionAttention[sessionID]?.id == event.id,
                  PCodeSessionAttention.load(sessionID: sessionID)?.id == event.id else { return false }
            // Keep the composer's one-shot override for the user's next typed prompt.
            let accepted: Bool = await withCheckedContinuation { continuation in
                composer.request("submit", [answer, composer.sendMode]) { _, error in
                    continuation.resume(returning: error == nil)
                }
            }
            guard accepted else { return false }
            composer.noteUserSubmit()
        } else if inline, existing != nil, let surfaceModel = pane.surface?.surfaceModel {
            // Preserve inline chips for a live terminal. Raw keystrokes have no acceptance
            // signal, so never use them for a notification's background reply.
            surfaceModel.sendText(answer + "\r")
        } else {
            return false
        }
        if sessionAttention[sessionID]?.id == current.id { dismissAttention(for: sessionID) }
        return true
    }

    @MainActor
    func markAllSessionsReadFromConductor(projectPath: String? = nil) {
        var params: [String: Any] = ["all": true, "unread": false]
        if let projectPath, !projectPath.isEmpty {
            params["project_path"] = projectPath
        }
        let result = PCodeConductorWorkspaceRPC.handle(
            action: "mark_read",
            params: params,
            workspace: self
        )
        let count = (result["updated_count"] as? Int) ?? 0
        let msg = count == 0
            ? "No unread sessions."
            : "Marked \(count) session\(count == 1 ? "" : "s") read."
        conductorPane?.composer?.showToast(msg)
    }

    /// Apply a Conductor model or effort change made in Settings to a live Conductor session.
    @MainActor
    func applyConductorDefaults(model: String? = nil, effort: String? = nil) {
        guard let composer = resources.conductorPane?.composer else { return }
        if let model, !model.isEmpty {
            composer.selectModel(model)
        }
        if let effort, !effort.isEmpty {
            composer.setEffort(effort)
        }
    }

    @MainActor
    func teardownConductor() {
        resources.conductorPresenter?.releaseConductor()
        if let controller = conductorWindowController {
            conductorWindowController = nil
            controller.closeProgrammatically()
        }
        resources.conductorCancellable = nil
        resources.conductorProfileSwitchGeneration &+= 1
        resources.conductorPendingStopSessionID = nil
        resources.conductorStopWaiters.removeAll()
        resources.conductorStoppingSessionIDs.removeAll()
        showingConductor = false
        isConductorPoppedOut = false
        resources.conductorPane?.composer?.stop()
        conductorPane = nil
    }

    @MainActor
    func openBrowser(for pane: PCodeSessionPane) {
        if let owner = otherOwner(of: pane) {
            PCodeWorkspaceController.focus(owner)
            return owner.openBrowser(for: pane)
        }
        dismissDockedConductorIfNeeded()
        pane.browserPreviewID = nil
        select(pane)
        pane.inspectorState.openBrowser()
    }

    /// Reopen the sessions open at last quit, and every session a background
    /// host holds; if none reopen, stays on the inline project launcher.
    func restore() {
        // Not into a window that is quitting to restart (a Dock click while
        // its panes close): the relaunched app reopens them. Nor twice.
        guard !restarting, !resources.restoring else { return }
        resources.restoring = true
        resources.folderOrderSyncSuppressionDepth += 1
        hasRestored = true
        PCodeStartupTrace.mark("restore start")
        let saved = UserDefaults.standard.stringArray(forKey: Self.openKey) ?? []
        if UserDefaults.standard.object(forKey: Self.openBackupKey) == nil {
            UserDefaults.standard.set(saved, forKey: Self.openBackupKey)
        }
        let marked = Self.restartMarker()
        let selectedID = resources.spacePresentations[activeSpaceID]?.selection?.sessionID
            ?? UserDefaults.standard.string(forKey: Self.selectedKey)
        // Two things run at once: the history load (which fills the sidebar
        // as soon as it lands) and, off the main thread, the waits below.
        // The panes reopen when both are done.
        let steps = DispatchGroup()
        var loaded: [PCodeSessionInfo] = []
        steps.enter()
        reloadHistory { all in
            loaded = all
            steps.leave()
        }
        var ready: Set<String> = []
        var hosted: Set<String> = []
        var openElsewhere: Set<String> = []
        var liveHosts: [(id: String, pid: Int32, sessionID: String)] = []
        let savedHosts = Self.savedHostPanes()
        steps.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            // Sessions a Restart Pcode just moved may still be on their way
            // into their hosts.
            ready = PCodeSessionInfo.awaitRestarted(marked)
            PCodeStartupTrace.mark("restarted sessions awaited (\(marked.count))")
            // The panes launch next: without the login shell's env each runs
            // its own login shell to start pcode. Bounded; a slow shell
            // config falls back to that as before.
            PCodeWorkspaceMode.awaitLoginShellCache(timeout: 2)
            PCodeStartupTrace.mark("login-shell env awaited")
            // What `reopen` checks, read here rather than on the main thread.
            hosted = PCodeSessionInfo.hosted()
            openElsewhere = Set(saved.filter { !hosted.contains($0) && PCodeSessionInfo.isOpen($0) })
            if !savedHosts.isEmpty { liveHosts = PCodeSessionInfo.liveHostEntries() }
            steps.leave()
        }
        steps.notify(queue: .main) { [weak self] in
            guard let self else { return }
            self.resources.restoring = false
            Self.clearRestartMarker()
            let reopen: ([PCodeSessionInfo]) -> Void = { [weak self] all in
                PCodeStartupTrace.mark("history loaded (\(all.count) sessions)")
                // Even when a session was opened meanwhile (restore waits on the
                // login shell): `open` skips one already here, and `reopen`
                // leaves the user's choice selected.
                guard let self else { return }
                self.reopen(
                    saved: saved, marked: Set(marked), ready: ready, all: all, selectedID: selectedID,
                    hosted: hosted, openElsewhere: openElsewhere)
                self.reopenHostPanes(savedHosts, live: liveHosts)
                self.restorePresentations(legacySelectionID: selectedID)
                // Everything open is back: forget touches of sessions that no longer are.
                let open = self.openSessionIDs
                if self.resources.openTouched.keys.contains(where: { !open.contains($0) }) {
                    self.resources.openTouched = self.resources.openTouched.filter { open.contains($0.key) }
                }
                self.resources.folderOrderSyncSuppressionDepth = max(0, self.resources.folderOrderSyncSuppressionDepth - 1)
                self.syncFolderOrder()
                PCodeStartupTrace.mark("reopen done (\(self.panes.count) panes)")
            }
            // Restarted sessions' hosts registered during the wait: reload
            // to list them. Otherwise the load above is current enough.
            if marked.isEmpty {
                reopen(loaded)
            } else {
                self.reloadHistory(then: reopen)
            }
        }
    }

    /// Native-composer panes whose session had no id yet (no turn had run) are saved by
    /// their host instead, so a restart reattaches them rather than orphaning the host.
    private static let openHostsKey = "PCodeWorkspaceOpenHosts"

    struct SavedHostPane: Codable, Equatable {
        let hostID: String
        let directory: String
        let projectPath: String
    }

    static func savedHostPanes() -> [SavedHostPane] {
        guard let data = UserDefaults.standard.data(forKey: openHostsKey) else { return [] }
        return (try? JSONDecoder().decode([SavedHostPane].self, from: data)) ?? []
    }

    /// The saved host panes still worth reopening: native panes are on, their host is
    /// alive, and it holds no session that is open already.
    static func reopenableHostPanes(
        _ saved: [SavedHostPane], live: [(id: String, pid: Int32, sessionID: String)],
        openSessions: Set<String>, nativeEnabled: Bool
    ) -> [(pane: SavedHostPane, sessionID: String?)] {
        guard nativeEnabled else { return [] }
        return saved.compactMap { pane in
            guard PCode.valid(pane.hostID, length: 8...8, hex: true),
                  let entry = live.first(where: { $0.id == pane.hostID }) else { return nil }
            if !entry.sessionID.isEmpty, openSessions.contains(entry.sessionID) { return nil }
            return (pane, entry.sessionID.isEmpty ? nil : entry.sessionID)
        }
    }

    private func reopenHostPanes(_ saved: [SavedHostPane], live: [(id: String, pid: Int32, sessionID: String)]) {
        let reopenable = Self.reopenableHostPanes(
            saved, live: live, openSessions: Set(panes.compactMap(\.sessionID)),
            nativeEnabled: PCodeNativeComposer.enabled)
        for (savedPane, sessionID) in reopenable {
            let pane = makeNativePane(
                directory: savedPane.directory, projectPath: savedPane.projectPath,
                sessionID: sessionID, existingHostID: savedPane.hostID)
            adopt(pane)
            panes.append(pane)
        }
        if !reopenable.isEmpty {
            saveOpen()
            if presentedSpaceID == nil, window == nil, selected == nil, let first = panes.first { select(first) }
        }
    }

    /// True once initial startup restore has run (so later Dock clicks don't force-reopen closed hosts).
    private(set) var hasRestored: Bool {
        get { resources.hasRestored }
        set { resources.hasRestored = newValue }
    }

    private func reopen(
        saved: [String], marked: Set<String>, ready: Set<String>,
        all: [PCodeSessionInfo], selectedID: String?,
        hosted: Set<String>, openElsewhere: Set<String>
    ) {
        let infos = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let requested = Set(presentations.flatMap { workspace -> [String] in
            guard let state = resources.spacePresentations[workspace.activeSpaceID] else { return [] }
            return state.sessionIDs
        })
        // Any session a host holds (`hosted`), even one a terminal is attached
        // to as well: `pcode -c` attaches to the host, and the window shows them all.
        let extra = all.map(\.id).filter { hosted.contains($0) && !saved.contains($0) }
        // Stale ones don't come back: they stay in recents (`expiredOpenIDs`). Never the
        // shown session, nor one a host holds or a restart just moved.
        let expired = Self.expiredOpenIDs(
            saved.compactMap { infos[$0] }.filter { !hosted.contains($0.id) && !marked.contains($0.id) && $0.id != selectedID && !requested.contains($0.id) },
            touched: resources.openTouched, unseen: unseenIDs, now: Date())
        var asleep: [PCodeSessionInfo] = []
        for id in saved + extra where !expired.contains(id) {
            guard let info = infos[id] else { continue }
            // Not one open in another process (a terminal, another window)
            // without a host: that would start a copy of it here instead.
            // A restarted one may have been seen ready before its host
            // registered.
            let openable = hosted.contains(id) || (marked.contains(id) ? ready.contains(id) : !openElsewhere.contains(id))
            guard openable else { continue }
            // Lazy restore: only the shown session, and those whose host is
            // running anyway, start now; the rest wait to be selected.
            if Self.lazyRestore, id != selectedID, !requested.contains(id), !hosted.contains(id), !marked.contains(id) {
                if !openSessionIDs.contains(id) { asleep.append(info) }
            } else {
                open(info, select: false)
            }
        }
        if !asleep.isEmpty { dormant += asleep }
        if !expired.isEmpty {
            NSLog("pcode: left %d expired open session(s) in recents", expired.count)
            saveOpen()
        }
        // Selection is restored per presentation after host-only panes are back.
    }

    /// Reload the saved sessions off the main thread; only the newest load lands,
    /// and any callbacks queued by superseded loads still run once it completes.
    func reloadHistory(then done: (([PCodeSessionInfo]) -> Void)? = nil) {
        if let sharedOwner { return sharedOwner.reloadHistory(then: done) }
        if let done { resources.pendingHistoryCallbacks.append(done) }
        resources.lastHistoryReload = Date()
        resources.historyGeneration += 1
        let generation = resources.historyGeneration
        let attnGen = resources.attentionGeneration
        let unseen = unseenIDs
        let starred = starredSessionIDs
        let asleep = Set(dormant.map(\.id))
        let tracked = unseen.union(starred).union(asleep)
            .union(acknowledgedFailures.keys)
            .union(resources.lastSeenTurns.keys)
            .union(resources.stoppedUnseenAbsorbed.keys)
            .union(resources.hostUnseenDismissed.keys)
        DispatchQueue.global(qos: .userInitiated).async {
            let hosted = PCodeSessionInfo.hosted()
            let split = PCodeSessionInfo.loadSplit(hosted: hosted)
            let all = split.listed.filter { !PCodeConductor.isConductorSession($0) }
            let archived = split.archived.filter { !PCodeConductor.isConductorSession($0) }
            // Probe `.lock` only for the handful of sessions whose `session.json` says "running"
            // without a live host (e.g. a plain CLI `pcode` in a terminal vs. a crashed process).
            let lockedRunning = Set(
                all.lazy
                    .filter { $0.status == "running" && !hosted.contains($0.id) }
                    .filter { PCodeSessionInfo.isOpen($0.id) }
                    .map(\.id)
            )
            let stoppedEntries = PCodeHostStatus.stoppedUnseenEntries()
            let attentionMap = PCodeSessionAttention.loadBatch(sessionIDs: all.map(\.id))
            // Sessions deleted outside the app (no directory left at all).
            // String paths: `URL.appendingPathComponent` stats each one to guess a directory hint.
            let rootPath = PCodeSessionInfo.root.path
            let base = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
            let gone = tracked.filter {
                !FileManager.default.fileExists(atPath: base + $0)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, generation == self.resources.historyGeneration else { return }
                if all != self.allHistory { self.allHistory = all }
                var mergedAttention = attentionMap.filter { sid, attn in
                    self.resources.dismissedAttentionIDs[sid] != attn.id
                }
                if attnGen != self.resources.attentionGeneration {
                    // Preserve any live kqueue notifications received while reloadHistory was scanning.
                    for (sid, liveAttn) in self.sessionAttention {
                        if self.resources.dismissedAttentionIDs[sid] != liveAttn.id {
                            mergedAttention[sid] = liveAttn
                        }
                    }
                }
                // Drop dismissed IDs once disk no longer reports them.
                for (sid, dismissedID) in self.resources.dismissedAttentionIDs where attentionMap[sid]?.id != dismissedID {
                    self.resources.dismissedAttentionIDs.removeValue(forKey: sid)
                }
                if mergedAttention != self.sessionAttention { self.sessionAttention = mergedAttention }
                if archived != self.archivedHistory { self.archivedHistory = archived }
                // Archived elsewhere (CLI, /resume) while dormant here: it leaves the sidebar too.
                let archivedIDs = Set(archived.map(\.id))
                if self.dormant.contains(where: { archivedIDs.contains($0.id) }) {
                    self.dormant.removeAll { archivedIDs.contains($0.id) }
                    self.saveOpen()
                }
                self.resources.hostedAtLastLoad = hosted
                if lockedRunning != self.lockedRunningIDs { self.lockedRunningIDs = lockedRunning }
                if !gone.isEmpty {
                    // Only assign what loses an entry: a no-op write to a published property still publishes.
                    if let kept = Self.pruning(self.unseenIDs, gone: gone) { self.unseenIDs = kept }
                    if let kept = Self.pruning(self.resources.lastSeenPositions, gone: gone) { self.resources.lastSeenPositions = kept }
                    if let kept = Self.pruning(self.resources.lastSeenTurns, gone: gone) { self.resources.lastSeenTurns = kept }
                    if let kept = Self.pruning(self.resources.stoppedUnseenAbsorbed, gone: gone) { self.resources.stoppedUnseenAbsorbed = kept }
                    if let kept = Self.pruning(self.resources.hostUnseenDismissed, gone: gone) { self.resources.hostUnseenDismissed = kept }
                    if let kept = Self.pruning(self.acknowledgedFailures, gone: gone) { self.acknowledgedFailures = kept }
                    if let kept = Self.pruning(self.starredSessionIDs, gone: gone) { self.starredSessionIDs = kept }
                    if self.dormant.contains(where: { gone.contains($0.id) }) {
                        self.dormant.removeAll { gone.contains($0.id) }
                        self.saveOpen()
                    }
                }
                // First launch with disk-derived failure indicators (and one-time upgrade for
                // pre-existing installs that seeded listed sessions before archived ones):
                // acknowledge pre-existing old failures so historical sessions don't flood
                // the sidebar red or light up inconsistently on unarchive.
                if !self.resources.failuresSeeded || !self.resources.archivedFailuresSeeded {
                    let seeded = PCodeSidebarStatus.applyFailureSeeding(
                        listed: all,
                        archived: archived,
                        hosted: hosted,
                        hostStatuses: self.allHostStatuses,
                        lockedRunning: lockedRunning,
                        failuresSeeded: self.resources.failuresSeeded,
                        archivedFailuresSeeded: self.resources.archivedFailuresSeeded,
                        existing: self.acknowledgedFailures)
                    if seeded.acknowledged != self.acknowledgedFailures {
                        self.acknowledgedFailures = seeded.acknowledged
                    }
                    self.resources.failuresSeeded = seeded.failuresSeeded
                    self.resources.archivedFailuresSeeded = seeded.archivedFailuresSeeded
                }
                // Reconcile unread state from persisted turn counts and remembered stopped hosts.
                let viewedID = self.presentations.lazy.compactMap { workspace in
                    workspace.selectedPane.flatMap { workspace.isViewed($0) ? $0.sessionID : nil }
                }.first
                let reconciled = PCodeUnread.reconcileTurnCounts(
                    sessions: all.map { ($0.id, $0.turns) },
                    lastSeenTurns: self.resources.lastSeenTurns,
                    seeded: self.resources.lastSeenTurnsSeeded,
                    currentUnseen: self.unseenIDs,
                    viewedSessionID: viewedID,
                    stoppedUnseen: stoppedEntries.mapValues(\.updated),
                    stoppedAbsorbed: self.resources.stoppedUnseenAbsorbed,
                    stoppedUnseenTokens: stoppedEntries.compactMapValues(\.hostUnseenToken),
                    dismissedHostTokens: self.resources.hostUnseenDismissed)
                self.resources.lastSeenTurns = reconciled.lastSeenTurns
                self.resources.stoppedUnseenAbsorbed = reconciled.stoppedAbsorbed
                self.resources.hostUnseenDismissed = reconciled.dismissedHostTokens
                if !self.resources.lastSeenTurnsSeeded { self.resources.lastSeenTurnsSeeded = true }
                if !reconciled.newlyUnseen.isEmpty {
                    for id in reconciled.newlyUnseen {
                        if let pane = self.panes.first(where: { $0.sessionID == id }) {
                            self.presentation(for: pane).markUnseen(pane)
                        } else {
                            self.resources.hostUnseenDismissed[id] = nil
                            self.unseenIDs.insert(id)
                        }
                    }
                }
                self.publishHistory()
                self.syncWatchedTaskProjects()
                if Self.firesSchedules, !self.schedulesByProject.isEmpty {
                    self.archiveSettledScheduleRuns()
                }
                PCodeStartupTrace.mark("sidebar history set", once: true)
                let callbacks = self.resources.pendingHistoryCallbacks
                self.resources.pendingHistoryCallbacks.removeAll()
                callbacks.forEach { $0(all) }
            }
        }
    }

    /// `ids` without the `gone` ones, or nil when none of them is gone.
    static func pruning(_ ids: Set<String>, gone: Set<String>) -> Set<String>? {
        ids.isDisjoint(with: gone) ? nil : ids.subtracting(gone)
    }

    /// `entries` without the `gone` keys, or nil when none of them is gone.
    static func pruning<Value>(_ entries: [String: Value], gone: Set<String>) -> [String: Value]? {
        entries.keys.contains(where: gone.contains) ? entries.filter { !gone.contains($0.key) } : nil
    }

    /// Reload history shortly, folding in every request until then: at launch
    /// each restored pane reports its session and host, one reload apiece.
    func scheduleHistoryReload() {
        if let sharedOwner { return sharedOwner.scheduleHistoryReload() }
        guard resources.historyReloadWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.resources.historyReloadWork = nil
            self.reloadHistory()
        }
        resources.historyReloadWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.historyReloadCoalesce, execute: work)
    }

    private static let historyReloadCoalesce: TimeInterval = 0.25


    /// Recent sessions a folder shows before "Show more…".
    static let initialRecentLimit = 5
    /// How many more each "Show more…" click reveals.
    static let recentPageSize = 50

    /// Unseen, running, and unacknowledged-failed sessions always show, so their
    /// folder's indicators always have a row to point at.
    private var requiredHistoryIDs: Set<String> {
        // A hosted session with no turn is listed only because it is hosted;
        // others are open, detached (`detachedHostStatuses`), or plain recents.
        let open = openSessionIDs
        let hostedOnly = allHistory.lazy.filter { $0.turns == 0 && self.resources.hostedAtLastLoad.contains($0.id) }.map(\.id)
        let activeDisk = activeDiskSessionIDs(open: open)
        return starredSessionIDs
            .union(unseenIDs)
            .union(open)
            .union(detachedHostStatuses.keys)
            .union(hostedOnly)
            .union(activeDisk)
            .union(resources.actionableReviewIDs)
    }

    /// Re-slice `allHistory` into `history` (in memory, no disk), publishing
    /// only what changed: the usual periodic reload doesn't redraw the sidebar.
    private func publishHistory() {
        let keep = requiredHistoryIDs
        // A Stable project window and a Recent window can coexist. Derive both
        // pages from the same global snapshot, regardless of who refreshed it.
        let stableIDs = resources.stableSessionOrder.page(
            history: historyByID, keep: keep, pinned: starredSessionIDs,
            limits: recentLimits, defaultLimit: Self.initialRecentLimit)
        let stable = Self.sliceHistory(allHistory, keep: stableIDs, recentLimits: [:], defaultLimit: 0)
        if stable.sessions != resources.stableHistory { resources.stableHistory = stable.sessions }
        if stable.remaining != resources.stableRemaining { resources.stableRemaining = stable.remaining }
        publishRecentHistory(keep: keep)
        syncActivityTracker()
        syncFolderOrder()
    }

    /// Changing Space membership only affects cross-project pages, not Stable
    /// ordering, activity, or folder discovery.
    func refreshScopedHistory() {
        guard sidebarHistoryLimit > 0, !allHistory.isEmpty else { return }
        publishRecentHistory(keep: requiredHistoryIDs)
    }

    private func publishRecentHistory(keep: Set<String>) {
        let pages = presentations.filter { $0.sidebarHistoryLimit > 0 }.map {
            (limit: $0.sidebarHistoryLimit, scope: $0.activeSpace.projectScope)
        }
        let slice = Self.sliceHistory(
            allHistory, keep: keep, recentLimits: recentLimits, defaultLimit: Self.initialRecentLimit,
            pages: pages, hidden: hiddenFolders)
        if slice.sessions != history { history = slice.sessions }
        if slice.remaining != remainingRecentCounts { remainingRecentCounts = slice.remaining }
    }

    /// Saved sessions whose `session.json` (with held locks and acknowledgments) reads as
    /// failed, running or waiting, which `publishHistory` keeps listed. Hosts are left out:
    /// every hosted session is kept anyway, open or detached, so the result depends only on
    /// what bumps `resources.activeDiskGeneration`, and is reused until that changes.
    private func activeDiskSessionIDs(open: Set<String>) -> Set<String> {
        let base: Set<String>
        if let memo = resources.activeDiskMemo, memo.generation == resources.activeDiskGeneration {
            base = memo.ids
        } else {
            var ids = Set<String>()
            for info in allHistory {
                let res = PCodeSidebarStatus.resolve(
                    host: nil,
                    info: info,
                    isLockHeld: lockedRunningIDs.contains(info.id),
                    acknowledgedToken: acknowledgedFailures[info.id])
                if res.activity == .failed || res.activity == .running || res.activity == .waiting {
                    ids.insert(info.id)
                }
            }
            resources.activeDiskMemo = (resources.activeDiskGeneration, ids)
            base = ids
        }
        var result = base
        // Hosted sessions neither open nor yet in `detachedHostStatuses` (a pane that just
        // switched sessions, before the detached set is synced): host status overrides disk
        // status in both directions (active inserts, settled removes).
        for (id, host) in allHostStatuses where !open.contains(id) && detachedHostStatuses[id] == nil {
            guard let info = historyByID[id] else { continue }
            let res = PCodeSidebarStatus.resolve(
                host: host,
                info: info,
                isLockHeld: lockedRunningIDs.contains(id),
                acknowledgedToken: acknowledgedFailures[id])
            if res.activity == .failed || res.activity == .running || res.activity == .waiting {
                result.insert(id)
            } else {
                result.remove(id)
            }
        }
        return result
    }

    /// Reconcile per-row running/waiting entry timestamps so the conveyor-belt sections
    /// preserve start order across host heartbeats and history reloads.
    private func syncActivityTracker() {
        var entries: [(key: String, activity: PCodeSessionPane.Activity, fallbackDate: Date?)] = []
        entries.reserveCapacity(panes.count + dormant.count + detachedHostStatuses.count)
        for pane in panes {
            let row = PCodeSidebarRow.pane(pane)
            entries.append((row.key, activity(for: row), nil))
        }
        for info in dormant {
            let row = PCodeSidebarRow.dormant(info)
            entries.append((row.key, activity(for: row), nil))
        }
        for (id, host) in detachedHostStatuses {
            let saved = historyByID[id]
            let res = PCodeSidebarStatus.resolve(
                host: host,
                info: saved,
                isLockHeld: lockedRunningIDs.contains(id),
                acknowledgedToken: acknowledgedFailures[id])
            let fallback = host.updated > 0 ? Date(timeIntervalSince1970: host.updated) : nil
            entries.append((PCodeUnread.key(sessionID: id, paneID: nil), res.activity, fallback))
        }
        for id in lockedRunningIDs where !openSessionIDs.contains(id) && detachedHostStatuses[id] == nil {
            entries.append((PCodeUnread.key(sessionID: id, paneID: nil), .running, nil))
        }
        resources.activityTracker.sync(activities: entries)
        for workspace in presentations {
            workspace.captureSelectedPosition()
            workspace.pruneExpandedActiveForkParents()
        }
        syncKeepAwake()
    }

    /// True when any pane, Conductor, detached host, or CLI session currently has active work.
    var hasActiveRunningSession: Bool {
        if resources.conductorPane?.activity == .running { return true }
        if panes.contains(where: { activity(for: .pane($0)) == .running }) { return true }
        if dormant.contains(where: { activity(for: .dormant($0)) == .running }) { return true }
        if detachedHostStatuses.values.contains(where: { $0.isWorking && !$0.waitingForUser }) { return true }
        if !lockedRunningIDs.isEmpty { return true }
        return false
    }

    private func syncKeepAwake() {
        let working = hasActiveRunningSession
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                PCodeKeepAwake.shared.setWorkspaceWorking(working)
            }
        } else {
            DispatchQueue.main.async {
                PCodeKeepAwake.shared.setWorkspaceWorking(working)
            }
        }
    }

    /// Of `all` (newest first), every session in `keep` plus each project's
    /// newest `recentLimits[project]` (else `defaultLimit`) others, in order,
    /// plus the union of each window's page of visible non-kept rows.
    /// Return the exact count of the others left out per project.
    static func sliceHistory(
        _ all: [PCodeSessionInfo], keep: Set<String>, recentLimits: [String: Int], defaultLimit: Int,
        pages: [(limit: Int, scope: PCodeProjectScope)] = [], hidden: Set<String> = []
    ) -> (sessions: [PCodeSessionInfo], remaining: [String: Int]) {
        var budgets = pages.map(\.limit)
        var eligible: [String: [Int]] = [:]
        func takePageSlot(_ project: String) -> Bool {
            guard budgets.contains(where: { $0 > 0 }), !hidden.contains(project) else { return false }
            if eligible[project] == nil {
                // Resolve profile rules at most once per project, even across windows.
                lazy var profile = MainActor.assumeIsolated { PCodeProfileStore.shared.profile(forProject: project).id }
                eligible[project] = pages.indices.filter { index in
                    budgets[index] > 0 && pages[index].scope.includesProject(project) { _ in profile }
                }
            }
            var included = false
            for index in eligible[project, default: []] where budgets[index] > 0 {
                budgets[index] -= 1
                included = true
            }
            return included
        }
        var sessions: [PCodeSessionInfo] = []
        var shown: [String: Int] = [:]
        var remaining: [String: Int] = [:]
        for info in all {
            if keep.contains(info.id) {
                sessions.append(info)
                continue
            }
            let project = info.normalizedProjectPath
            let count = shown[project, default: 0]
            if takePageSlot(project) || count < (recentLimits[project] ?? defaultLimit) {
                shown[project] = count + 1
                sessions.append(info)
            } else {
                remaining[project, default: 0] += 1
            }
        }
        return (sessions, remaining)
    }

    @Published private var idleHistoryLimit = PCodeSidebarPreview.limit
    @Published private var recentHistoryLimit = PCodeWorkspace.recentPageSize

    var sidebarHistoryLimit: Int {
        switch sidebarGroupMode {
        case .project: return 0
        case .status: return idleHistoryLimit
        case .none: return recentHistoryLimit
        }
    }

    var olderSidebarCount: Int {
        remainingRecentCounts.reduce(0) { total, entry in
            total + (hiddenFolders.contains(entry.key) || !includesProject(entry.key) ? 0 : entry.value)
        }
    }

    func showOlderSidebarSessions() {
        switch sidebarGroupMode {
        case .project: return
        case .status: idleHistoryLimit += Self.recentPageSize
        case .none: recentHistoryLimit += Self.recentPageSize
        }
        publishHistory()
    }

    func resetSidebarHistory() {
        idleHistoryLimit = PCodeSidebarPreview.limit
        publishHistory()
    }

    /// "Show more…": reveal the next page of a folder's recent sessions.
    func showMoreRecent(_ path: String) {
        let limit = recentLimits[path] ?? Self.initialRecentLimit
        if sidebarGroupMode == .project && sidebarSortMode == .stable {
            let next = resources.stableSessionOrder.nextLimit(
                in: path, history: historyByID, visible: Set(resources.stableHistory.map(\.id)),
                pinned: starredSessionIDs, pageSize: Self.recentPageSize)
            recentLimits[path] = max(next, limit + Self.recentPageSize)
        } else {
            recentLimits[path] = limit + Self.recentPageSize
        }
    }

    /// Folders explicitly added to the sidebar (may have no sessions yet).
    var pinnedFolders: [String] {
        get { resources.pinnedFolders }
        set {
            resources.pinnedFolders = newValue
            UserDefaults.standard.set(pinnedFolders, forKey: Self.pinnedKey)
            syncFolderOrder()
        }
    }
    /// Folders the user hid from the sidebar (never deletes sessions on disk).
    var hiddenFolders: Set<String> {
        get { resources.hiddenFolders }
        set {
            let oldValue = resources.hiddenFolders
            resources.hiddenFolders = newValue
            guard hiddenFolders != oldValue else { return }
            UserDefaults.standard.set(Array(hiddenFolders), forKey: Self.hiddenKey)
            publishHistory() // Refill the global page and sync folder order.
        }
    }
    private(set) var folderOrder: [String] {
        get { resources.folderOrder }
        set {
            if newValue != resources.folderOrder {
                resources.folderOrder = newValue
                UserDefaults.standard.set(newValue, forKey: PCodeFolderOrdering.orderKey)
            }
        }
    }

    private func withDeferredFolderOrderSync<T>(_ body: () -> T) -> T {
        resources.folderOrderSyncSuppressionDepth += 1
        defer {
            resources.folderOrderSyncSuppressionDepth = max(0, resources.folderOrderSyncSuppressionDepth - 1)
            syncFolderOrder()
        }
        return body()
    }
    /// Collapsed project folders in the sidebar.
    @Published var collapsedFolders: Set<String> = Set(
        (UserDefaults.standard.stringArray(forKey: PCodeWorkspace.collapsedKey) ?? []).map(PCodeWorkspace.normalizePath)
    ) {
        didSet { UserDefaults.standard.set(Array(collapsedFolders), forKey: Self.collapsedKey) }
    }
    /// Parent session IDs whose nested forks are currently collapsed in Idle / Classic mode.
    @Published var collapsedForkParents: Set<String> = []
    /// Parent session IDs whose quiet/idle forks have been explicitly expanded while the
    /// family is in an active status section (`Inbox` / `Running`).
    @Published var expandedActiveForkParents: Set<String> = []
    /// Per folder, how many recent sessions to show once the user clicked
    /// "Show more…" (`initialRecentLimit` otherwise); collapsing resets it.
    private(set) var recentLimits: [String: Int] {
        get { resources.recentLimits }
        set {
            let oldValue = resources.recentLimits
            resources.recentLimits = newValue
            if recentLimits != oldValue { publishHistory() }
        }
    }
    /// Starred session IDs (always float to the top of their folder).
    private(set) var starredSessionIDs: Set<String> {
        get { resources.starredSessionIDs }
        set {
            let oldValue = resources.starredSessionIDs
            resources.starredSessionIDs = newValue
            if starredSessionIDs != oldValue {
                UserDefaults.standard.set(Array(starredSessionIDs), forKey: Self.starredKey)
                publishHistory()
            }
        }
    }
    /// User-dragged heights for folder sections (nil = auto-fit).
    @Published private(set) var folderHeights: [String: CGFloat] = {
        guard let stored = UserDefaults.standard.dictionary(forKey: PCodeWorkspace.folderHeightsKey) as? [String: Double] else {
            return [:]
        }
        var result: [String: CGFloat] = [:]
        for (path, value) in stored where value > 0 {
            result[PCodeWorkspace.normalizePath(path)] = PCodeSidebarLayout.clampedFolderHeight(CGFloat(value))
        }
        return result
    }() {
        didSet {
            if folderHeights != oldValue {
                let raw = folderHeights.mapValues { Double($0) }
                UserDefaults.standard.set(raw, forKey: Self.folderHeightsKey)
            }
        }
    }
    /// Whether the ⌘⇧N floating Command Center overlay is open (used when a session pane is active).
    @Published var showingDirectoryPicker = false
    /// Incremented to focus the inline project launcher when no session pane is open.
    @Published var launcherFocusTrigger = 0

    /// Saved sidebar width in points (clamped at layout time to the current window width).
    @Published var sidebarWidth: CGFloat = {
        let stored = UserDefaults.standard.double(forKey: PCodeWorkspace.sidebarWidthKey)
        return stored > 0
            ? PCodeSidebarLayout.clampedWidth(CGFloat(stored), totalWidth: 0)
            : PCodeSidebarLayout.defaultWidth
    }() {
        didSet { UserDefaults.standard.set(Double(sidebarWidth), forKey: Self.sidebarWidthKey) }
    }

    /// The auto-hiding sidebar's state and hover timers, observed on its own (`PCodeSidebarAutoHide`).
    let sidebar = PCodeSidebarAutoHide()

    private static let pinnedKey = "PCodeWorkspacePinnedFolders"
    private static let hiddenKey = "PCodeWorkspaceHiddenFolders"
    private static let collapsedKey = "PCodeWorkspaceCollapsedFolders"
    private static let starredKey = "PCodeWorkspaceStarredSessions"
    private static let folderHeightsKey = "PCodeWorkspaceFolderHeights"
    private static let sidebarWidthKey = "PCodeWorkspaceSidebarWidth"
    private static let sidebarSortModeKey = "PCodeWorkspaceSidebarSortMode"
    /// Named for the old Flat List / Project Folders setting; `PCodeSidebarGroupMode` keeps its values.
    private static let sidebarGroupModeKey = "PCodeWorkspaceSidebarLayoutMode"

    func setSidebarGroupMode(_ mode: PCodeSidebarGroupMode) {
        guard sidebarGroupMode != mode else { return }
        peek.clearHoverAndUnpinned()
        sidebarGroupMode = mode
    }

    func setSidebarSortMode(_ mode: PCodeSidebarSortMode) {
        guard sidebarSortMode != mode else { return }
        peek.clearHoverAndUnpinned()
        if mode != .byStatus {
            expandedActiveForkParents.removeAll()
        }
        sidebarSortMode = mode
    }

    func isStarred(_ sessionID: String?) -> Bool {
        guard let sessionID, !sessionID.isEmpty else { return false }
        return starredSessionIDs.contains(sessionID)
    }

    func toggleStar(_ sessionID: String) {
        guard !sessionID.isEmpty else { return }
        setStarred(!starredSessionIDs.contains(sessionID), sessionID: sessionID)
    }

    func setStarred(_ starred: Bool, sessionID: String) {
        guard !sessionID.isEmpty else { return }
        // The row moves between ForEach blocks, so SwiftUI may never send it hover(false).
        peek.clearHover(sessionID: sessionID)
        if selectedPane?.sessionID == sessionID { statusGroupSticky = nil }
        if starred {
            starredSessionIDs.insert(sessionID)
        } else {
            starredSessionIDs.remove(sessionID)
        }
    }

    func setFolderHeight(_ height: CGFloat, maxHeight: CGFloat? = nil, for path: String) {
        let normalized = Self.normalizePath(path)
        let clamped = PCodeSidebarLayout.clampedFolderHeight(height, maxHeight: maxHeight)
        guard folderHeights[normalized] != clamped else { return }
        folderHeights[normalized] = clamped
    }

    func resetFolderHeight(for path: String) {
        let normalized = Self.normalizePath(path)
        guard folderHeights[normalized] != nil else { return }
        folderHeights.removeValue(forKey: normalized)
    }

    func effectiveSidebarWidth(in totalWidth: CGFloat) -> CGFloat {
        PCodeSidebarLayout.clampedWidth(sidebarWidth, totalWidth: totalWidth)
    }

    func resetSidebarWidth() {
        sidebarWidth = PCodeSidebarLayout.defaultWidth
    }

    /// Canonical project path for an open pane (uses `session.json`'s `project` once loaded).
    func projectPath(for pane: PCodeSessionPane) -> String {
        info(for: pane)?.normalizedProjectPath ?? pane.projectPath
    }

    /// Collect visible folders in discovery order, regardless of session activity.
    static func folderCandidates(
        panes: [PCodeSessionPane],
        projectPathForPane: (PCodeSessionPane) -> String,
        history: [PCodeSessionInfo],
        detachedHostStatuses: [String: PCodeHostStatus],
        pinnedFolders: [String],
        hiddenFolders: Set<String>,
        starredSessionIDs: Set<String> = [],
        dormant: [PCodeSessionInfo] = []
    ) -> [String] {
        let openIDs = Set(panes.compactMap(\.sessionID)).union(dormant.map(\.id))
        var paths: [String] = []
        var seen: Set<String> = []
        func register(_ path: String) {
            if seen.insert(path).inserted { paths.append(path) }
        }
        for path in pinnedFolders where !hiddenFolders.contains(path) { register(path) }
        for info in history where !openIDs.contains(info.id) {
            let project = info.normalizedProjectPath
            guard !hiddenFolders.contains(project) || starredSessionIDs.contains(info.id)
                || detachedHostStatuses[info.id] != nil else { continue }
            register(project)
        }
        for pane in panes { register(projectPathForPane(pane)) }
        for info in dormant { register(info.normalizedProjectPath) }
        return paths
    }

    /// Keep remembered slots even while a folder is absent during a history refresh.
    private func syncFolderOrder() {
        guard hasRestored, resources.folderOrderSyncSuppressionDepth == 0 else { return }
        if UserDefaults.standard.object(forKey: PCodeFolderOrdering.orderKey) == nil {
            let active = Set(buildProjectGroupsNow().filter(\.isActive).map(\.path))
            folderOrder = PCodeFolderOrdering.load(activePaths: active)
        }
        let candidates = Self.folderCandidates(
            panes: panes,
            projectPathForPane: { projectPath(for: $0) },
            history: history,
            detachedHostStatuses: detachedHostStatuses,
            pinnedFolders: pinnedFolders,
            hiddenFolders: hiddenFolders,
            starredSessionIDs: starredSessionIDs,
            dormant: dormant.map { historyByID[$0.id] ?? $0 }
        )
        let order = PCodeFolderOrdering.normalize(folderOrder + candidates)
        if folderOrder != order { folderOrder = order }
    }

    @discardableResult
    func moveFolder(_ path: String, relativeTo targetPath: String, edge: PCodeFolderDropEdge) -> Bool {
        let order = PCodeFolderOrdering.move(
            path, relativeTo: targetPath, edge: edge, in: folderOrder, visiblePaths: sidebarProjectGroups.map(\.path))
        guard order != folderOrder else { return false }
        folderOrder = order
        return true
    }

    /// Sidebar folders keep their saved positions across activity changes.
    /// Within each folder, starred sessions sort first, open panes sort by session creation time
    /// descending, and hosted/recent sessions sort by last active descending.
    static func buildProjectGroups(
        panes: [PCodeSessionPane],
        projectPathForPane: (PCodeSessionPane) -> String,
        history: [PCodeSessionInfo],
        detachedHostStatuses: [String: PCodeHostStatus],
        pinnedFolders: [String],
        hiddenFolders: Set<String>,
        starredSessionIDs: Set<String> = [],
        remainingRecentCounts: [String: Int] = [:],
        sortDateForPane: ((PCodeSessionPane) -> Date)? = nil,
        dormant: [PCodeSessionInfo] = [],
        isBlankPane: (PCodeSessionPane) -> Bool = { $0.isBlank },
        activityForRow: ((PCodeSidebarRow) -> PCodeSessionPane.Activity)? = nil,
        folderOrder: [String] = [],
        profileName: ((UUID) -> String?)? = nil
    ) -> [PCodeProjectGroup] {
        let openIDs = Set(panes.compactMap(\.sessionID)).union(dormant.map(\.id))

        var openByProject: [String: [PCodeSessionPane]] = [:]
        for pane in panes {
            let project = projectPathForPane(pane)
            openByProject[project, default: []].append(pane)
        }
        var dormantByProject: [String: [PCodeSessionInfo]] = [:]
        for info in dormant {
            let project = info.normalizedProjectPath
            dormantByProject[project, default: []].append(info)
        }
        var hostedByProject: [String: [PCodeHostedSession]] = [:]
        for info in history where !openIDs.contains(info.id) {
            guard let host = detachedHostStatuses[info.id] else { continue }
            let project = info.normalizedProjectPath
            hostedByProject[project, default: []].append(PCodeHostedSession(info: info, host: host))
        }
        var recentByProject: [String: [PCodeSessionInfo]] = [:]
        for info in history where !openIDs.contains(info.id) && detachedHostStatuses[info.id] == nil {
            let project = info.normalizedProjectPath
            let hasStarred = starredSessionIDs.contains(info.id)
            guard hasStarred || !hiddenFolders.contains(project) || openByProject[project] != nil
                || dormantByProject[project] != nil || hostedByProject[project] != nil else { continue }
            recentByProject[project, default: []].append(info)
        }

        let candidates = folderCandidates(
            panes: panes,
            projectPathForPane: projectPathForPane,
            history: history,
            detachedHostStatuses: detachedHostStatuses,
            pinnedFolders: pinnedFolders,
            hiddenFolders: hiddenFolders,
            starredSessionIDs: starredSessionIDs,
            dormant: dormant
        )
        let order = PCodeFolderOrdering.orderedPaths(candidates: candidates, savedOrder: folderOrder)

        return order.map { path in
            // A blank pane (a draft, `PCodeBlankPane`) leads its project's open rows.
            let sortedOpen = (openByProject[path] ?? []).sorted { lhs, rhs in
                let lhsBlank = isBlankPane(lhs)
                if lhsBlank != isBlankPane(rhs) { return lhsBlank }
                let lhsStarred = lhs.sessionID.map(starredSessionIDs.contains) == true
                let rhsStarred = rhs.sessionID.map(starredSessionIDs.contains) == true
                if lhsStarred != rhsStarred { return lhsStarred }
                let lhsDate = sortDateForPane?(lhs) ?? lhs.createdAt
                let rhsDate = sortDateForPane?(rhs) ?? rhs.createdAt
                if lhsDate != rhsDate { return lhsDate > rhsDate }
                return lhs.id.uuidString < rhs.id.uuidString
            }
            // Open rows, live or dormant, by the same key: starred, then newest session first.
            let rows = (openByProject[path] ?? []).map(PCodeOpenRow.pane)
                + (dormantByProject[path] ?? []).map(PCodeOpenRow.dormant)
            func rowDate(_ row: PCodeOpenRow) -> Date {
                switch row {
                case .pane(let pane): return sortDateForPane?(pane) ?? pane.createdAt
                case .dormant(let info): return info.createdDate ?? .distantPast
                }
            }
            func rowBlank(_ row: PCodeOpenRow) -> Bool {
                if case .pane(let pane) = row { return isBlankPane(pane) }
                return false
            }
            let sortedRows = rows.sorted { lhs, rhs in
                let lhsBlank = rowBlank(lhs)
                if lhsBlank != rowBlank(rhs) { return lhsBlank }
                let lhsStarred = lhs.sessionID.map(starredSessionIDs.contains) == true
                let rhsStarred = rhs.sessionID.map(starredSessionIDs.contains) == true
                if lhsStarred != rhsStarred { return lhsStarred }
                let lhsDate = rowDate(lhs)
                let rhsDate = rowDate(rhs)
                if lhsDate != rhsDate { return lhsDate > rhsDate }
                return lhs.id < rhs.id
            }
            let sortedHosted = (hostedByProject[path] ?? []).sorted { lhs, rhs in
                let lhsStarred = starredSessionIDs.contains(lhs.id)
                let rhsStarred = starredSessionIDs.contains(rhs.id)
                if lhsStarred != rhsStarred { return lhsStarred }
                let lhsDate = lhs.updatedDate ?? .distantPast
                let rhsDate = rhs.updatedDate ?? .distantPast
                if lhsDate != rhsDate { return lhsDate > rhsDate }
                return lhs.id < rhs.id
            }
            let sortedRecent = (recentByProject[path] ?? []).sorted { lhs, rhs in
                let lhsStarred = starredSessionIDs.contains(lhs.id)
                let rhsStarred = starredSessionIDs.contains(rhs.id)
                if lhsStarred != rhsStarred { return lhsStarred }
                let lhsDate = lhs.updatedDate ?? .distantPast
                let rhsDate = rhs.updatedDate ?? .distantPast
                if lhsDate != rhsDate { return lhsDate > rhsDate }
                return lhs.id < rhs.id
            }
            // A hidden folder shown only for a starred session lists no others.
            let showsUnstarred = !hiddenFolders.contains(path)
                || openByProject[path] != nil || dormantByProject[path] != nil || hostedByProject[path] != nil
            var rowActivities: [String: PCodeSessionPane.Activity] = [:]
            if let activityForRow {
                for row in sortedRows.map(PCodeSidebarRow.init) { rowActivities[row.key] = activityForRow(row) }
                for hosted in sortedHosted {
                    let row = PCodeSidebarRow.hosted(hosted)
                    rowActivities[row.key] = activityForRow(row)
                }
                for recent in sortedRecent {
                    let row = PCodeSidebarRow.recent(recent)
                    rowActivities[row.key] = activityForRow(row)
                }
            }
            let resolvedDisplayName = profileName.map { lookup in
                PCodeProjectGroup.displayName(forPath: path, profileName: lookup)
            }
            return PCodeProjectGroup(
                path: path,
                displayName: resolvedDisplayName,
                openPanes: sortedOpen,
                dormantSessions: dormantByProject[path] ?? [],
                openRows: sortedRows,
                hostedSessions: sortedHosted,
                recentSessions: sortedRecent,
                remainingRecentCount: showsUnstarred ? remainingRecentCounts[path] ?? 0 : 0,
                starredSessionIDs: starredSessionIDs,
                draftPaneIDs: Set(sortedOpen.filter(isBlankPane).map(\.id)),
                rowActivities: rowActivities,
                isHidden: hiddenFolders.contains(path))
        }
    }

    /// Sidebar groups in the user's saved order.
    /// Built once and reused until an input changes (`PCodeProjectGroupsCache`).
    var projectGroups: [PCodeProjectGroup] {
        guard Thread.isMainThread else { return buildProjectGroupsNow() }
        let space = activeSpace
        guard space.projectScope != .all else { return allProjectGroups }
        return MainActor.assumeIsolated { allProjectGroups.filter { space.includesProject($0.path) } }
    }

    /// Discovery, Inbox and process-wide watchers must not inherit a window's filter.
    var allProjectGroups: [PCodeProjectGroup] {
        guard Thread.isMainThread else { return buildProjectGroupsNow() }
        return projectGroupsCache.groups {
            buildProjectGroupsNow(stable: sidebarGroupMode == .project && sidebarSortMode == .stable)
        }
    }

    private static func currentProfileNames() -> [UUID: String] {
        guard Thread.isMainThread else { return [:] }
        return MainActor.assumeIsolated {
            Dictionary(uniqueKeysWithValues: PCodeProfileStore.shared.profiles.map { ($0.id, $0.name) })
        }
    }

    private func buildProjectGroupsNow(stable: Bool = false) -> [PCodeProjectGroup] {
        let profileNames = Self.currentProfileNames()
        return Self.buildProjectGroups(
            panes: panes,
            projectPathForPane: { projectPath(for: $0) },
            history: stable ? resources.stableHistory : history,
            detachedHostStatuses: detachedHostStatuses,
            pinnedFolders: pinnedFolders,
            hiddenFolders: hiddenFolders,
            starredSessionIDs: starredSessionIDs,
            remainingRecentCounts: stable ? resources.stableRemaining : remainingRecentCounts,
            sortDateForPane: { [self] pane in pane.sortDate(saved: info(for: pane)) },
            dormant: dormant.map { historyByID[$0.id] ?? $0 },
            activityForRow: { [self] row in activity(for: row) },
            folderOrder: folderOrder,
            profileName: { profileNames[$0] })
    }

    /// The current project first, then known projects in this Space. The
    /// launcher still accepts any typed, dropped or browsed directory.
    var pickerCandidates: [PCodeDirectoryCandidate] {
        let currentProject = selectedPane.map { projectPath(for: $0) }
        let pinnedSet = Set(pinnedFolders).subtracting(hiddenFolders)
        let groups = projectGroups
        var seen: Set<String> = []
        var result: [PCodeDirectoryCandidate] = []
        // Saved sessions per project from the full index (the sidebar shows a slice).
        let openIDs = openSessionIDs
        var recentCounts: [String: Int] = [:]
        var recentOrder: [String] = []
        for info in allHistory where !openIDs.contains(info.id) && detachedHostStatuses[info.id] == nil {
            let path = info.normalizedProjectPath
            if recentCounts[path] == nil { recentOrder.append(path) }
            recentCounts[path, default: 0] += 1
        }

        func append(_ group: PCodeProjectGroup, isCurrent: Bool) {
            guard seen.insert(group.path).inserted else { return }
            result.append(PCodeDirectoryCandidate(
                path: group.path,
                name: group.name,
                abbreviatedPath: group.abbreviatedPath,
                openCount: group.openRows.count + group.hostedSessions.count,
                recentCount: recentCounts[group.path] ?? 0,
                isCurrent: isCurrent,
                isPinned: pinnedSet.contains(group.path),
                isRawPath: false))
        }

        if let currentProject, let currentGroup = groups.first(where: { $0.path == currentProject }) {
            append(currentGroup, isCurrent: true)
        }
        for group in groups {
            append(group, isCurrent: group.path == currentProject)
        }
        // Hidden from the sidebar isn't the same as excluded from this Space.
        let profileNames = Self.currentProfileNames()
        for path in recentOrder where seen.insert(path).inserted && includesProject(path) {
            result.append(PCodeDirectoryCandidate(
                path: path,
                name: PCodeProjectGroup.displayName(forPath: path, profileName: { profileNames[$0] }),
                abbreviatedPath: Self.abbreviatePath(path),
                openCount: 0,
                recentCount: recentCounts[path] ?? 0,
                isCurrent: currentProject == path,
                isPinned: false,
                isRawPath: false))
        }
        let home = Self.normalizePath(NSHomeDirectory())
        if seen.insert(home).inserted, includesProject(home) {
            result.append(PCodeDirectoryCandidate(
                path: home,
                name: "~",
                abbreviatedPath: home,
                openCount: 0,
                recentCount: 0,
                isCurrent: currentProject == home,
                isPinned: pinnedSet.contains(home),
                isRawPath: false))
        }
        return result
    }

    func info(for pane: PCodeSessionPane) -> PCodeSessionInfo? {
        guard let id = pane.sessionID else { return nil }
        return historyByID[id]
    }

    /// Only the project launcher retargets a prompt. Sidebar + and ⌘N still open the
    /// destination's own draft, and a follow-up belongs to its existing conversation.
    var pickerDraft: PCodeComposerSession? {
        guard showingDirectoryPicker, let pane = selectedPane, pane.isBlank,
              let composer = pane.composer, !composer.isConductor,
              pane.hasDraft || composer.worktreeChoice != .automatic else { return nil }
        return composer
    }

    private func reportUnavailableProject(_ path: String) {
        let alert = NSAlert()
        alert.messageText = "Project folder unavailable"
        alert.informativeText = path
        if let window = alertWindow { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }

    /// ⌘N: new session in the current session's project, or open the picker if none is open.
    @discardableResult
    func newSession(directory: String? = nil, reuseDraft: Bool = true, fromPicker: Bool = false) -> PCodeSessionPane? {
        let dir: String
        if let directory {
            dir = Self.normalizePath(directory)
        } else if let pane = selectedPane {
            dir = projectPath(for: pane)
        } else {
            openDirectoryPicker()
            return nil
        }
        // History and pinned projects can outlive their folders. Don't let a
        // deliberate project choice use the restore path's home fallback.
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDirectory), isDirectory.boolValue else {
            reportUnavailableProject(dir)
            return nil
        }
        if fromPicker, !includesProject(dir) { addProject(dir, toSpace: activeSpaceID) }
        return withDeferredFolderOrderSync {
            hiddenFolders.remove(dir)
            collapsedFolders.remove(dir)
            let source = fromPicker ? pickerDraft : nil
            if source != nil, let current = selectedPane, projectPath(for: current) == dir {
                showingDirectoryPicker = false
                select(current)
                return current
            }
            // Never overwrite another project's waiting draft.
            let candidates = panes.map {
                PCodeBlankPane.Candidate(directory: $0.directory, isBlank: $0.isBlank, hasDraft: $0.hasDraft)
            }
            let pane: PCodeSessionPane
            if let index = PCodeBlankPane.reusableIndex(
                in: candidates, directory: dir, allowDraft: reuseDraft && source == nil
            ) {
                pane = panes[index]
                if let destination = pane.composer { source?.moveDraft(to: destination) }
            } else {
                guard let created = makePane(
                    args: ["--host"], directory: dir, projectPath: dir, sessionID: nil,
                    allowHomeFallback: false, draftSource: source
                ) else { return nil }
                adopt(created)
                panes.insert(created, at: 0)
                pane = created
                syncWatchedTaskProjects()
            }
            showingDirectoryPicker = false
            select(pane)
            return pane
        }
    }

    func openDirectoryPicker() {
        peek.dismiss(restoreFocus: false)
        spaceLayout.activate(.sessions)
        if selectedPane == nil {
            launcherFocusTrigger += 1
            return
        }
        showingDirectoryPicker = true
    }

    func peekTarget(for info: PCodeSessionInfo) -> PCodePeekTarget {
        PCodePeekTarget(
            sessionID: info.id,
            // As its sidebar row is titled: a host still holding the session may have a newer name.
            title: Self.displayTitle(paneTitle: hostStatus(forSession: info.id)?.title ?? "", savedLabel: info.label),
            subtitle: info.worktreeName ?? Self.relativeTime(info.updatedDate),
            directory: info.workspace,
            turnsHint: info.turns,
            updatedDate: info.updatedDate,
            isOpen: false,
            paneID: nil,
            info: info)
    }

    func peekTarget(for hosted: PCodeHostedSession) -> PCodePeekTarget {
        PCodePeekTarget(
            sessionID: hosted.id,
            title: hosted.title,
            subtitle: hosted.info.worktreeName ?? Self.relativeTime(hosted.updatedDate),
            directory: hosted.info.workspace,
            turnsHint: max(hosted.info.turns, hosted.host.turns),
            updatedDate: hosted.updatedDate,
            isOpen: false,
            paneID: nil,
            info: hosted.info)
    }

    /// Whether the workspace window is currently in native fullscreen (no traffic lights in the title bar).
    @Published var isFullScreen = false
    /// Height of the window's titlebar region in points (matches AppKit's traffic-light bar).
    @Published var titlebarHeight: CGFloat = 28
    /// Leading clearance needed in windowed mode to clear the traffic-light buttons.
    @Published var trafficLightClearance: CGFloat = 78

    /// Collapse runs of whitespace and newlines to single spaces, matching `terminal_notify.title`.
    private static func normalizeTitle(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Resolve the best display title for an open pane, preferring live terminal
    /// titles (e.g. after `/rename` or auto-titling) while falling back to the
    /// saved `session.json` label when the terminal still has Ghostty's placeholder
    /// or an OSC 0 120-char truncation prefix of a longer saved label.
    static func displayTitle(paneTitle: String, savedLabel: String?) -> String {
        let normalizedLive = normalizeTitle(paneTitle)
        let isPlaceholder = normalizedLive.isEmpty || normalizedLive == "👻"
        let normalizedSaved = savedLabel.map(normalizeTitle)
        let validSaved = (normalizedSaved?.isEmpty == false) ? normalizedSaved : nil

        if !isPlaceholder {
            // `TabTitle` truncates OSC 0 to 120 Python chars (Unicode scalars); keep the
            // full saved label only when the live title actually hit that 120-char boundary,
            // so `/rename` to a shorter prefix still takes effect immediately.
            if let validSaved,
               validSaved.unicodeScalars.count > 120,
               normalizedLive.unicodeScalars.count >= 120,
               validSaved.hasPrefix(normalizedLive) {
                return validSaved
            }
            return normalizedLive
        }
        return validSaved ?? PCodeSessionInfo.newSessionLabel
    }

    func displayTitle(for pane: PCodeSessionPane) -> String {
        Self.displayTitle(paneTitle: pane.title, savedLabel: pane.savedLabel(saved: info(for: pane)))
    }

    func projectName(for pane: PCodeSessionPane) -> String {
        let path = projectPath(for: pane)
        let profileNames = Self.currentProfileNames()
        return PCodeProjectGroup.displayName(forPath: path, profileName: { profileNames[$0] })
    }

    func peekTarget(for pane: PCodeSessionPane) -> PCodePeekTarget {
        let saved = info(for: pane)
        if let saved, otherOwner(of: pane) != nil { return peekTarget(for: saved) }
        let title = Self.displayTitle(paneTitle: pane.title, savedLabel: pane.savedLabel(saved: saved))
        let responseDate = pane.lastResponseDate(saved: saved)
        return PCodePeekTarget(
            sessionID: pane.sessionID,
            title: title,
            subtitle: Self.sessionSubtitle(worktreeName: saved?.worktreeName ?? pane.worktreeName, updatedDate: responseDate),
            directory: pane.directory,
            turnsHint: saved?.turns,
            updatedDate: responseDate,
            isOpen: true,
            paneID: pane.id,
            info: saved,
            hasTerminalSurface: pane.surface != nil)
    }

    @MainActor
    func openPeekTarget(_ target: PCodePeekTarget) {
        if sessionSearchActive { endSessionSearch(openedID: target.sessionID) }
        if let paneID = target.paneID, let pane = panes.first(where: { $0.id == paneID }) {
            select(pane)
        } else if let info = target.info ?? target.sessionID.flatMap({ historyByID[$0] }) {
            open(info)
        } else {
            peek.dismiss(restoreFocus: false)
        }
    }

    func dismissDirectoryPicker() {
        showingDirectoryPicker = false
        if let pane = selectedPane {
            DispatchQueue.main.async { pane.focusInput() }
        }
    }

    /// Close the topmost window-level popup, for bare Escape and ⌘W. Popups that
    /// own the keyboard (native pickers, overlay terminals) are the caller's to
    /// check first. Returns false when none is open.
    @MainActor
    @discardableResult
    func dismissTopmostPopup() -> Bool {
        if showingQuickAddTask {
            showingQuickAddTask = false
        } else if showingDirectoryPicker {
            dismissDirectoryPicker()
        } else if peek.isShowing {
            peek.dismiss()
        } else if usagePopoverShown && !focusIsTextInput {
            // The Plan Usage panel never takes the keyboard, so Escape reaches it only here.
            // Like session search it isn't modal: a focused terminal or text field keeps
            // its own Escape and ⌘W.
            usagePopoverShown = false
        } else if sessionSearchActive && !focusIsTextInput {
            // Session search isn't modal: while a terminal or text field has the
            // keyboard, Escape and ⌘W stay theirs.
            endSessionSearch()
        } else {
            return false
        }
        return true
    }

    /// Search handles Escape in its field; the window handles it on non-editable chrome.
    /// A text editor beside a reflowed search still owns its own Escape actions.
    @MainActor
    var sessionSearchOwnsEscape: Bool {
        sessionSearchActive && (sessionSearch.fieldFocused || !focusIsTextInput)
    }

    /// Whether the keyboard is in a terminal or an editable text view (composer,
    /// browser address bar...), which use Escape themselves.
    @MainActor
    private var focusIsTextInput: Bool {
        guard let responder = window?.firstResponder else { return false }
        if let text = responder as? NSTextView, text.isEditable { return true }
        var view = responder as? NSView
        while let current = view {
            if current is Ghostty.SurfaceView { return true }
            view = current.superview
        }
        return false
    }

    /// Whether a bare Escape belongs to whatever has the keyboard rather than to
    /// `dismissTopmostPopup()`: a sheet, a native picker or overlay terminal with
    /// the keyboard, or a popup whose own Escape clears its query before closing.
    @MainActor
    func escapeHandledByFocusedPopup(in window: NSWindow?) -> Bool {
        // Quick-add sits above the picker and Peek, so it closes first.
        if showingQuickAddTask { return window?.attachedSheet != nil }
        return window?.attachedSheet != nil
            || showingDirectoryPicker
            || peek.isShowing
            || (sessionSearchActive && sessionSearch.fieldFocused)
            || PCode.keyboardPicker(in: window) != nil
            || PCode.keyboardOverlay(in: window) != nil
    }

    /// ⌘O: the selected session's directory in the external editor (Finder when the
    /// editor can't open folders). A focused diff keeps its own ⌘O, the file at the
    /// focused line, since this shortcut can reach the window before that view does.
    @MainActor
    func openSelectedInEditor() {
        if let diff = window?.firstResponder as? PCodeDiffDocumentView,
           diff.onOpenFocusedInEditor?() == true {
            return
        }
        guard !showingDirectoryPicker, !showingQuickAddTask, !isGlobalBrowserFullWidth,
              let pane = selectedPane,
              PCodeExternalEditor.openDirectory(path: pane.directory)
        else {
            NSSound.beep()
            return
        }
    }

    func toggleCollapsed(_ path: String) {
        peek.clearHoverAndUnpinned()
        let normalized = Self.normalizePath(path)
        if collapsedFolders.contains(normalized) {
            collapsedFolders.remove(normalized)
        } else {
            collapsedFolders.insert(normalized)
            recentLimits[normalized] = nil
        }
    }

    @discardableResult
    func addFolder(_ path: String) -> Bool {
        // A newly added folder may sit behind a symlink created since we last looked.
        PCodePathMemos.invalidateAll()
        let normalized = Self.normalizePath(path)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: normalized, isDirectory: &isDir), isDir.boolValue else { return false }
        withDeferredFolderOrderSync {
            if !includesProject(normalized) { addProject(normalized, toSpace: activeSpaceID) }
            hiddenFolders.remove(normalized)
            collapsedFolders.remove(normalized)
            if !pinnedFolders.contains(normalized) {
                pinnedFolders.append(normalized)
            }
        }
        syncWatchedTaskProjects()
        return true
    }

    /// Hide a folder from the sidebar. Its dormant rows close first (they drop to
    /// recents, which a hidden folder doesn't list), so nothing idle keeps it showing.
    func removeFolder(_ path: String) {
        peek.clearHoverAndUnpinned()
        let normalized = Self.normalizePath(path)
        // Matched as `buildProjectGroups` lists them.
        closeDormant(ids: Set(dormant.filter { $0.normalizedProjectPath == normalized }.map(\.id)))
        withDeferredFolderOrderSync {
            pinnedFolders.removeAll { $0 == normalized }
            hiddenFolders.insert(normalized)
            recentLimits[normalized] = nil
        }
    }

    /// Present a native macOS folder chooser (`NSOpenPanel`).
    func browseForFolder(startSession: Bool, onCancel: (() -> Void)? = nil) {
        if let window, window.attachedSheet != nil { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = startSession ? "New Session" : "Add Project"
        panel.message = startSession
            ? "Choose a project folder to start a new pcode session in."
            : "Choose a project folder to add to the sidebar."
        if let current = selectedPane?.directory {
            panel.directoryURL = URL(fileURLWithPath: current)
        }
        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            guard response == .OK, let url = panel.url else {
                DispatchQueue.main.async { onCancel?() }
                return
            }
            let path = url.standardizedFileURL.path
            self.addFolder(path)
            if startSession {
                // Next turn so AppKit finishes ordering out the sheet before moving focus to the terminal.
                DispatchQueue.main.async {
                    self.newSession(directory: path, fromPicker: true)
                }
            }
        }
        if let window {
            panel.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(panel.runModal())
        }
    }

    @discardableResult
    func open(_ info: PCodeSessionInfo, select shouldSelect: Bool = true) -> PCodeSessionPane? {
        if shouldSelect {
            let target = destination(for: info.id, project: info.normalizedProjectPath)
            if target !== self { return target.open(info) }
        }
        if let pane = panes.first(where: { $0.sessionID == info.id }) {
            if shouldSelect {
                showingDirectoryPicker = false
                select(pane)
            }
            return pane
        }
        var promoted: PCodePeekPromotion?
        if shouldSelect {
            promoted = peek.promoteToActive(
                paneID: nil,
                sessionID: info.id,
                isTerminalPane: !PCodeNativeComposer.enabled
            )
            showingDirectoryPicker = false
        }
        guard PCode.valid(info.id, length: 1...64) else { return nil }
        let project = info.normalizedProjectPath
        var createdPane: PCodeSessionPane?
        withDeferredFolderOrderSync {
            // Startup reconnects sessions for every Space through the service
            // owner. Only an interactive open should expand its sidebar.
            if shouldSelect {
                hiddenFolders.remove(project)
                collapsedFolders.remove(project)
            }
            guard let pane = makePane(
                args: ["--host", "-c", info.id],
                directory: info.workspace,
                projectPath: project,
                sessionID: info.id,
                initialInfo: info
            ) else { return }
            createdPane = pane
            pane.openedLabel = info.label
            adopt(pane)
            resources.releasing[info.id] = nil
            // Append the live pane before dropping the dormant entry so the project never
            // momentarily looks inactive mid-wake.
            panes.append(pane)
            if dormant.contains(where: { $0.id == info.id }) { dormant.removeAll { $0.id == info.id } }
            schedulePresize()
            saveOpen()
            if shouldSelect {
                if let promoted {
                    peekPromotion = PCodePeekPromotion(
                        token: promoted.token,
                        paneID: pane.id,
                        sessionID: info.id,
                        wasLiveCard: promoted.wasLiveCard,
                        wasTerminalPane: promoted.wasTerminalPane
                    )
                    select(pane, preservePeekPromotion: true)
                } else {
                    select(pane)
                }
            }
        }
        return createdPane
    }

    /// Attach a pane to an already-running session host (for example one spawned headless
    /// by Conductor's `start_session`, or opened before history reload indexes a new session).
    @discardableResult
    func openHost(
        hostID: String,
        directory: String,
        projectPath: String? = nil,
        sessionID: String? = nil,
        model: String = "",
        effort: String = "",
        taskID: String? = nil,
        title: String? = nil,
        select shouldSelect: Bool = true
    ) -> PCodeSessionPane? {
        guard PCode.valid(hostID, length: 1...64) else { return nil }
        let cleanSessionID = sessionID.flatMap { $0.isEmpty ? nil : $0 }
        if let existing = panes.first(where: {
            $0.hostID == hostID
                || $0.launchHostID == hostID
                || (cleanSessionID != nil && $0.sessionID == cleanSessionID)
        }) {
            if shouldSelect {
                showingDirectoryPicker = false
                select(existing)
            }
            return existing
        }
        let normalizedDir = Self.normalizePath(directory)
        let resolvedProjectRaw: String
        if let projectPath, !projectPath.isEmpty {
            resolvedProjectRaw = projectPath
        } else {
            resolvedProjectRaw = PCodeTaskStore.resolveMainCheckout(for: normalizedDir)
        }
        let normalizedProject = Self.normalizePath(resolvedProjectRaw)
        let cleanTaskID = taskID.flatMap { $0.isEmpty ? nil : $0 }
        var createdPane: PCodeSessionPane?
        withDeferredFolderOrderSync {
            hiddenFolders.remove(normalizedProject)
            collapsedFolders.remove(normalizedProject)
            showingDirectoryPicker = false
            guard let pane = makePane(
                args: ["--attach", hostID],
                directory: normalizedDir,
                projectPath: normalizedProject,
                sessionID: cleanSessionID,
                existingHostID: hostID,
                taskID: cleanTaskID,
                model: model,
                effort: effort
            ) else { return }
            createdPane = pane
            if let title, !title.isEmpty {
                pane.openedLabel = title
            }
            if let cleanTaskID {
                pane.launchedTaskID = cleanTaskID
            }
            adopt(pane)
            if let cleanSessionID {
                resources.releasing[cleanSessionID] = nil
                if dormant.contains(where: { $0.id == cleanSessionID }) {
                    dormant.removeAll { $0.id == cleanSessionID }
                }
            }
            panes.insert(pane, at: 0)
            schedulePresize()
            saveOpen()
            if shouldSelect {
                select(pane)
            }
            syncWatchedTaskProjects()
            if cleanTaskID != nil {
                taskWatcher.reload(projectPath: normalizedProject)
            }
        }
        return createdPane
    }

    /// Use the same background wake as Peek without selecting the session or stealing
    /// the current pane's focus. A later click supersedes an outstanding host release.
    @MainActor
    func openAlongside(_ row: PCodeSidebarRow) {
        guard selectedPane != nil else { choose(row); return }
        navigationGeneration &+= 1
        peek.dismiss(restoreFocus: false)
        spaceLayout.activate(.sessions)
        pendingSplit = row.sessionID
        func show(_ pane: PCodeSessionPane) {
            pendingSplit = nil
            guard pane.id != selected, includesProject(projectPath(for: pane)) else { return }
            if let owner = otherOwner(of: pane) {
                PCodeWorkspaceController.focus(owner)
                return
            }
            alongsideID = pane.id
        }
        switch row {
        case .pane(let pane): show(pane)
        case .recent(let info), .dormant(let info):
            openForPeek(peekTarget(for: info), forSplit: true, onReady: show)
        case .hosted(let hosted):
            openForPeek(peekTarget(for: hosted), forSplit: true, onReady: show)
        }
    }

    /// Background opens must not attach to the host a just-hibernated pane is stopping.
    /// Recheck the pid in case a newer release started while we waited.
    private func afterHostRelease(_ sessionID: String, perform: @escaping @MainActor () -> Void) {
        if let sharedOwner { return sharedOwner.afterHostRelease(sessionID, perform: perform) }
        guard let pid = resources.releasing[sessionID], kill(pid, 0) == 0 else {
            resources.releasing[sessionID] = nil
            MainActor.assumeIsolated { perform() }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let deadline = Date().addingTimeInterval(Self.releaseWait)
            while Date() < deadline, kill(pid, 0) == 0 { usleep(50_000) }
            DispatchQueue.main.async {
                guard let self else { return }
                if self.resources.releasing[sessionID] == pid { self.resources.releasing[sessionID] = nil }
                self.afterHostRelease(sessionID, perform: perform)
            }
        }
    }

    /// Waiting for the old host is shared; the intent to show a pane belongs to
    /// the requesting presentation. Closing it cannot block another window's wake.
    private var pendingWakes: [String: UUID] = [:]

    func cancelPendingSelection() {
        pendingSelection.settle()
        pendingSplit = nil
        pendingWakes.removeAll()
    }

    private func afterWake(_ id: String, perform: @escaping @MainActor (PCodeWorkspace) -> Void) {
        let ticket = UUID()
        pendingWakes[id] = ticket
        afterHostRelease(id) { [weak self] in
            guard let self, self.pendingWakes[id] == ticket else { return }
            self.pendingWakes[id] = nil
            perform(self)
        }
    }

    /// Open a closed/dormant Peek target in the background (waiting for any releasing host to
    /// finish exiting first, like `wake(_:)`) and invoke `onReady` with the live pane.
    private func openForPeek(
        _ target: PCodePeekTarget,
        forSplit: Bool = false,
        onReady: @escaping (PCodeSessionPane) -> Void
    ) {
        let freshInfo = target.sessionID.flatMap { historyByID[$0] } ?? target.info
        guard let info = freshInfo else { return }
        if let pid = resources.releasing[info.id], kill(pid, 0) == 0 {
            guard pendingWakes[info.id] == nil else { return }
            if !forSplit { peek.engage() }
            let sessionID = info.id
            afterWake(sessionID) { workspace in
                // A click on the row while this waited (`choose`) is answered here:
                // `wake` left the session to this open.
                let key = PCodeUnread.key(sessionID: sessionID, paneID: nil)
                let clicked = workspace.pendingSelection.rowKey == key
                defer { workspace.pendingSelection.settle(key) }
                let wanted = forSplit ? workspace.pendingSplit == sessionID : workspace.peek.target?.sessionID == sessionID
                guard clicked || wanted else { return }
                let latest = workspace.historyByID[sessionID] ?? info
                guard let pane = workspace.open(latest, select: clicked) else { return }
                if !clicked { onReady(pane) }
            }
            return
        }
        resources.releasing[info.id] = nil
        guard let pane = open(info, select: false) else { return }
        onReady(pane)
    }

    /// Wake a closed/dormant/hosted session from Peek without switching `selectedPane`,
    /// promote Peek to that live pane in place, and forward the user's triggering control.
    func wakePeekTarget(_ target: PCodePeekTarget, action: PCodePeekWakeAction) {
        openForPeek(target) { [weak self] pane in
            guard let self else { return }
            MainActor.assumeIsolated { _ = self.presentWokenPeek(pane) }
            guard let composer = pane.composer else {
                DispatchQueue.main.async { pane.focusInput() }
                return
            }
            switch action {
            case .focusEditor:
                DispatchQueue.main.async { composer.focus() }
            case .openModelPicker:
                composer.pendingPopover = .model
            case .openEffortPopover:
                composer.pendingPopover = .effort
            case .openSandboxPopover:
                composer.pendingPopover = .sandbox
            case .openMCPPopover:
                composer.pendingPopover = .mcp
            case .cycleSendMode:
                composer.cycleSendMode()
                DispatchQueue.main.async { composer.focus() }
            }
        }
    }

    /// The main and alongside editors cannot also mount inside Peek. Use them in
    /// place when visible: selecting the alongside pane would tear down the split.
    @MainActor
    func presentWokenPeek(_ pane: PCodeSessionPane) -> PCodeWorkspace {
        // The saved transcript may have been opened from another Space, or
        // another window may have claimed the session while its host released.
        let owner = otherOwner(of: pane)
        if owner != nil || !includesProject(projectPath(for: pane)) {
            endSessionSearch(openedID: pane.sessionID)
            peek.dismiss(restoreFocus: false)
            let target = owner ?? revealProject(projectPath(for: pane))
            if owner != nil { PCodeWorkspaceController.focus(target) }
            if target.selected != pane.id && target.alongsideID != pane.id {
                target.select(pane)
            } else if target.spaceLayout.focused != .sessions || (target.alongsideID == pane.id && target.spaceLayout.isSplit) {
                target.select(pane)
            }
            return target
        }
        guard pane.id == selected || pane.id == alongsideID else {
            peek.promoteToLive(peekTarget(for: pane))
            return self
        }
        endSessionSearch(openedID: pane.sessionID)
        peek.dismiss(restoreFocus: false)
        if spaceLayout.focused != .sessions || (pane.id == alongsideID && spaceLayout.isSplit) {
            select(pane)
        }
        return self
    }

    /// Route ⌘L to Conductor when it is focused (or in narrow overlay mode), to the
    /// currently peeked session when Peek is showing, else to the active pane's composer.
    func openModelPickerForActiveOrPeek() {
        guard !showingDirectoryPicker else { return }
        if (isConductorSplitOverlay || isConductorFocused), let composer = conductorPane?.composer {
            composer.openModelPicker()
            return
        }
        guard !isGlobalBrowserFullWidth else { return }
        if let target = peek.target, target.taskTarget == nil {
            if target.isOpen, let paneID = target.paneID,
               let pane = panes.first(where: { $0.id == paneID }),
               let composer = pane.composer {
                peek.engage()
                composer.openModelPicker()
            } else if !target.isOpen {
                wakePeekTarget(target, action: .openModelPicker)
            }
            return
        }
        selectedPane?.composer?.openModelPicker()
    }

    /// Route ⌘⌥N / ⌘⌥P to Conductor when it is focused (or in narrow overlay mode), to the
    /// currently peeked session when Peek is showing, else to the active pane.
    func adjustEffortForActiveOrPeek(_ direction: Int) {
        guard !showingDirectoryPicker else { return }
        if (isConductorSplitOverlay || isConductorFocused), let composer = conductorPane?.composer {
            composer.adjustEffort(direction)
            return
        }
        guard !isGlobalBrowserFullWidth else { return }
        if let target = peek.target, target.taskTarget == nil {
            if target.isOpen, let paneID = target.paneID,
               let pane = panes.first(where: { $0.id == paneID }),
               let composer = pane.composer {
                peek.engage()
                composer.adjustEffort(direction)
            } else if !target.isOpen {
                openForPeek(target) { [weak self] pane in
                    guard let self else { return }
                    let host = MainActor.assumeIsolated { self.presentWokenPeek(pane) }
                    pane.composer?.adjustEffort(direction)
                    // A mounted editor replaces search and its focused field. A
                    // newly live preview leaves search open for keyboard navigation.
                    if !host.peek.isShowing { DispatchQueue.main.async { pane.focusInput() } }
                }
            }
            return
        }
        selectedPane?.composer?.adjustEffort(direction)
    }

    /// Route ⇧⌘K to Conductor when it is focused (or in narrow overlay mode), to the
    /// currently peeked live session when Peek is showing, else to the active pane's composer.
    func togglePlanForActiveOrPeek() {
        guard !showingDirectoryPicker else { return }
        if (isConductorSplitOverlay || isConductorFocused), let composer = conductorPane?.composer {
            composer.togglePlan()
            return
        }
        guard !isGlobalBrowserFullWidth else { return }
        if let target = peek.target, target.taskTarget == nil {
            if target.isOpen, let paneID = target.paneID,
               let pane = panes.first(where: { $0.id == paneID }),
               let composer = pane.composer, !composer.state.plan.isEmpty {
                peek.engage()
                composer.togglePlan()
            }
            return
        }
        selectedPane?.composer?.togglePlan()
    }

    // MARK: Session Forking

    /// Build a fork target for a saved session info (dormant, hosted, or recent).
    func forkTarget(for info: PCodeSessionInfo) -> PCodeForkTarget {
        let host = hostStatus(forSession: info.id)
        let title = Self.displayTitle(paneTitle: host?.title ?? "", savedLabel: info.label)
        let directory = PCodeForkWorkspaceProbe.resolveExistingDirectory(
            info.workspace,
            fallback: info.normalizedProjectPath
        )
        return PCodeForkTarget(
            sourceSessionID: info.id,
            sourceTitle: title,
            directory: directory,
            projectPath: info.normalizedProjectPath,
            sourceIsWorking: host?.isWorking == true
        )
    }

    /// Fork the session a transcript Peek shows from one of its turns.
    @MainActor
    func presentForkSheet(
        forPeek target: PCodePeekTarget,
        turnID: String,
        turnNumber: Int?,
        promptExcerpt: String
    ) {
        guard let info = target.info ?? target.sessionID.flatMap({ historyByID[$0] }) else {
            NSSound.beep()
            return
        }
        let base = forkTarget(for: info)
        presentForkSheet(PCodeForkTarget(
            sourceSessionID: base.sourceSessionID,
            sourceTitle: base.sourceTitle,
            directory: base.directory,
            projectPath: base.projectPath,
            turnID: turnID,
            turnNumber: turnNumber,
            turnPromptExcerpt: promptExcerpt.isEmpty ? nil : promptExcerpt,
            sourceIsWorking: base.sourceIsWorking))
    }

    /// Build a fork target for an open pane (optionally pinned to a specific turn ID from `/tree`).
    func forkTarget(
        for pane: PCodeSessionPane,
        turnID: String? = nil,
        turnNumber: Int? = nil,
        turnPromptExcerpt: String? = nil
    ) -> PCodeForkTarget? {
        guard let sessionID = pane.sessionID, !sessionID.isEmpty else { return nil }
        let project = projectPath(for: pane)
        let liveWorkspace = info(for: pane)?.workspace ?? pane.directory
        let directory = PCodeForkWorkspaceProbe.resolveExistingDirectory(
            liveWorkspace,
            fallback: PCodeForkWorkspaceProbe.resolveExistingDirectory(pane.directory, fallback: project)
        )
        return PCodeForkTarget(
            sourceSessionID: sessionID,
            sourceTitle: displayTitle(for: pane),
            directory: directory,
            projectPath: project,
            turnID: turnID,
            turnNumber: turnNumber,
            turnPromptExcerpt: turnPromptExcerpt,
            sourceIsWorking: hostStatus(forSession: sessionID)?.isWorking == true
        )
    }

    /// Present the Fork Session sheet for `target`.
    @MainActor
    func presentForkSheet(_ target: PCodeForkTarget) {
        peek.dismiss(restoreFocus: false)
        showingDirectoryPicker = false
        PCodeForkSheetPresenter.present(
            target: target,
            in: window,
            ghostty: ghostty
        ) { [weak self] request in
            _ = self?.forkSession(request)
        }
    }

    /// Present the Fork Session sheet for the currently selected pane (⌘⇧B / File > Fork Session…).
    @MainActor
    func presentForkSheetForSelectedPane() {
        guard !showingDirectoryPicker, !isGlobalBrowserFullWidth, let pane = selectedPane else { return }
        guard let target = forkTarget(for: pane) else {
            pane.composer?.showToast("Nothing to fork yet: send a message first.")
            return
        }
        presentForkSheet(target)
    }

    /// Spawn a new forked session pane from `request`. Returns the created pane, if any.
    @discardableResult
    func forkSession(_ request: PCodeForkRequest) -> PCodeSessionPane? {
        let target = request.target
        guard PCode.valid(target.sourceSessionID, length: 1...64) else { return nil }
        if request.switchToFork {
            peek.dismiss(restoreFocus: false)
            showingDirectoryPicker = false
        }
        let project = Self.normalizePath(target.projectPath)
        var createdPane: PCodeSessionPane?
        withDeferredFolderOrderSync {
            hiddenFolders.remove(project)
            collapsedFolders.remove(project)
            collapsedForkParents.remove(target.sourceSessionID)
            revealFork(sessionID: target.sourceSessionID)

            let prompt = request.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            let spawnOptions = PCodeForkSpawnOptions(
                sourceSessionID: target.sourceSessionID,
                turnID: target.turnID,
                worktree: true,
                keepsRunningTurn: !prompt.isEmpty
            )
            if !request.switchToFork && prompt.isEmpty && sidebarSortMode == .byStatus {
                revealActiveFork(sessionID: target.sourceSessionID)
            }
            var args = ["--host", "-c", target.sourceSessionID, "--fork", "--worktree"]
            if let turnID = target.turnID, !turnID.isEmpty {
                args += ["--fork-turn", turnID]
            }
            if !PCodeNativeComposer.enabled, !prompt.isEmpty {
                args += ["--", prompt]
            }
            guard let pane = makePane(
                args: args,
                directory: target.directory,
                projectPath: project,
                sessionID: nil,
                fork: spawnOptions
            ) else { return }
            pane.openedLabel = target.sourceTitle
            adopt(pane)
            panes.append(pane)
            schedulePresize()
            saveOpen()

            if !prompt.isEmpty {
                _ = pane.composer?.submit(prompt)
            }
            if request.switchToFork {
                select(pane)
            } else {
                selectedPane?.composer?.showToast("Forked in background — check the sidebar.")
            }
            createdPane = pane
        }
        return createdPane
    }

    // MARK: Tasks & Board

    var effectiveBoardProjectPath: String {
        if let explicit = boardProjectPath, !explicit.isEmpty, includesProject(explicit) {
            return Self.normalizePath(explicit)
        }
        if let pane = selectedPane {
            return projectPath(for: pane)
        }
        if let first = projectGroups.first {
            return first.path
        }
        return ""
    }

    func syncWatchedTaskProjects() {
        let projects = allProjectGroups.map(\.path)
        let explicit = presentations.compactMap(\.boardProjectPath).filter { !$0.isEmpty }
        trackedWorkWatcher.setProjects(projects + explicit)
        taskWatcher.setProjects(projects + explicit)
        scheduleWatcher.setProjects(projects)
    }

    /// Tasks with a session pane open in `projectPath`, even before the host binds the session.
    /// Terminal panes have no composer, so `launchedTaskID` covers them.
    func startingTaskIDs(in projectPath: String) -> Set<String> {
        let normalized = Self.normalizePath(projectPath)
        var ids = Set<String>()
        for pane in panes where self.projectPath(for: pane) == normalized {
            if let id = pane.launchedTaskID { ids.insert(id) }
            if let id = pane.composer?.pendingTaskID { ids.insert(id) }
        }
        return ids
    }

    func tasks(for projectPath: String) -> [PCodeTask] {
        let normalized = Self.normalizePath(projectPath)
        guard !normalized.isEmpty else { return [] }
        if let cached = tasksByProject[normalized] {
            return cached
        }
        // Never perform synchronous disk I/O inside SwiftUI body: trigger an async watch/load.
        trackedWorkWatcher.ensureWatched(normalized)
        taskWatcher.ensureWatched(normalized)
        return []
    }

    func taskPrerequisites(for projectPath: String) -> [String: PCodeTask] {
        let project = Self.normalizePath(projectPath)
        return PCodeTaskBoard.prerequisites(tasks(for: project), trackedWork: trackedWorkIndex.board[project] ?? [:])
    }

    // MARK: Scheduled prompts

    func schedules(for projectPath: String) -> [PCodeSchedule] {
        let normalized = Self.normalizePath(projectPath)
        guard !normalized.isEmpty else { return [] }
        if let cached = schedulesByProject[normalized] {
            return cached
        }
        scheduleWatcher.ensureWatched(normalized)
        return []
    }

    private func schedulesChanged(_ map: [String: [PCodeSchedule]]) {
        guard schedulesByProject != map else { return }
        var titles: [String: String] = [:]
        for schedule in map.values.joined() {
            for id in schedule.badgeSessionIDs where !id.isEmpty && titles[id] == nil {
                titles[id] = schedule.title
            }
        }
        resources.scheduleTitlesBySession = titles
        schedulesByProject = map
        guard Self.firesSchedules else { return }
        scheduleTicker.update(map)
        archiveSettledScheduleRuns()
    }

    /// The schedule `sessionID` is a run of (or the session a schedule sends to), if any.
    func scheduleTitle(forSession sessionID: String?) -> String? {
        sessionID.flatMap { resources.scheduleTitlesBySession[$0] }
    }

    func isScheduleGroupCollapsed(_ projectPath: String) -> Bool {
        collapsedScheduleFolders.contains(Self.normalizePath(projectPath))
    }

    func toggleScheduleGroupCollapsed(_ projectPath: String) {
        let normalized = Self.normalizePath(projectPath)
        if collapsedScheduleFolders.remove(normalized) == nil {
            collapsedScheduleFolders.insert(normalized)
        }
    }

    /// Open the sheet for a new schedule in `projectPath`; `session` makes it one that
    /// sends its prompt to that existing session.
    func presentNewSchedule(projectPath: String, session: (id: String, title: String)? = nil) {
        let normalized = Self.normalizePath(projectPath)
        guard !normalized.isEmpty else { return }
        peek.dismiss(restoreFocus: false)
        editingSchedule = PCodeScheduleEditTarget(
            projectPath: normalized, schedule: nil,
            sessionID: session?.id ?? "", sessionTitle: session?.title ?? "")
    }

    func presentSchedule(_ schedule: PCodeSchedule, projectPath: String) {
        peek.dismiss(restoreFocus: false)
        if schedule.isWorkWake {
            // Both sidebar and transcript arrive here. Unlike openSessionByID, never match a prefix.
            let id = schedule.sessionID
            if !id.isEmpty, let pane = panes.first(where: { $0.sessionID == id }) {
                select(pane)
            } else if let info = savedSession(id) {
                open(info)
            } else {
                selectedPane?.composer?.showToast("Check-in session not found.")
            }
            return
        }
        let title = schedule.sessionID.isEmpty ? "" : (savedSession(schedule.sessionID)?.label ?? "")
        editingSchedule = PCodeScheduleEditTarget(
            projectPath: Self.normalizePath(projectPath), schedule: schedule,
            sessionID: schedule.sessionID, sessionTitle: title)
    }

    /// "Schedule a Prompt…" on a session row.
    func presentNewSchedule(forSession row: PCodeSidebarRow) {
        guard let id = row.sessionID else { return }
        let project: String
        switch row {
        case .pane(let pane): project = projectPath(for: pane)
        case .dormant(let info), .recent(let info): project = info.normalizedProjectPath
        case .hosted(let hosted): project = hosted.info.normalizedProjectPath
        }
        presentNewSchedule(projectPath: project, session: (id, displayTitle(for: row)))
    }

    /// A saved (not archived) session by ID.
    func savedSession(_ sessionID: String) -> PCodeSessionInfo? {
        sessionID.isEmpty ? nil : historyByID[sessionID]
    }

    /// Run `pcode ARGUMENTS` (a `schedules` command) for `projectPath` off the main thread.
    /// The app never writes a schedule file itself; `completion` gets the exit status and output.
    func runScheduleCommand(
        _ arguments: [String], projectPath: String, completion: @escaping (Int32, String) -> Void
    ) {
        let project = Self.normalizePath(projectPath)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let dir = FileManager.default.fileExists(atPath: project) ? project : NSHomeDirectory()
            let result = PCodeNativeCommands.runPcode(arguments, directory: dir)
            DispatchQueue.main.async {
                self?.scheduleWatcher.reload(projectPath: project)
                completion(result.status, result.output)
            }
        }
    }

    /// A one-word schedule command from a row's menu: `pause`, `resume`, `delete`, or `run` (now).
    func scheduleAction(_ verb: String, schedule: PCodeSchedule, projectPath: String) {
        let project = Self.normalizePath(projectPath)
        var arguments = ["schedules", verb, schedule.id]
        if verb == "run" { arguments.append("--detach") }
        runScheduleCommand(arguments + ["-C", project], projectPath: project) { [weak self] status, output in
            guard status != 0, let self else { return }
            let alert = NSAlert()
            alert.messageText = "Could not \(verb) “\(schedule.title)”"
            alert.informativeText = PCodeScheduleStore.failureReason(output)
            if let window = self.alertWindow { alert.beginSheetModal(for: window) } else { alert.runModal() }
        }
    }

    func confirmDeleteSchedule(_ schedule: PCodeSchedule, projectPath: String) {
        let alert = NSAlert()
        alert.messageText = "Delete the schedule “\(schedule.title)”?"
        alert.informativeText = schedule.isWorkWake
            ? "Deleting this timer cancels any pending check-in. It won’t stop a turn already in progress."
            : "It stops running. The sessions it already started are kept."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            if self?.editingSchedule?.schedule?.id == schedule.id { self?.editingSchedule = nil }
            self?.scheduleAction("delete", schedule: schedule, projectPath: projectPath)
        }
        if let window = alertWindow {
            alert.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(alert.runModal())
        }
    }

    /// Keep each schedule's newest runs in the sidebar and archive the older ones, the way
    /// "Archive Session" does. Only a run that is closed and settled goes: never one that is
    /// open, hosted, working, unread, failed, flagged for attention, or pinned.
    private func archiveSettledScheduleRuns() {
        let old = PCodeScheduleStore.runsToArchive(Array(schedulesByProject.values.joined())) { id in
            guard !resources.archivedScheduleRuns.contains(id), let info = historyByID[id], !info.isArchived else { return false }
            if panes.contains(where: { $0.sessionID == id }) || dormant.contains(where: { $0.id == id }) { return false }
            if allHostStatuses[id] != nil || resources.hostedAtLastLoad.contains(id) || lockedRunningIDs.contains(id) { return false }
            if unseenIDs.contains(id) || sessionAttention[id] != nil || starredSessionIDs.contains(id) { return false }
            let status = statusResolution(for: .recent(info))
            return status.activity == .idle && !status.hasUnderlyingFailure
        }
        for id in old {
            resources.archivedScheduleRuns.insert(id)
            runSessionCommand(.archive, id: id, quiet: true)
        }
    }

    /// Sidebar Backlog sections start collapsed; only folders the user opened are tracked.
    func isBacklogCollapsed(_ projectPath: String) -> Bool {
        !expandedBacklogFolders.contains(Self.normalizePath(projectPath))
    }

    func toggleBacklogCollapsed(_ projectPath: String) {
        let normalized = Self.normalizePath(projectPath)
        if expandedBacklogFolders.remove(normalized) != nil {
            return
        }
        expandedBacklogFolders.insert(normalized)
    }

    func toggleBoard(for projectPath: String? = nil) {
        if showingBoard {
            if let projectPath, Self.normalizePath(projectPath) != effectiveBoardProjectPath {
                openBoard(for: projectPath)
            } else {
                closeBoard()
            }
        } else {
            openBoard(for: projectPath ?? effectiveBoardProjectPath)
        }
    }

    func openBoard(for projectPath: String) {
        let normalized = Self.normalizePath(projectPath)
        if !normalized.isEmpty, !includesProject(normalized) {
            let target = revealProject(normalized)
            if target !== self { return target.openBoard(for: normalized) }
        }
        if !showingBoard || normalized != effectiveBoardProjectPath {
            leaveNavigationLocation()
            if normalized != effectiveBoardProjectPath { boardSearch = "" }
        }
        peek.dismiss(restoreFocus: false)
        showingDirectoryPicker = false
        if !normalized.isEmpty {
            boardProjectPath = normalized
            taskWatcher.reload(projectPath: normalized)
        }
        syncWatchedTaskProjects()
        spaceLayout.activate(.board)
    }

    func closeBoard() {
        if showingBoard && MainActor.assumeIsolated({ PCodeTaskBoardVisibility.shared.enabled }) {
            leaveNavigationLocation()
        }
        spaceLayout.remove(.board)
    }

    func openQuickAddTask(for projectPath: String? = nil) {
        let target = projectPath.map(Self.normalizePath) ?? effectiveBoardProjectPath
        let resolved = target.isEmpty ? Self.normalizePath(NSHomeDirectory()) : target
        quickAddProjectPath = resolved
        showingQuickAddTask = true
    }

    @discardableResult
    func addTask(
        title: String,
        body: String = "",
        blockedBy: [String] = [],
        model: String = "",
        projectPath: String
    ) -> PCodeTask? {
        let normalized = Self.normalizePath(projectPath)
        guard let created = try? PCodeTaskStore.create(
            projectPath: normalized,
            title: title,
            body: body,
            blockedBy: blockedBy,
            model: model
        ) else {
            return nil
        }
        taskWatcher.reload(projectPath: normalized)
        return created
    }

    @discardableResult
    func saveTask(_ task: PCodeTask, projectPath: String) -> PCodeTask? {
        let normalized = Self.normalizePath(projectPath)
        let saved = try? PCodeTaskStore.save(task, projectPath: normalized)
        taskWatcher.reload(projectPath: normalized)
        return saved
    }

    /// Saves a task's launch options as soon as they're picked, so the Peek, the task
    /// popup and the board all show the same model and effort.
    func setTaskLaunchOptions(model: String, effort: String, id: String, projectPath: String) {
        let normalized = Self.normalizePath(projectPath)
        guard var latest = PCodeTaskStore.get(id: id, projectPath: normalized),
              latest.model != model || latest.effort != effort else { return }
        latest.model = model
        latest.effort = effort
        _ = saveTask(latest, projectPath: normalized)
    }

    func setTaskDone(_ done: Bool, id: String, projectPath: String) {
        let normalized = Self.normalizePath(projectPath)
        guard let saved = try? PCodeTaskStore.setDone(done, id: id, projectPath: normalized) else { return }
        var decisions = PCodeBoardDecision.load(normalized)
        forgetWork(saved.sessionID)
        decisions["task:\(id)"] = done || saved.sessionID.isEmpty ? nil : PCodeBoardDecision(sessionID: saved.sessionID, date: Date(), reason: "")
        saveBoardDecisions(decisions, project: normalized)
        if done {
            closeUnboundLaunchPanes(forTaskID: id, projectPath: normalized)
        }
        taskWatcher.reload(projectPath: normalized)
    }

    func deleteTask(id: String, projectPath: String) {
        let normalized = Self.normalizePath(projectPath)
        PCodeTaskStore.delete(id: id, projectPath: normalized)
        closeUnboundLaunchPanes(forTaskID: id, projectPath: normalized)
        taskWatcher.reload(projectPath: normalized)
    }

    private func closeUnboundLaunchPanes(forTaskID id: String, projectPath normalized: String) {
        let matching = panes.filter { pane in
            self.projectPath(for: pane) == normalized
                && (pane.sessionID?.isEmpty ?? true)
                && (pane.launchedTaskID == id || pane.composer?.pendingTaskID == id)
        }
        for pane in matching {
            close(pane, preserveLayout: true)
        }
    }

    func moveTask(id: String, projectPath: String, to column: PCodeTaskColumn) {
        let normalized = Self.normalizePath(projectPath)
        let all = tasks(for: normalized)
        guard let task = all.first(where: { $0.id == id }) else { return }
        switch column {
        case .backlog:
            guard task.sessionID.isEmpty, task.done else { return }
            setTaskDone(false, id: id, projectPath: normalized)
        case .running:
            guard task.sessionID.isEmpty, !task.done else { return }
            startTask(task, projectPath: normalized, switchToSession: false)
        case .needsYou:
            break
        case .done:
            setTaskDone(true, id: id, projectPath: normalized)
        }
    }

    @discardableResult
    /// Starts `task` in a new session. `addingPrompt` is appended to the task's body first, so
    /// the card keeps a record of everything the session was told; only once every check
    /// below passes, so a refused start leaves the card as it was.
    func startTask(
        _ task: PCodeTask,
        projectPath: String,
        switchToSession: Bool = true,
        addingPrompt: String = ""
    ) -> PCodeSessionPane? {
        let normalized = Self.normalizePath(projectPath)
        // Re-read from disk so we never double-start a card that was already claimed or started.
        var latest = PCodeTaskStore.get(id: task.id, projectPath: normalized) ?? task
        let blockers = PCodeTaskBoard.activeBlockers(for: latest, in: taskPrerequisites(for: normalized))
        guard blockers.isEmpty else {
            selectedPane?.composer?.showToast("Blocked by: \(blockers.map(\.title).joined(separator: ", "))")
            return nil
        }
        if panes.contains(where: { $0.launchedTaskID == latest.id || $0.composer?.pendingTaskID == latest.id }) {
            selectedPane?.composer?.showToast("Task \(latest.id) is already starting.")
            return nil
        }
        guard latest.sessionID.isEmpty, !latest.done else {
            if !latest.sessionID.isEmpty {
                _ = openSessionByID(latest.sessionID)
            }
            return nil
        }
        if PCodeTaskStore.isClaimed(id: latest.id, projectPath: normalized) {
            selectedPane?.composer?.showToast("Task \(latest.id) is already being started by another process.")
            return nil
        }
        let addition = addingPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !addition.isEmpty {
            let body = latest.body.trimmingCharacters(in: .whitespacesAndNewlines)
            latest.body = body.isEmpty ? addition : "\(body)\n\n\(addition)"
            guard let saved = saveTask(latest, projectPath: normalized) else {
                selectedPane?.composer?.showToast("Could not save task \(latest.id).")
                return nil
            }
            latest = saved
        }
        hiddenFolders.remove(normalized)
        collapsedFolders.remove(normalized)
        showingDirectoryPicker = false

        var args = ["--host", "--task", latest.id]
        if !PCodeNativeComposer.enabled, !latest.promptText.isEmpty {
            args += ["--", latest.promptText]
        }
        guard let pane = makePane(
            args: args,
            directory: normalized,
            projectPath: normalized,
            sessionID: nil,
            taskID: latest.id,
            model: latest.model,
            effort: latest.effort
        ) else { return nil }
        pane.openedLabel = latest.title
        pane.launchedTaskID = latest.id
        pane.launchGlideTaskID = latest.id
        adopt(pane)
        // One animated transaction: the backlog row leaves as the session row arrives, so the
        // shared `matchedGeometryEffect` id glides the row into its session slot.
        withAnimation(PCodeSidebarMotion.taskLaunchAnimation) {
            panes.insert(pane, at: 0)
        }
        // Drop the shared id once the glide has landed. No redraw needed: the next render
        // (e.g. a section move) reads the cleared value.
        DispatchQueue.main.asyncAfter(deadline: .now() + PCodeMotion.scaled(0.5)) { [weak pane] in
            pane?.launchGlideTaskID = nil
        }
        schedulePresize()
        saveOpen()
        if !latest.promptText.isEmpty {
            // Literal prompt submission: never treat leading `/` or `!` as a slash/shell command.
            _ = pane.composer?.submitPrompt(latest.promptText)
        }
        if switchToSession {
            select(pane)
        }
        syncWatchedTaskProjects()
        return pane
    }

    func takeTask(_ task: PCodeTask, in pane: PCodeSessionPane) {
        let project = projectPath(for: pane)
        let latest = PCodeTaskStore.get(id: task.id, projectPath: project) ?? task
        let blockers = PCodeTaskBoard.activeBlockers(for: latest, in: taskPrerequisites(for: project))
        guard blockers.isEmpty else {
            pane.composer?.showToast("Blocked by: \(blockers.map(\.title).joined(separator: ", "))")
            return
        }
        guard latest.sessionID.isEmpty, !latest.done else {
            pane.composer?.showToast("Task \(latest.id) is already started or done.")
            return
        }
        if PCodeTaskStore.isClaimed(id: latest.id, projectPath: project) {
            pane.composer?.showToast("Task \(latest.id) is already being started by another process.")
            return
        }
        guard let composer = pane.composer else {
            return
        }
        if let sid = pane.sessionID, !sid.isEmpty {
            _ = try? PCodeTaskStore.bindSession(sid, id: latest.id, projectPath: project)
            taskWatcher.reload(projectPath: project)
        } else {
            resources.pendingTakenTasks[pane.id, default: []].append((project: project, taskID: latest.id))
        }
        select(pane)
        if !latest.promptText.isEmpty {
            _ = composer.submitPrompt(latest.promptText)
        }
    }

    @discardableResult
    func openSessionByID(_ sessionID: String) -> PCodeSessionPane? {
        let needle = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return nil }
        if let pane = panes.first(where: { $0.sessionID == needle || ($0.sessionID?.hasPrefix(needle) ?? false) }) {
            select(pane)
            return pane
        }
        if let info = historyByID[needle] ?? allHistory.first(where: { $0.id == needle || $0.id.hasPrefix(needle) }) {
            open(info, select: true)
            return panes.first(where: { $0.sessionID == info.id })
        }
        selectedPane?.composer?.showToast("Session \(String(needle.prefix(8))) not found.")
        return nil
    }

    private func pane(forBoardCard card: PCodeBoardCard) -> PCodeSessionPane? {
        if let paneID = card.session?.paneID, let pane = panes.first(where: { $0.id == paneID }) {
            return pane
        }
        if let sid = card.sessionID, let pane = panes.first(where: { $0.sessionID == sid }) {
            return pane
        }
        return nil
    }

    @discardableResult
    func openBoardCard(_ card: PCodeBoardCard) -> PCodeSessionPane? {
        if let paneID = card.session?.paneID, let pane = panes.first(where: { $0.id == paneID }) {
            select(pane)
            return pane
        }
        if let sid = card.sessionID {
            return openSessionByID(sid)
        }
        return nil
    }

    static func canRetryBoardCard(
        _ card: PCodeBoardCard,
        connection: PCodeComposerSession.Connection?
    ) -> Bool {
        guard card.column != .done, card.task?.done != true,
              case .failed = connection else { return false }
        return true
    }

    func canRetryBoardCard(_ card: PCodeBoardCard) -> Bool {
        guard let pane = pane(forBoardCard: card) else { return false }
        return Self.canRetryBoardCard(card, connection: pane.composer?.connection)
    }

    func retryBoardCard(_ card: PCodeBoardCard) {
        guard canRetryBoardCard(card),
              let pane = pane(forBoardCard: card) else { return }
        pane.composer?.triggerManualReopen()
    }

    func returnBoardCardToBacklog(_ card: PCodeBoardCard) {
        guard let task = card.task, task.sessionID.isEmpty,
              let paneID = card.session?.paneID,
              let pane = panes.first(where: { $0.id == paneID }),
              pane.sessionID?.isEmpty ?? true else { return }
        close(pane, preserveLayout: true)
    }

    /// Re-lock dependent tasks when a session starts another turn, even off the board.
    private func reopenBoardTasks(sessionID: String) {
        forgetWork(sessionID)
        for (project, tasks) in tasksByProject {
            let linked = tasks.filter { $0.sessionID == sessionID && !$0.archived && $0.done }
            guard !linked.isEmpty else { continue }
            var decisions = PCodeBoardDecision.load(project)
            for task in linked {
                let key = "task:\(task.id)"
                guard let decision = decisions[key], decision.sessionID == sessionID, !decision.reason.isEmpty,
                      updateBoardTask(task, done: false, project: project) else { continue }
                decisions.removeValue(forKey: key)
                saveBoardDecisions(decisions, project: project)
            }
        }
    }

    func saveBoardDecisions(_ decisions: [String: PCodeBoardDecision], project: String) {
        guard let data = try? JSONEncoder().encode(decisions) else { return }
        UserDefaults.standard.set(data, forKey: PCodeBoardDecision.key(project))
        objectWillChange.send()
    }

    func setSessionDone(_ done: Bool, card: PCodeBoardCard, project: String) {
        guard let sid = card.sessionID, card.task == nil else { return }
        var decisions = PCodeBoardDecision.load(project)
        forgetWork(sid)
        decisions[card.id] = PCodeBoardDecision(sessionID: sid, date: Date(), reason: done ? "Marked done" : "")
        saveBoardDecisions(decisions, project: project)
    }

    func updateBoardTask(_ task: PCodeTask, done: Bool, project: String) -> Bool {
        guard PCodeTaskStore.get(id: task.id, projectPath: project) == task,
              (try? PCodeTaskStore.setDone(done, id: task.id, projectPath: project)) != nil else { return false }
        taskWatcher.reload(projectPath: project)
        return true
    }

    private func boardSessionSnapshot(
        for pane: PCodeSessionPane,
        sessionID: String,
        activity: PCodeSessionPane.Activity,
        resolution: PCodeSidebarStatus.Resolution
    ) -> PCodeBoardSessionSnapshot {
        let saved = info(for: pane)
        let plan = pane.composer?.state.plan ?? []
        let planCount = PCodePlanProgress.count(plan)
        let headline = PCodePlanProgress.headline(plan)
        let updated = sessionID.isEmpty
            ? (pane.lastResponseDate(saved: saved) ?? pane.sessionStartedAt)
            : pane.lastResponseDate(saved: saved)
        return PCodeBoardSessionSnapshot(
            sessionID: sessionID,
            paneID: pane.id,
            title: displayTitle(for: pane),
            activity: activity,
            failureReason: resolution.failureReason,
            isUnread: isUnread(.pane(pane)),
            isOpenPane: true,
            isHosted: pane.hostStatus != nil,
            worktreeName: saved?.worktreeName ?? pane.worktreeName,
            planCompleted: planCount.completed,
            planTotal: planCount.total,
            planHeadline: headline,
            updatedDate: updated,
            attention: sessionID.isEmpty ? nil : attention(for: sessionID)
        )
    }

    func boardColumns(for projectPath: String) -> [PCodeTaskColumn: [PCodeBoardCard]] {
        let normalized = Self.normalizePath(projectPath)
        guard !normalized.isEmpty else {
            return Dictionary(uniqueKeysWithValues: PCodeTaskColumn.allCases.map { ($0, []) })
        }
        let projectTasks = tasks(for: normalized)
        var snapshots: [PCodeBoardSessionSnapshot] = []
        var launchingSessions: [String: PCodeBoardSessionSnapshot] = [:]
        var seenSessionIDs = Set<String>()

        for pane in panes where self.projectPath(for: pane) == normalized {
            let resolution = statusResolution(for: .pane(pane))
            let taskID = [pane.launchedTaskID, pane.composer?.pendingTaskID]
                .compactMap { $0 }
                .first { !$0.isEmpty }
            if let sid = pane.sessionID, !sid.isEmpty {
                seenSessionIDs.insert(sid)
                let snapshot = boardSessionSnapshot(
                    for: pane,
                    sessionID: sid,
                    activity: resolution.activity,
                    resolution: resolution
                )
                snapshots.append(snapshot)
                if let taskID, launchingSessions[taskID]?.sessionID.isEmpty != false {
                    launchingSessions[taskID] = snapshot
                }
            } else if let taskID, launchingSessions[taskID] == nil {
                let activity = PCodeTaskBoard.launchingActivity(
                    resolution: resolution,
                    composerConnection: pane.composer?.connection,
                    composerIsBusy: pane.composer?.isBusy ?? false
                )
                launchingSessions[taskID] = boardSessionSnapshot(
                    for: pane,
                    sessionID: "",
                    activity: activity,
                    resolution: resolution
                )
            }
        }

        if let group = projectGroups.first(where: { $0.path == normalized }) {
            for hosted in group.hostedSessions where seenSessionIDs.insert(hosted.info.id).inserted {
                let resolution = statusResolution(for: .hosted(hosted))
                snapshots.append(PCodeBoardSessionSnapshot(
                    sessionID: hosted.info.id,
                    paneID: nil,
                    title: hosted.title,
                    activity: resolution.activity,
                    failureReason: resolution.failureReason,
                    isUnread: isUnread(.hosted(hosted)),
                    isOpenPane: false,
                    isHosted: true,
                    worktreeName: hosted.info.worktreeName,
                    planCompleted: 0,
                    planTotal: 0,
                    planHeadline: nil,
                    updatedDate: hosted.updatedDate,
                    attention: attention(for: hosted.info.id)
                ))
            }
            for saved in group.recentSessions where seenSessionIDs.insert(saved.id).inserted {
                let resolution = statusResolution(for: .recent(saved))
                snapshots.append(PCodeBoardSessionSnapshot(
                    sessionID: saved.id,
                    paneID: nil,
                    title: saved.label,
                    activity: resolution.activity,
                    failureReason: resolution.failureReason,
                    isUnread: isUnread(.recent(saved)),
                    isOpenPane: false,
                    isHosted: false,
                    worktreeName: saved.worktreeName,
                    planCompleted: 0,
                    planTotal: 0,
                    planHeadline: nil,
                    updatedDate: saved.updatedDate,
                    attention: attention(for: saved.id)
                ))
            }
        }

        let decisions = PCodeBoardDecision.load(normalized)
        let tracked = trackedWorkIndex.board[normalized] ?? [:]
        let referencedIDs = Set(projectTasks.map(\.sessionID).filter { !$0.isEmpty })
            .union(decisions.values.map(\.sessionID)).union(tracked.keys)
        for sid in referencedIDs where seenSessionIDs.insert(sid).inserted {
            if let saved = historyByID[sid] ?? allHistory.first(where: { $0.id == sid }) {
                let resolution = statusResolution(for: .recent(saved))
                snapshots.append(PCodeBoardSessionSnapshot(
                    sessionID: saved.id,
                    paneID: nil,
                    title: saved.label,
                    activity: resolution.activity,
                    failureReason: resolution.failureReason,
                    isUnread: isUnread(.recent(saved)),
                    isOpenPane: false,
                    isHosted: allHostStatuses[saved.id] != nil,
                    worktreeName: saved.worktreeName,
                    planCompleted: 0,
                    planTotal: 0,
                    planHeadline: nil,
                    updatedDate: saved.updatedDate,
                    attention: attention(for: saved.id)
                ))
            }
        }

        return PCodeTaskBoard.buildColumns(
            tasks: projectTasks,
            sessions: snapshots,
            launchingSessions: launchingSessions,
            decisions: decisions,
            trackedWork: tracked,
            policy: tracked.isEmpty ? .init() : .load(project: normalized)
        )
    }

    // MARK: Path & time helpers

    /// Memoized (see `PCodePathMemo`): `standardizingPath` stats the disk, and the
    /// sidebar normalizes every folder on each recompute.
    static func normalizePath(_ path: String) -> String {
        PCodePathMemos.workspacePaths(path)
    }

    static func uncachedNormalizePath(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        let standardized = (expanded as NSString).standardizingPath
        if standardized.count > 1, standardized.hasSuffix("/") {
            return String(standardized.dropLast())
        }
        return standardized
    }

    static func abbreviatePath(_ path: String) -> String {
        let home = normalizePath(NSHomeDirectory())
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    private static let isoWithFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let isoBasic: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    static func parseISO8601(_ iso: String) -> Date? {
        isoWithFractional.date(from: iso) ?? isoBasic.date(from: iso)
    }

    static func relativeTime(_ date: Date?, now: Date = Date()) -> String? {
        guard let date else { return nil }
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 { return "now" }
        if seconds < 3600 { return "\(seconds / 60)m" }
        if seconds < 86_400 { return "\(seconds / 3600)h" }
        if seconds < 86_400 * 14 { return "\(seconds / 86_400)d" }
        return "\(seconds / (86_400 * 7))w"
    }

    /// A row's metadata string: folder name (in the unread flat list) and how long ago it last answered.
    /// Worktree names are omitted from the sidebar to keep room for titles and status icons;
    /// the active worktree stays visible in the top titlebar.
    static func sessionSubtitle(
        folderName: String? = nil, worktreeName: String? = nil, updatedDate: Date?, now: Date = Date()
    ) -> String? {
        let parts = [folderName, relativeTime(updatedDate, now: now)]
            .compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: Sidebar actions

    static func reveal(_ directory: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: directory)])
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Delete a session for good, after asking (the Archived Sessions sheet offers it).
    func confirmDelete(info: PCodeSessionInfo) {
        confirm("Delete “\(info.label)” permanently?") { [weak self] in
            guard let self else { return }
            let wasDormant = self.dormant.contains { $0.id == info.id }
            if wasDormant { self.closeDormant(info.id) }
            // A hibernating host may still be letting go of it.
            self.runSessionCommand(.delete, id: info.id, retries: wasDormant ? 10 : 0)
        }
    }

    /// Archive a closed (recent or dormant) session at once: it is reversible
    /// from the Archived Sessions sheet, so nothing asks first.
    func archive(info: PCodeSessionInfo) {
        let wasDormant = dormant.contains { $0.id == info.id }
        if wasDormant { closeDormant(info.id) }
        // A hibernating host may still be letting go of it.
        runSessionCommand(.archive, id: info.id, retries: wasDormant ? 10 : 0)
    }

    /// Close an open pane, ending pcode in it, then archive its session. Only a
    /// pane mid-turn asks first: one click would otherwise end a running agent.
    func archive(pane: PCodeSessionPane) {
        guard let id = pane.sessionID else { return }
        let go: () -> Void = { [weak self, weak pane] in
            guard let self, let pane else { return }
            self.close(pane)
            // pcode lets go of the session a moment after its terminal closes.
            self.runSessionCommand(.archive, id: id, retries: 10)
        }
        guard pane.activity == .running else { return go() }
        let alert = NSAlert()
        alert.messageText = "Archive “\(displayTitle(for: pane))”?"
        alert.informativeText = "It is still running. Archiving closes it first, stopping pcode in it."
        alert.addButton(withTitle: "Archive")
        alert.addButton(withTitle: "Cancel")
        guard let window = alertWindow else { return }
        alert.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { go() } }
    }

    /// Put an archived session back in the sidebar.
    func restore(info: PCodeSessionInfo) {
        resources.archivedScheduleRuns.insert(info.id)
        runSessionCommand(.unarchive, id: info.id)
    }

    /// Show the Archived Sessions sheet.
    func presentArchivedSessions() {
        peek.dismiss(restoreFocus: false)
        showingDirectoryPicker = false
        // Next tick, once anything being dismissed has gone.
        DispatchQueue.main.async { self.showingArchivedSessions = true }
        reloadHistory()
    }

    // MARK: Dormant sessions (lazy restore, hibernation)

    /// The live host entry for `sessionID`, if any (a dormant session's host may still be stopping).
    func hostStatus(forSession sessionID: String) -> PCodeHostStatus? {
        allHostStatuses[sessionID]
    }

    /// Start a dormant session in a pane and show it.
    func wake(_ sessionID: String) {
        guard let info = dormant.first(where: { $0.id == sessionID }), pendingWakes[sessionID] == nil else { return }
        // Hibernated moments ago, its host may still be on its way out: a pane
        // would attach to it just before it goes. Wait for it, briefly, first.
        guard let pid = resources.releasing[sessionID], kill(pid, 0) == 0 else {
            resources.releasing[sessionID] = nil
            open(historyByID[sessionID] ?? info)
            return
        }
        if peek.target?.matches(paneID: nil, sessionID: sessionID) == true {
            peek.engage()
        }
        let key = PCodeUnread.key(sessionID: sessionID, paneID: nil)
        let fromClick = pendingSelection.rowKey == key
        afterWake(sessionID) { workspace in
            defer { workspace.pendingSelection.settle(key) }
            guard !fromClick || workspace.pendingSelection.rowKey == key,
                  let info = workspace.dormant.first(where: { $0.id == sessionID }),
                  workspace.includesProject(info.normalizedProjectPath) else { return }
            workspace.open(workspace.historyByID[sessionID] ?? info)
        }
    }

    /// The pane the peek last showed, stamped as shown when the peek moves off it.
    private var lastPeekedPaneID: UUID?
    /// How long `wake` waits for a releasing host; a released host closes in a second or two.
    private static let releaseWait: TimeInterval = 10

    // MARK: Open-session expiry

    /// "Open" is the working set, not everything ever opened: a dormant session left
    /// untouched this long closes to recents (`sweepExpiredOpen`).
    static let openIdleExpiry: TimeInterval = 3 * 86_400
    /// The same for one that still wants attention: an unread response, or left running.
    static let openAttentionExpiry: TimeInterval = 14 * 86_400

    /// Which of `candidates` (dormant sessions) have expired: none of the user's
    /// touches (`touched`) nor the session's own activity (`updated`) is recent enough.
    static func expiredOpenIDs(
        _ candidates: [PCodeSessionInfo], touched: [String: Date], unseen: Set<String>, now: Date
    ) -> Set<String> {
        Set(candidates.filter { info in
            let last = max(touched[info.id] ?? .distantPast, info.updatedDate ?? .distantPast)
            let wantsAttention = unseen.contains(info.id) || info.status == "running"
            return now.timeIntervalSince(last) > (wantsAttention ? openAttentionExpiry : openIdleExpiry)
        }.map(\.id))
    }

    /// Record that the user has `pane`'s session on screen (selected or peeked), as of
    /// `lastShownAt`. Only called when it really is shown: a pane's `lastShownAt` also
    /// starts at its creation, which is no sign the user looked.
    private func noteShown(_ pane: PCodeSessionPane?) {
        guard let pane, let id = pane.sessionID else { return }
        // Minute resolution: the reconcile tick calls this every few seconds.
        if pane.lastShownAt.timeIntervalSince(resources.openTouched[id] ?? .distantPast) >= 60 {
            resources.openTouched[id] = pane.lastShownAt
        }
    }

    /// Close expired dormant sessions to recents. Called as the window leaves the
    /// screen (`syncOcclusion`), so no row vanishes under the user; launch does the
    /// same in `reopen`.
    func sweepExpiredOpen(now: Date = Date()) {
        guard hasRestored, !resources.restoring, !restarting else { return }
        var inUse = Set<String>()
        for workspace in presentations {
            inUse.formUnion(workspace.pendingWakes.keys)
            if let id = workspace.peek.target?.sessionID { inUse.insert(id) }
        }
        let candidates = dormant.filter { !inUse.contains($0.id) && resources.releasing[$0.id] == nil }
        let expired = Self.expiredOpenIDs(
            candidates.map { historyByID[$0.id] ?? $0 }, touched: resources.openTouched, unseen: unseenIDs, now: now)
        if !expired.isEmpty {
            NSLog("pcode: closed %d expired open session(s) to recents", expired.count)
            closeDormant(ids: expired)
        }
    }

    /// Close a dormant session: it drops back to the recent list. Its host, if
    /// one is still letting go after hibernating, is stopped as `close` would.
    func closeDormant(_ sessionID: String) {
        closeDormant(ids: [sessionID])
    }

    /// Close several dormant sessions at once, saving and reloading once.
    private func closeDormant(ids: Set<String>) {
        let closing = ids.filter { id in dormant.contains { $0.id == id } }
        guard !closing.isEmpty else { return }
        dormant.removeAll { closing.contains($0.id) }
        for id in closing { peek.clearHover(sessionID: id) }
        resources.openTouched = resources.openTouched.filter { !closing.contains($0.key) }
        // As `stopHost` does per session, in one pass over the host records.
        for entry in PCodeSessionInfo.liveHostEntries() where closing.contains(entry.sessionID) {
            kill(entry.pid, SIGTERM)
        }
        saveOpen()
        reloadHistory()
    }

    private func confirm(_ message: String, detail: String? = nil, then action: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = [detail, "Its transcript and history are removed. This can't be undone."]
            .compactMap { $0 }.joined(separator: " ")
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        guard let window = alertWindow else { return }
        alert.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { action() } }
    }

    /// Where an alert goes: over a sheet that is up (the Archived Sessions
    /// sheet), else the workspace window.
    private var alertWindow: NSWindow? { window?.attachedSheet ?? window }

    /// `pcode --delete-session`/`--archive-session`/`--unarchive-session <id>`,
    /// each refusing a session still open in a process: retried while one is
    /// letting go of it.
    /// `quiet` is for housekeeping nobody asked for: a failure is not put in front of the user.
    private func runSessionCommand(
        _ action: PCodeSessionCommand, id: String, retries: Int = 0, quiet: Bool = false
    ) {
        guard PCode.valid(id, length: 1...64) else { return }
        let command = "\(PCodeWorkspaceMode.command) \(action.flag) \(PCode.shellQuoted(id))"
        let shell = PCodeWorkspaceMode.loginShell
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: shell)
            // A login shell, as the session terminals get: `pcode` is on its PATH.
            process.arguments = ["-l", "-c", command]
            let errors = Pipe()
            process.standardError = errors
            process.standardOutput = FileHandle.nullDevice
            var status: Int32 = -1
            if (try? process.run()) != nil {
                process.waitUntilExit()
                status = process.terminationStatus
            }
            let message = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            DispatchQueue.main.async {
                guard let self else { return }
                if status != 0, retries > 0, message.contains("open in another process") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        self.runSessionCommand(action, id: id, retries: retries - 1, quiet: quiet)
                    }
                    return
                }
                if status == 0, action != .unarchive {
                    self.unseenIDs.remove(id)
                    // An archived session keeps its star for when it is restored.
                    if action == .delete { self.starredSessionIDs.remove(id) }
                    self.peek.clearHover(sessionID: id)
                }
                self.reloadHistory()
                guard status != 0, !quiet else { return }
                let alert = NSAlert()
                alert.messageText = action.failureTitle
                alert.informativeText = message.isEmpty ? "pcode exited with status \(status)." : message
                if let window = self.alertWindow { alert.beginSheetModal(for: window) } else { alert.runModal() }
            }
        }
    }

    /// Tell each terminal's renderer whether it is on screen, as Ghostty's own
    /// windows do: a hidden session must not keep drawing frames that
    /// compete with the one being watched.
    func syncOcclusion() {
        let nextActivityState: PCodeWindowActivityState = {
            guard windowVisible() else { return .hidden }
            if let window {
                return MainActor.assumeIsolated {
                    PCodeWindowActivityState.current(for: window)
                }
            }
            return .active
        }()
        let wasVisible = windowVisibility.onScreen
        windowVisibility.update(activityState: nextActivityState)
        let isVisible = nextActivityState.isVisible
        if wasVisible && !isVisible {
            // Out of sight: stale open rows can leave without moving anything under the user.
            sweepExpiredOpen()
        }
        if !wasVisible && isVisible {
            // The periodic history reload skips a hidden window: catch up now.
            if hasRestored, !resources.restoring,
               Date().timeIntervalSince(resources.lastHistoryReload) >= Self.historyReconcileInterval {
                reloadHistory()
            }
        }
        // Occlusion is a property of the live surface, not the window which
        // delivered this notification. Include the other visible windows too.
        let visibleWindows = presentations.filter { $0.windowVisibility.onScreen }
        let visibleIDs = Set(visibleWindows.flatMap { workspace -> [UUID] in
            var ids = [workspace.peek.target?.paneID]
            if workspace.spaceLayout.visible.contains(.sessions) {
                ids += [workspace.selected, workspace.alongsideID]
            }
            return ids.compactMap { $0 }
        })
        let visibleShells = visibleWindows.compactMap { workspace in
            workspace.spaceLayout.visible.contains(.terminal) ? workspace.terminalPane?.shell : nil
        }
        for pane in panes {
            let sessionVisible = visibleIDs.contains(pane.id)
            let activeShell = pane.shell
            for view in pane.surfaces {
                // Background shell tabs aren't mounted, so keep them occluded.
                let backgroundTab = view !== activeShell && pane.shells.contains { $0 === view }
                let visible = !backgroundTab && (sessionVisible || visibleShells.contains { $0 === view })
                // Always sent: a new surface's flag starts false while its
                // renderer starts visible, so comparing would skip hiding it.
                guard let surface = view.surface else { continue }
                ghostty_surface_set_occlusion(surface, visible)
                view.isWindowVisible = visible
            }
        }
    }

    // MARK: Hidden panes' sizes

    /// The session area's size, measured by the view; hidden panes are sized to it.
    var detailSize: CGSize = .zero {
        didSet { if detailSize != oldValue { schedulePresize() } }
    }

    private var presizeWork: DispatchWorkItem?

    /// Presize once things settle: not on every frame of a live window resize
    /// (each one reflows every hidden terminal and signals every hidden pcode),
    /// and after a newly shown pane has been laid out, so it can be measured.
    func schedulePresize() {
        presizeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.presizeHidden() }
        presizeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    /// Give every hidden pane's terminals the size they will have when shown.
    ///
    /// A hidden pane is in no window, so nothing lays its terminals out: they
    /// keep the size they were made with (a few dozen columns), pcode in them
    /// draws to that, and showing one reflows everything at once. Sized to
    /// match the shown pane, showing it changes nothing.
    func presizeHidden() {
        guard let window, detailSize.width > 0, detailSize.height > 0 else { return }
        let scale = window.backingScaleFactor
        let shown = selectedPane
        let shownCard = shown?.surface?.existingPCodeDrawer?.isOpen == true
            ? nil
            : Self.pixels(shown?.surface)
        for pane in panes where pane.id != selected && pane.id != alongsideID && otherOwner(of: pane) == nil {
            guard let surface = pane.surface else { continue }  // Native: no terminal to size.
            let cell = surface.cellSize.height > 0 ? surface.cellSize.height : 18
            let heightPx = UInt32(max(1, PCodeDock.cardHeight(rows: PCodeDock.gridRows, cell: cell) * scale))
            let card: (UInt32, UInt32)
            if let drawer = surface.existingPCodeDrawer, drawer.isOpen {
                let h = PCodeDock.horizontalLayout(
                    in: detailSize.width,
                    drawerOpen: true,
                    drawerFraction: drawer.fraction)
                card = (UInt32(max(1, h.cardWidth * scale)), heightPx)
            } else {
                let h = PCodeDock.horizontalLayout(in: detailSize.width)
                card = shownCard ?? (UInt32(max(1, h.cardWidth * scale)), heightPx)
            }
            Self.setSize(surface, card, scale: scale)
        }
    }

    private static func pixels(_ view: Ghostty.SurfaceView?) -> (UInt32, UInt32)? {
        guard let view, view.window != nil, let surface = view.surface else { return nil }
        let size = ghostty_surface_size(surface)
        guard size.width_px > 0, size.height_px > 0 else { return nil }
        return (size.width_px, size.height_px)
    }

    private static func setSize(_ view: Ghostty.SurfaceView, _ pixels: (UInt32, UInt32), scale: CGFloat) {
        guard let surface = view.surface, view.window == nil else { return }
        let current = ghostty_surface_size(surface)
        guard current.width_px != pixels.0 || current.height_px != pixels.1 else { return }
        ghostty_surface_set_content_scale(surface, scale, scale)
        ghostty_surface_set_size(surface, pixels.0, pixels.1)
    }

    private func adopt(_ pane: PCodeSessionPane) {
        // The creating presentation may disappear before the first turn. Bind
        // callbacks to the long-lived owner and resolve UI targets at delivery.
        if let sharedOwner { return sharedOwner.adopt(pane) }
        MainActor.assumeIsolated {
            pane.filesStore.willNavigate = { [weak self, weak pane] destination in
                guard let pane, let self = self?.presentation(for: pane), !self.showingBoard else { return }
                if self.alongsidePane === pane {
                    // Only the main pane mounts an inspector. Selection records the split for Back.
                    self.select(pane)
                    return
                }
                guard self.selectedPane === pane else { return }
                if self.showingConductor || !destination.isVisible(in: pane) {
                    self.leaveNavigationLocation()
                }
            }
        }
        if let id = pane.sessionID {
            if unseenIDs.contains(id) { pane.unseen = true }
            if resources.lastSeenTurns[id] == nil {
                resources.lastSeenTurns[id] = historyByID[id]?.turns ?? 0
            }
        }
        let initialKey = PCodeUnread.key(sessionID: pane.sessionID, paneID: pane.id)
        resources.activityTracker.record(key: initialKey, activity: activity(for: .pane(pane)))
        pane.onTurnStarted = { [weak self, weak pane] in
            guard let self, let pane else { return }
            self.clearAcknowledgedFailure(for: pane)
        }
        pane.onTurnFinished = { [weak self, weak pane] in
            guard let pane, let self = self?.presentation(for: pane) else { return }
            if PCodeUnread.finishedResponseStaysRead(viewed: self.isViewed(pane), alreadyUnread: pane.unseen) {
                self.markSeen(pane)
            } else {
                self.markUnseen(pane)
                // Watching it with something older unread: reading starts counting now.
                if pane.id == self.selected {
                    self.restartDwell()
                }
            }
            self.scheduleHistoryReload()
        }
        var previousActivity = pane.activity
        pane.onActivityChange = { [weak self, weak pane] in
            guard let self = pane.flatMap({ self?.presentation(for: $0) }) ?? self else { return }
            if let pane {
                let old = previousActivity
                previousActivity = pane.activity
                if old != pane.activity, let id = pane.sessionID {
                    if old == .waiting { self.resolveAlerts(sessionID: id, kinds: ["approval"]) }
                    if pane.activity == .waiting, old == .running {
                        self.announceTransition(sessionID: id, title: pane.title, kind: "approval")
                    } else if pane.activity == .failed, pane.hasUnannouncedFailure {
                        if self.announceTransition(sessionID: id, title: pane.title, kind: "failed") {
                            pane.hasUnannouncedFailure = false
                        }
                    } else if pane.activity == .idle, old == .running, pane.hostStatus?.outcome != "cancelled" {
                        self.announceTransition(sessionID: id, title: pane.title, kind: "completed")
                    }
                }
                let key = PCodeUnread.key(sessionID: pane.sessionID, paneID: pane.id)
                let resolved = self.activity(for: .pane(pane))
                self.resources.activityTracker.record(key: key, activity: resolved)
                if resolved == .running, old != .running, let id = pane.sessionID {
                    self.reopenBoardTasks(sessionID: id)
                }
                if pane.id == self.selected { self.captureSelectedPosition() }
            }
            // Folder headers always surface live running/waiting/failed dots (collapsed or expanded).
            self.syncKeepAwake()
            self.resources.objectWillChange.send()
        }
        // Sending a prompt in a session is as deliberate as reading gets, and resolves prior errors.
        pane.composer?.onUserSubmit = { [weak self, weak pane] in
            guard let pane, let self = self?.presentation(for: pane) else { return }
            let key = PCodeUnread.key(sessionID: pane.sessionID, paneID: pane.id)
            if self.statusGroupSticky?.key == key {
                self.statusGroupSticky = nil
            }
            self.markSeen(pane)
            self.clearAcknowledgedFailure(for: pane)
            pane.dismissFailure()
        }
        pane.onBlankEnded = { [weak self] in
            // The draft row becomes a session row, sorted with the others.
            self?.resources.objectWillChange.send()
        }
    }

    // MARK: Unread responses

    /// Whether the user is looking at `pane`: it is the one shown, in the key
    /// window (no window is key while the app is in the background), and that
    /// window is on screen (a locked screen or asleep display leaves it key).
    private func isViewed(_ pane: PCodeSessionPane) -> Bool {
        pane.id == selected && (window?.isKeyWindow ?? false) && windowVisible()
            && spaceLayout.visible.contains(.sessions) && !isConductorSplitOverlay
    }

    /// Whether a host's `unseen` flag still stands (not answered with Mark as Read).
    private func hostReportsUnseen(_ host: PCodeHostStatus) -> Bool {
        PCodeUnread.hostReportsUnseen(host, dismissedHostTokens: resources.hostUnseenDismissed)
    }

    private func markUnseen(_ pane: PCodeSessionPane) {
        if !pane.unseen {
            pane.unseen = true
            objectWillChange.send()  // collapsed folder headers
        }
        if let id = pane.sessionID {
            resources.hostUnseenDismissed[id] = nil
            if !unseenIDs.contains(id) { unseenIDs.insert(id) }
        }
        if pane.id == selected { captureSelectedPosition() }
    }

    private func markSeen(_ pane: PCodeSessionPane) {
        if let id = pane.sessionID, notificationWatcher.isViewingSession?(id) == true {
            MainActor.assumeIsolated { notificationWatcher.acknowledge(sessionID: id) }
        }
        if pane.unseen {
            pane.unseen = false
            objectWillChange.send()
        }
        if let id = pane.sessionID {
            let liveHost = allHostStatuses[id] ?? pane.hostStatus
            let stoppedEntry = liveHost == nil ? PCodeHostStatus.stoppedUnseenEntry(forSessionID: id) : nil
            PCodeUnread.applyMarkRead(
                sessionID: id,
                diskTurns: PCodeSessionInfo.diskTurnCount(sessionID: id),
                savedTurns: historyByID[id]?.turns,
                liveHost: liveHost,
                stoppedEntry: stoppedEntry,
                unseenIDs: &unseenIDs,
                lastSeenTurns: &resources.lastSeenTurns,
                dismissedHostTokens: &resources.hostUnseenDismissed,
                stoppedAbsorbed: &resources.stoppedUnseenAbsorbed
            )
        }
    }

    /// pcode switched the pane to another session (`/resume`, `/new`, or its
    /// first report): carry an unseen response over to the new ID.
    private func sessionIDChanged(_ pane: PCodeSessionPane, from old: String?) {
        guard old != pane.sessionID else { return }
        if let id = pane.sessionID, resources.lastSeenTurns[id] == nil {
            resources.lastSeenTurns[id] = historyByID[id]?.turns ?? 0
        }
        let oldKey = PCodeUnread.key(sessionID: old, paneID: pane.id)
        let newKey = PCodeUnread.key(sessionID: pane.sessionID, paneID: pane.id)
        if old == nil {
            // First session ID binding for a newly created pane (`p:<uuid> -> s:<id>`).
            if let id = pane.sessionID, !pane.resuming,
               historyByID[id] == nil || (historyByID[id]?.createdDate ?? .distantPast) >= pane.sessionStartedAt {
                resources.stableSessionOrder.bindDraft(pane.sessionStartedAt, to: id)
            }
            resources.activityTracker.remap(from: oldKey, to: newKey)
            if let sticky = unreadFilterSticky, sticky == oldKey {
                unreadFilterSticky = newKey
            }
            if statusGroupSticky?.key == oldKey { statusGroupSticky?.key = newKey }
        } else {
            // Switching sessions in-place (`/resume`, `/new`): do not carry over old session pins.
            if unreadFilterSticky == oldKey { unreadFilterSticky = nil }
            if statusGroupSticky?.key == oldKey { statusGroupSticky = nil }
        }
        publishHistory()  // The open set changed without `panes` changing.
        // Recompute sidebar grouping/sorting even when `history` itself didn't change.
        objectWillChange.send()
        // A response that ended before the new ID arrived belongs to it, not the old one.
        let carried = pane.unseen && (old.map { unseenIDs.contains($0) } ?? true)
        if let old, carried { unseenIDs.remove(old) }
        if carried || pane.sessionID.map(unseenIDs.contains) == true {
            markUnseen(pane)
            if pane.id == selected { restartDwell() }
        } else if pane.unseen {
            pane.unseen = false
            objectWillChange.send()
        }
    }

    private func statusPosition(for pane: PCodeSessionPane) -> PCodeSidebarStickyRow? {
        guard showsStatusSections else { return nil }
        let row = PCodeSidebarRow.pane(pane)
        return PCodeSidebarGrouping.sticky(
            forSelectedKey: row.key, isDraft: pane.isBlank, activity: activity(for: row),
            waitingSince: resources.activityTracker.waitingSince[row.key], finishedAt: responseDate(for: row),
            runningSince: resources.activityTracker.runningSince[row.key], recencyDate: recencyDate(for: row),
            workStatus: row.sessionID.flatMap { reviewItems[$0]?.snapshot.status },
            isUnread: isUnread(row), inProject: sidebarGroupMode == .project
        )
    }

    /// A turn or new request can arrive while already selected. Remember promotions
    /// so resolving that request doesn't send the selection back to its prior queue.
    private func captureSelectedPosition() {
        guard let pane = selectedPane, let position = statusPosition(for: pane) else { return }
        let next = statusGroupSticky?.promoting(to: position) ?? position
        if next != statusGroupSticky { statusGroupSticky = next }
    }

    /// The window became key or came on screen: the session it shows starts being read.
    func selectedMaybeSeen() {
        // A session can finish while its window is in the background, without a remount.
        if let pane = selectedPane, pane.unseen, pane.newDividerPosition == nil, isViewed(pane),
           let position = pane.sessionID.flatMap({ resources.lastSeenPositions[$0] })
            .flatMap(PCodeNewDivider.Position.init(encoded:)) {
            pane.newDividerPosition = position
            let completed = pane.activity == .idle
            pane.shownTranscript?.transcriptDocumentView.showNewDivider(
                after: position, scroll: completed, preferAnswer: completed, previous: pane.previousReadingPosition)
        }
        captureSelectedPosition()
        restartDwell()
    }

    /// The window stopped being key: nobody is reading, and what the session showed
    /// then is what the user has seen of it.
    func windowStoppedViewing() {
        cancelDwell()
        guard let pane = selectedPane else { return }
        recordLastSeen(pane)
        if !pane.unseen, pane.newDividerPosition != nil {
            pane.newDividerPosition = nil
            pane.shownTranscript?.transcriptDocumentView.showNewDivider(after: nil, scroll: false)
        }
    }

    private func cancelDwell() {
        dwellWork?.cancel()
        dwellWork = nil
        viewedSince = nil
    }

    /// Count the selected session as read once it has been viewed for `PCodeUnread.dwell`.
    /// Restarted whenever what is viewed changes, so stepping past a session with the
    /// next-session shortcuts never reads it.
    private func restartDwell() {
        cancelDwell()
        guard let pane = selectedPane, isViewed(pane) else { return }
        if !pane.unseen {
            guard let id = pane.sessionID, notificationWatcher.isViewingSession?(id) == true,
                  notificationWatcher.history.contains(where: {
                      $0.sessionID == id && !notificationWatcher.readIDs.contains($0.id)
                  }) else { return }
        }
        viewedSince = Date()
        let id = pane.id
        let work = DispatchWorkItem { [weak self] in
            guard let self, let pane = self.selectedPane, pane.id == id, self.isViewed(pane),
                  PCodeUnread.dwellElapsed(viewedSince: self.viewedSince, now: Date()) else { return }
            self.viewedSince = nil
            if pane.unseen {
                self.markSeen(pane)
            } else if let id = pane.sessionID, self.notificationWatcher.isViewingSession?(id) == true {
                MainActor.assumeIsolated { self.notificationWatcher.acknowledge(sessionID: id) }
            }
        }
        dwellWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + PCodeUnread.dwell, execute: work)
    }

    /// The user scrolled `pane`'s transcript to its end: read at once.
    func userReachedTranscriptEnd(_ pane: PCodeSessionPane) {
        if pane.unseen, isViewed(pane) { markSeen(pane) }
    }

    /// Remember how much of `pane`'s transcript the user has seen, as they leave it
    /// read. Left unread (stepped past), what they had seen before still stands.
    private func recordLastSeen(_ pane: PCodeSessionPane) {
        guard !pane.unseen, let id = pane.sessionID,
              let document = pane.shownTranscript?.transcriptDocumentView else { return }
        let prompts = document.mainPromptCount
        guard prompts > 0 else { return }
        pane.previousReadingPosition = document.navigationPosition(snapshotBottom: true)
        resources.lastSeenPositions[id] = PCodeNewDivider.Position(
            prompts: prompts, complete: pane.activity != .running && pane.activity != .waiting).encoded
    }

    /// Context menu or shortcut: mark a session unread or read, whatever kind of row shows it.
    func setUnread(_ unread: Bool, row: PCodeSidebarRow) {
        if let sid = row.sessionID {
            peek.clearHover(sessionID: sid)
        }
        if !unread, let id = row.sessionID {
            MainActor.assumeIsolated { notificationWatcher.acknowledge(sessionID: id) }
        }
        // Explicit actions may move a row; the automatic read dwell never releases it.
        if statusGroupSticky?.key == row.key {
            statusGroupSticky = nil
        }
        if case .pane(let pane) = row {
            peek.clearHover(paneID: pane.id)
            if unread { markUnseen(pane) } else { markSeen(pane) }
            if pane.id == selected { cancelDwell() }
            if !unread { pruneExpandedActiveForkParents() }
            return
        }
        guard let id = row.sessionID else { return }
        if unread {
            resources.hostUnseenDismissed[id] = nil
            unseenIDs.insert(id)
        } else {
            let liveHost: PCodeHostStatus?
            if case .hosted(let hosted) = row {
                liveHost = allHostStatuses[id] ?? hosted.host
            } else {
                liveHost = allHostStatuses[id]
            }
            let stoppedEntry = liveHost == nil ? PCodeHostStatus.stoppedUnseenEntry(forSessionID: id) : nil
            PCodeUnread.applyMarkRead(
                sessionID: id,
                diskTurns: PCodeSessionInfo.diskTurnCount(sessionID: id),
                savedTurns: historyByID[id]?.turns,
                liveHost: liveHost,
                stoppedEntry: stoppedEntry,
                rowTurns: row.sessionTurns ?? 0,
                unseenIDs: &unseenIDs,
                lastSeenTurns: &resources.lastSeenTurns,
                dismissedHostTokens: &resources.hostUnseenDismissed,
                stoppedAbsorbed: &resources.stoppedUnseenAbsorbed
            )
            pruneExpandedActiveForkParents()
        }
    }

    /// Whether ⌥⌘U / Window > Mark as Unread can act on the selected session right now.
    var canToggleSelectedUnread: Bool {
        !showingDirectoryPicker
            && !showingBoard
            && !showingGlobalBrowser
            && window?.attachedSheet == nil
            && selectedPane.map { !$0.isBlank } == true
    }

    /// ⌥⌘U / Window > Mark as Unread (or Mark as Read): toggle the selected session's unread state.
    func toggleSelectedUnread() {
        guard canToggleSelectedUnread, let pane = selectedPane else { return }
        setUnread(!pane.unseen, row: .pane(pane))
    }

    // MARK: Row status and error acknowledgment

    /// Disk-derived + live-overlaid status for any sidebar row.
    func statusResolution(for row: PCodeSidebarRow) -> PCodeSidebarStatus.Resolution {
        switch row {
        case .pane(let pane):
            let saved = info(for: pane)
            let host = pane.hostStatus ?? pane.sessionID.flatMap { allHostStatuses[$0] }
            let browserWaiting = Thread.isMainThread
                ? MainActor.assumeIsolated { pane.browserStore.hasAnyTabPaused }
                : false
            let liveActivity: PCodeSessionPane.Activity = browserWaiting ? .waiting : pane.activity
            let ack = pane.sessionID.flatMap { acknowledgedFailures[$0] }
            let isLocked = pane.sessionID.map(lockedRunningIDs.contains) ?? false
            return PCodeSidebarStatus.resolve(
                paneActivity: liveActivity,
                paneFailureReason: pane.liveFailureReason,
                host: host,
                info: saved,
                isLockHeld: isLocked,
                acknowledgedToken: ack,
                paneErrorDismissed: pane.paneErrorDismissed,
                attention: pane.sessionID.flatMap { sessionAttention[$0] })
        case .dormant(let info):
            let latest = historyByID[info.id] ?? info
            return PCodeSidebarStatus.resolve(
                host: allHostStatuses[info.id],
                info: latest,
                isLockHeld: lockedRunningIDs.contains(info.id),
                acknowledgedToken: acknowledgedFailures[info.id],
                attention: sessionAttention[info.id])
        case .hosted(let hosted):
            let latest = historyByID[hosted.id] ?? hosted.info
            return PCodeSidebarStatus.resolve(
                host: hosted.host,
                info: latest,
                isLockHeld: lockedRunningIDs.contains(hosted.id),
                acknowledgedToken: acknowledgedFailures[hosted.id],
                attention: sessionAttention[hosted.id])
        case .recent(let info):
            let latest = historyByID[info.id] ?? info
            return PCodeSidebarStatus.resolve(
                host: allHostStatuses[info.id],
                info: latest,
                isLockHeld: lockedRunningIDs.contains(info.id),
                acknowledgedToken: acknowledgedFailures[info.id],
                attention: sessionAttention[info.id])
        }
    }

    func activity(for row: PCodeSidebarRow) -> PCodeSessionPane.Activity {
        statusResolution(for: row).activity
    }

    /// Clear or restore a session's error state (context menu or inline Dismiss button).
    func setErrorAcknowledged(_ acknowledged: Bool, row: PCodeSidebarRow) {
        if let sid = row.sessionID {
            peek.clearHover(sessionID: sid)
            if acknowledged { resolveAlerts(sessionID: sid, kinds: ["failed"]) }
        }
        if case .pane(let pane) = row {
            peek.clearHover(paneID: pane.id)
            pane.paneErrorDismissed = acknowledged
            if acknowledged {
                pane.dismissFailure()
                pane.composer?.dismissAuthRetry()
            } else {
                pane.restoreFailure()
            }
            if let id = pane.sessionID {
                if acknowledged {
                    let host = pane.hostStatus ?? allHostStatuses[id]
                    if let token = PCodeSidebarStatus.currentFailureToken(host: host, info: historyByID[id]) {
                        acknowledgedFailures[id] = token
                    }
                } else {
                    acknowledgedFailures.removeValue(forKey: id)
                }
            }
            if acknowledged { pruneExpandedActiveForkParents() }
            objectWillChange.send()
            return
        }
        guard let id = row.sessionID else { return }
        if acknowledged {
            let host = allHostStatuses[id]
            if let token = PCodeSidebarStatus.currentFailureToken(host: host, info: historyByID[id]) {
                acknowledgedFailures[id] = token
            }
            pruneExpandedActiveForkParents()
        } else {
            acknowledgedFailures.removeValue(forKey: id)
        }
        objectWillChange.send()
    }

    /// Forget any persisted error acknowledgment for `pane`'s session when a new turn starts or the user submits.
    private func clearAcknowledgedFailure(for pane: PCodeSessionPane) {
        pane.paneErrorDismissed = false
        if let id = pane.sessionID, acknowledgedFailures[id] != nil {
            acknowledgedFailures.removeValue(forKey: id)
        }
    }

    func isUnread(_ row: PCodeSidebarRow) -> Bool {
        PCodeProjectGroup.isUnread(row, unseenIDs: unseenIDs)
    }

    /// A temporary view filter, never applied to discovery, counts or other sidebar modes.
    @Published var hideInactiveProjects = false

    var sidebarProjectGroups: [PCodeProjectGroup] {
        let groups = projectGroups
        guard hideInactiveProjects else { return groups }
        let pinned = Set(pinnedFolders)
        return groups.filter { group in
            pinned.contains(group.path) || group.hasWorkspaceContent(unseen: unseenIDs) { id in
                reviewItems[id]?.snapshot.status.needsAction == true
            }
        }
    }

    /// Every session row, in sidebar order (as the current Group By lays them out).
    var sidebarRows: [PCodeSidebarRow] {
        switch sidebarGroupMode {
        case .status:
            return flatSidebarSections().flatMap { $0.entries.map(\.row) }
        case .none:
            return ungroupedSidebarRows.map(\.row)
        case .project:
            return sidebarProjectGroups.flatMap { laidOutRows(for: $0, collapsedParents: []).map(\.row) }
        }
    }

    /// Group By None: every session across all folders, drafts first, then most recent first.
    var ungroupedSidebarRows: [(row: PCodeSidebarRow, folder: String, folderPath: String)] {
        var seenKeys: Set<String> = []
        var entries: [(row: PCodeSidebarRow, folder: String, folderPath: String, isDraft: Bool, date: Date)] = []
        for group in projectGroups {
            let drafts = group.draftPaneIDs
            for row in group.visualRows where seenKeys.insert(row.key).inserted {
                var isDraft = false
                if case .pane(let pane) = row { isDraft = drafts.contains(pane.id) }
                entries.append((row, group.name, group.abbreviatedPath, isDraft, recentActivityDate(for: row) ?? .distantPast))
            }
        }
        // Stable: ties keep folder order.
        let ordered = entries.enumerated().sorted { a, b in
            if a.element.isDraft != b.element.isDraft { return a.element.isDraft }
            if a.element.date != b.element.date { return a.element.date > b.element.date }
            return a.offset < b.offset
        }
        return ordered.map { (row: $0.element.row, folder: $0.element.folder, folderPath: $0.element.folderPath) }
    }

    /// Status sections across all projects, before disclosure and idle history limits.
    typealias FlatSidebarSection = (kind: PCodeSidebarFlatSectionKind, liveCount: Int, entries: [(row: PCodeSidebarRow, folder: String, folderPath: String)])

    func flatSidebarSections() -> [FlatSidebarSection] {
        var entries: [(row: PCodeSidebarRow, folder: String, folderPath: String)] = []
        var candidates: [PCodeSidebarGrouping.Candidate<Int>] = []
        var seenKeys: Set<String> = []
        for group in projectGroups {
            let starred = group.starredSessionIDs
            let drafts = group.draftPaneIDs
            for row in group.visualRows {
                guard seenKeys.insert(row.key).inserted else { continue }
                let idx = entries.count
                entries.append((row: row, folder: group.name, folderPath: group.abbreviatedPath))
                let isDraft: Bool
                if case .pane(let pane) = row {
                    isDraft = drafts.contains(pane.id)
                } else {
                    isDraft = false
                }
                let isStarred = row.sessionID.map(starred.contains) == true
                let resolvedActivity = group.rowActivities[row.key] ?? activity(for: row)
                candidates.append(PCodeSidebarGrouping.Candidate(
                    id: idx,
                    key: row.key,
                    sessionID: row.sessionID,
                    forkedFrom: forkedFrom(for: row),
                    isDraft: isDraft,
                    isStarred: isStarred,
                    activity: resolvedActivity,
                    workStatus: row.sessionID.flatMap { reviewItems[$0]?.snapshot.status },
                    isUnread: isUnread(row),
                    waitingSince: resources.activityTracker.waitingSince[row.key],
                    finishedAt: responseDate(for: row),
                    runningSince: resources.activityTracker.runningSince[row.key],
                    recencyDate: recencyDate(for: row),
                    createdDate: createdDate(for: row)
                ))
            }
        }
        return PCodeSidebarGrouping.flatSections(candidates, sticky: statusGroupSticky).map { section in
            (kind: section.kind, liveCount: section.liveCount, entries: section.ids.map { entries[$0] })
        }
    }

    /// Parent session ID for a sidebar row, when it was forked from another session.
    func forkedFrom(for row: PCodeSidebarRow) -> String? {
        switch row {
        case .pane(let pane):
            return pane.forkedFrom ?? info(for: pane)?.forkedFrom ?? pane.hostStatus?.forkedFrom
        case .dormant(let info), .recent(let info):
            return info.forkedFrom
        case .hosted(let hosted):
            return hosted.info.forkedFrom ?? hosted.host.forkedFrom
        }
    }

    /// Display title for any sidebar row (used for fork tooltips and Fork sheet headers).
    func displayTitle(for row: PCodeSidebarRow) -> String {
        switch row {
        case .pane(let pane):
            return displayTitle(for: pane)
        case .dormant(let info):
            let host = hostStatus(forSession: info.id)
            return Self.displayTitle(paneTitle: host?.title ?? "", savedLabel: info.label)
        case .hosted(let hosted):
            return hosted.title
        case .recent(let info):
            return info.label
        }
    }

    /// Toggle whether `sessionID`'s nested forks are collapsed in Idle / Classic mode.
    func toggleForkCollapsed(_ sessionID: String) {
        peek.clearHoverAndUnpinned()
        if collapsedForkParents.contains(sessionID) {
            collapsedForkParents.remove(sessionID)
        } else {
            collapsedForkParents.insert(sessionID)
            expandedActiveForkParents.remove(sessionID)
        }
    }

    /// Toggle whether `sessionID`'s quiet/idle forks are expanded while its family is in an
    /// active status section (`Inbox` / `Running`).
    func toggleActiveForksExpanded(_ sessionID: String) {
        peek.clearHoverAndUnpinned()
        if expandedActiveForkParents.contains(sessionID) {
            expandedActiveForkParents.remove(sessionID)
        } else {
            expandedActiveForkParents.insert(sessionID)
        }
    }

    /// Expand `sessionID` and its fork ancestors inside active status sections (used when
    /// creating an idle background fork under a parent in `Inbox` / `Running`).
    private func revealActiveFork(sessionID: String) {
        var current: String? = sessionID
        var seen: Set<String> = []
        while let sid = current, !sid.isEmpty, seen.insert(sid).inserted {
            expandedActiveForkParents.insert(sid)
            current = panes.first(where: { $0.sessionID == sid })?.forkedFrom
                ?? historyByID[sid]?.forkedFrom
                ?? hostStatus(forSession: sid)?.forkedFrom
        }
    }

    /// Drop stale `expandedActiveForkParents` entries once their family leaves `Inbox`/`Running`,
    /// so quiet forks start neatly folded again the next time the family becomes active.
    private func pruneExpandedActiveForkParents() {
        guard !expandedActiveForkParents.isEmpty else { return }
        guard sidebarSortMode == .byStatus else {
            expandedActiveForkParents.removeAll()
            return
        }
        var activeSectionSessionIDs: Set<String> = []
        for group in projectGroups {
            let rows = group.visualRows
            let sections = statusFamilySections(for: group, rows: rows)
            for section in sections where section.kind == .needsYou || section.kind == .running {
                for idx in section.ids {
                    if let sid = rows[idx].sessionID, !sid.isEmpty {
                        activeSectionSessionIDs.insert(sid)
                    }
                }
            }
        }
        let pruned = expandedActiveForkParents.intersection(activeSectionSessionIDs)
        if pruned != expandedActiveForkParents {
            expandedActiveForkParents = pruned
        }
    }

    /// Compute conveyor-belt `FamilySection`s for `group` and its `rows`.
    private func statusFamilySections(
        for group: PCodeProjectGroup,
        rows: [PCodeSidebarRow]
    ) -> [PCodeSidebarGrouping.FamilySection<Int>] {
        let starred = group.starredSessionIDs
        let drafts = group.draftPaneIDs
        let candidates: [PCodeSidebarGrouping.Candidate<Int>] = rows.enumerated().map { idx, row in
            let isDraft: Bool
            if case .pane(let pane) = row {
                isDraft = drafts.contains(pane.id)
            } else {
                isDraft = false
            }
            let isStarred = row.sessionID.map(starred.contains) == true
            let resolvedActivity = group.rowActivities[row.key] ?? activity(for: row)
            return PCodeSidebarGrouping.Candidate(
                id: idx,
                key: row.key,
                sessionID: row.sessionID,
                forkedFrom: forkedFrom(for: row),
                isDraft: isDraft,
                isStarred: isStarred,
                activity: resolvedActivity,
                workStatus: row.sessionID.flatMap { reviewItems[$0]?.snapshot.status },
                isUnread: isUnread(row),
                waitingSince: resources.activityTracker.waitingSince[row.key],
                finishedAt: responseDate(for: row),
                runningSince: resources.activityTracker.runningSince[row.key],
                recencyDate: recencyDate(for: row),
                createdDate: createdDate(for: row)
            )
        }
        return PCodeSidebarGrouping.familySections(candidates, sticky: statusGroupSticky)
    }

    /// Expand any collapsed ancestor fork parents so `sessionID` is visible in the sidebar.
    func revealFork(sessionID: String?) {
        guard !collapsedForkParents.isEmpty, var current = sessionID, !current.isEmpty else { return }
        var seen: Set<String> = []
        while seen.insert(current).inserted {
            let parent = panes.first(where: { $0.sessionID == current })?.forkedFrom
                ?? historyByID[current]?.forkedFrom
                ?? hostStatus(forSession: current)?.forkedFrom
            guard let parent, !parent.isEmpty else { break }
            collapsedForkParents.remove(parent)
            current = parent
        }
    }

    /// Visual display items for `group`: rows and quiet-fork toggles, ordered by status
    /// section when `sidebarSortMode == .byStatus`.
    func folderDisplayItems(
        for group: PCodeProjectGroup,
        collapsedParents: Set<String>? = nil
    ) -> [PCodeSidebarFolderItem] {
        let rows = group.visualRows
        let starred = group.starredSessionIDs
        let drafts = group.draftPaneIDs
        let collapsed = collapsedParents ?? collapsedForkParents
        var externalTitles: [String: String] = [:]
        for row in rows {
            if let sid = row.sessionID, !sid.isEmpty {
                externalTitles[sid] = displayTitle(for: row)
            }
            if let parentID = forkedFrom(for: row), externalTitles[parentID] == nil {
                if let saved = historyByID[parentID] {
                    externalTitles[parentID] = saved.label
                } else if let pane = panes.first(where: { $0.sessionID == parentID }) {
                    externalTitles[parentID] = displayTitle(for: pane)
                }
            }
        }

        func layoutNodesSubset(
            _ indices: [Int],
            section: PCodeSidebarSectionKind?,
            activeIDs: Set<Int> = [],
            foldQuietBranches: Bool = false,
            preserveRootOrder: Bool = false,
            tierForRow: (Int, PCodeSidebarRow) -> Int
        ) -> [PCodeSidebarFolderItem] {
            let items: [PCodeSidebarForkTree.Item<Int>] = indices.map { idx in
                let row = rows[idx]
                return PCodeSidebarForkTree.Item(
                    id: idx,
                    sessionID: row.sessionID,
                    forkedFrom: forkedFrom(for: row),
                    tier: tierForRow(idx, row),
                    title: displayTitle(for: row),
                    isActive: activeIDs.contains(idx)
                )
            }
            let nodes = PCodeSidebarForkTree.layoutNodes(
                items: items,
                collapsedParents: collapsed,
                expandedActiveParents: expandedActiveForkParents,
                foldQuietBranches: foldQuietBranches,
                externalParentTitles: externalTitles,
                preserveRootOrder: preserveRootOrder,
                anchorAtParent: sidebarSortMode == .stable
            )
            return nodes.map { node in
                switch node {
                case .item(let entry):
                    return .row(
                        PCodeSidebarForkTree.Entry(
                            row: rows[entry.id],
                            depth: entry.depth,
                            isFork: entry.isFork,
                            isFirstSibling: entry.isFirstSibling,
                            isLastSibling: entry.isLastSibling,
                            ancestorHasMoreSiblings: entry.ancestorHasMoreSiblings,
                            directChildCount: entry.directChildCount,
                            totalDescendantCount: entry.totalDescendantCount,
                            isCollapsed: entry.isCollapsed,
                            collapseControl: entry.collapseControl,
                            parentTitle: entry.parentTitle
                        ),
                        section: section
                    )
                case .quietToggle(let toggle):
                    return .quietForksToggle(toggle, section: section ?? .needsYou)
                }
            }
        }

        if sidebarSortMode != .byStatus {
            let stable = sidebarSortMode == .stable
            let ordered = resources.stableSessionOrder.indices(
                rows, history: historyByID, stable: stable, recentActivity: recentActivityDate(for:))
            return layoutNodesSubset(ordered, section: nil) { _, row in
                if !stable, case .pane(let pane) = row, drafts.contains(pane.id) { return -1 }
                return row.sessionID.map(starred.contains) == true ? 0 : 1
            }
        }

        let sections = statusFamilySections(for: group, rows: rows)
        let selectedKey = selectedRowKey
        let allowQuietFold = collapsedParents == nil
        var result: [PCodeSidebarFolderItem] = []
        result.reserveCapacity(rows.count)

        for section in sections {
            let isActiveSection = section.kind == .needsYou || section.kind == .running
            var visibleActiveIDs = section.activeIDs
            if let selectedKey {
                for idx in section.ids where rows[idx].key == selectedKey {
                    visibleActiveIDs.insert(idx)
                }
            }
            let sectionItems = layoutNodesSubset(
                section.ids,
                section: section.kind,
                activeIDs: visibleActiveIDs,
                foldQuietBranches: allowQuietFold && isActiveSection,
                preserveRootOrder: true
            ) { idx, _ in
                section.memberTiers[idx] ?? 4
            }
            result.append(contentsOf: sectionItems)
        }
        return result
    }

    /// Visual tree layout of `group`'s rows in the active sidebar sort mode, with forks
    /// nested directly beneath their parent.
    func laidOutRows(
        for group: PCodeProjectGroup,
        collapsedParents: Set<String>? = nil
    ) -> [PCodeSidebarForkTree.Entry] {
        folderDisplayItems(for: group, collapsedParents: collapsedParents).compactMap(\.rowEntry)
    }

    /// Pure unread counter matching `sidebarRows.filter(isUnread).count` without
    /// rebuilding/sorting `projectGroups` or laying out fork trees.
    static func countUnread(
        panes: [PCodeSessionPane],
        projectPathForPane: (PCodeSessionPane) -> String,
        dormant: [PCodeSessionInfo],
        projectPathForDormant: (PCodeSessionInfo) -> String = { $0.normalizedProjectPath },
        history: [PCodeSessionInfo],
        detachedHostStatuses: [String: PCodeHostStatus],
        hiddenFolders: Set<String>,
        starredSessionIDs: Set<String>,
        unseenIDs: Set<String>
    ) -> Int {
        var count = 0
        for pane in panes where pane.unseen { count += 1 }
        guard !unseenIDs.isEmpty else { return count }

        var openIDs = Set<String>()
        openIDs.reserveCapacity(panes.count + dormant.count)
        for pane in panes {
            if let id = pane.sessionID { openIDs.insert(id) }
        }
        for info in dormant {
            openIDs.insert(info.id)
            if unseenIDs.contains(info.id) { count += 1 }
        }

        // Only compute active project folders when an unseen recent falls in a hidden folder.
        var activeProjects: Set<String>? = nil
        func isActiveProject(_ project: String) -> Bool {
            if let cached = activeProjects { return cached.contains(project) }
            var built = Set<String>()
            for pane in panes { built.insert(projectPathForPane(pane)) }
            for info in dormant { built.insert(projectPathForDormant(info)) }
            for info in history where !openIDs.contains(info.id) && detachedHostStatuses[info.id] != nil {
                built.insert(info.normalizedProjectPath)
            }
            activeProjects = built
            return built.contains(project)
        }

        for info in history where unseenIDs.contains(info.id) && !openIDs.contains(info.id) {
            if detachedHostStatuses[info.id] != nil {
                count += 1
            } else {
                let project = info.normalizedProjectPath
                if starredSessionIDs.contains(info.id)
                    || !hiddenFolders.contains(project)
                    || isActiveProject(project)
                {
                    count += 1
                }
            }
        }
        return count
    }

    /// How many sessions have an unread response.
    var unreadCount: Int {
        Self.countUnread(
            panes: panes,
            projectPathForPane: { projectPath(for: $0) },
            dormant: dormant,
            projectPathForDormant: { (historyByID[$0.id] ?? $0).normalizedProjectPath },
            history: history,
            detachedHostStatuses: detachedHostStatuses,
            hiddenFolders: hiddenFolders,
            starredSessionIDs: starredSessionIDs,
            unseenIDs: unseenIDs
        )
    }

    /// When `row`'s latest response finished, as its subtitle shows it.
    func responseDate(for row: PCodeSidebarRow) -> Date? {
        switch row {
        case .pane(let pane): return pane.lastResponseDate(saved: info(for: pane))
        case .dormant(let info), .recent(let info): return info.updatedDate
        case .hosted(let hosted): return hosted.updatedDate
        }
    }

    /// When `row`'s session was created (fixed order in Pinned).
    func createdDate(for row: PCodeSidebarRow) -> Date? {
        switch row {
        case .pane(let pane): return pane.sortDate(saved: info(for: pane))
        case .dormant(let info), .recent(let info): return info.createdDate
        case .hosted(let hosted): return hosted.info.createdDate
        }
    }

    /// Recent follows turn boundaries, not when the workspace first noticed a running host.
    /// `host.py` touches `updated` on turn start/finish, not streaming, attach or approval
    /// updates. Keep the start fixed through mid-turn manifest writes (e.g. compaction).
    static func recentActivityDate(
        host: PCodeHostStatus?, updated: Date?, completed: Date?, created: Date?
    ) -> Date? {
        var finished: Date?
        if let host, host.updated > 0 {
            let boundary = Date(timeIntervalSince1970: host.updated)
            if host.isWorking { return boundary }
            if host.state == "idle" { finished = boundary }
        }
        return [updated, completed, finished].compactMap { $0 }.max() ?? created
    }

    private func recentActivityDate(for row: PCodeSidebarRow) -> Date? {
        switch row {
        case .pane(let pane):
            guard let id = pane.sessionID else { return pane.sortDate(saved: nil) }
            let saved = historyByID[id]
            let host = pane.hostStatus?.sessionID == id ? pane.hostStatus : allHostStatuses[id]
            return Self.recentActivityDate(
                host: host, updated: saved?.updatedDate,
                completed: pane.lastResponseDate, created: pane.sortDate(saved: saved))
        case .dormant(let info), .recent(let info):
            let saved = historyByID[info.id] ?? info
            return Self.recentActivityDate(
                host: allHostStatuses[info.id], updated: saved.updatedDate, completed: nil, created: saved.createdDate)
        case .hosted(let hosted):
            return Self.recentActivityDate(
                host: hosted.host, updated: hosted.info.updatedDate, completed: nil, created: hosted.info.createdDate)
        }
    }

    /// Most recent activity or creation date for `row` (newest-first order in Inactive).
    func recencyDate(for row: PCodeSidebarRow) -> Date? {
        switch row {
        case .pane(let pane):
            let saved = info(for: pane)
            return pane.lastResponseDate(saved: saved) ?? pane.sortDate(saved: saved)
        case .dormant(let info), .recent(let info):
            return info.updatedDate ?? info.createdDate
        case .hosted(let hosted):
            return hosted.updatedDate ?? hosted.info.createdDate
        }
    }

    /// The unread filter's flat list: unread rows from every folder, oldest finished
    /// response first, with the folder each belongs to.
    var unreadFilterRows: [(row: PCodeSidebarRow, folder: String, folderPath: String)] {
        var byKey: [String: (row: PCodeSidebarRow, folder: String, folderPath: String)] = [:]
        var candidates: [PCodeUnreadCandidate] = []
        for group in projectGroups {
            for row in group.visualRows {
                byKey[row.key] = (row, group.name, group.abbreviatedPath)
                candidates.append(PCodeUnreadCandidate(
                    key: row.key, finishedAt: responseDate(for: row), unread: isUnread(row)))
            }
        }
        return PCodeUnread.filterOrder(candidates, sticky: unreadFilterSticky).compactMap { byKey[$0] }
    }

    /// The selected session's row key.
    var selectedRowKey: String? {
        selectedPane.map { PCodeUnread.key(sessionID: $0.sessionID, paneID: $0.id) }
    }

    /// Show `row`'s session, starting it if it has no pane, as a click on it does.
    func activate(_ row: PCodeSidebarRow) {
        switch row {
        case .pane(let pane): select(pane)
        case .dormant(let info): wake(info.id)
        case .hosted(let hosted): open(hosted.info)
        case .recent(let info): open(info)
        }
    }

    /// A click on `row` in the sidebar: its highlight moves at once, and the session is
    /// shown (`activate`) once that is on screen, so a slow switch still answers the click.
    func choose(_ row: PCodeSidebarRow) {
        PCodeHangWatchdog.shared.record(.sidebarClick)
        navigationGeneration &+= 1
        pendingSplit = nil
        if case .pane(let pane) = row, pane.id == selected { return select(pane) }
        let key = row.key
        pendingSelection.choose(key) { [weak self] in
            guard let self else { return }
            // Closed in the moment since the click.
            if case .pane(let pane) = row, !self.panes.contains(where: { $0 === pane }) {
                return self.pendingSelection.settle(key)
            }
            // Opened since the click (a dormant row woken by Peek): show that pane.
            if let id = row.sessionID, let pane = self.panes.first(where: { $0.sessionID == id }) {
                return self.select(pane)
            }
            self.activate(row)
            // Selecting settles it. Still pending, the session didn't open, unless it is
            // a dormant one waiting for its old host to go (`wake` settles that).
            if row.sessionID.flatMap({ self.pendingWakes[$0] }) == nil { self.pendingSelection.settle(key) }
        }
    }

    /// Next/Previous Unread: the next unread session after the selected one, in sidebar
    /// order (the filter's order while it is on), wrapping around.
    func selectUnread(forward: Bool) {
        let rows = unreadFilterOn ? unreadFilterRows.map(\.row) : sidebarRows
        let unread = Set(rows.filter(isUnread).map(\.key))
        guard let key = PCodeUnread.neighbour(
            in: rows.map(\.key), unread: unread, current: selectedRowKey, forward: forward),
            let row = rows.first(where: { $0.key == key })
        else {
            nothingUnreadSignal += 1
            MainActor.assumeIsolated {
                PCodeUnread.announceNothingUnread()
                // The sidebar's notice can't be seen while it is hidden.
                if !sidebar.visible { NSSound.beep() }
            }
            return
        }
        if showingDirectoryPicker { showingDirectoryPicker = false }
        activate(row)
    }

    // MARK: Session search

    /// Turn the sidebar into session search (`/resume`, ⌘⇧O, the sidebar's magnifier),
    /// scoped to the selected session's project. Again while open, it just refocuses the field.
    /// A folder header's magnifier passes `projectPath` to search that folder instead.
    @MainActor
    func beginSessionSearch(projectPath: String? = nil) {
        sidebar.reveal()
        guard !sessionSearchActive else { return sessionSearch.focus() }
        peek.dismiss(restoreFocus: false)
        preSearchResponder = window?.firstResponder as? NSView
        preSearchSpace = spaceLayout.focused
        let roots: Set<String>? = activeSpace.projectScope == .all ? nil
            : Set(allHistory.map(\.normalizedProjectPath)).filter(includesProject).union(projectGroups.map(\.path))
        sessionSearch.begin(projectPath: (projectPath ?? selectedPane.map { self.projectPath(for: $0) }).map(Self.normalizePath),
                            spaceID: activeSpaceID, projects: roots, explicitProject: projectPath != nil)
        sessionSearchActive = true
    }

    /// Close session search. It remembers its query and selected row (`openedID` when a
    /// result was clicked open), so reopening it returns to the same match.
    @MainActor
    func endSessionSearch(openedID: String? = nil) {
        guard sessionSearchActive else { return }
        // A matching result will promote the Peek in `select`; Done, a browser
        // result or a different session must not leave a preview behind.
        if openedID == nil || peek.target?.sessionID != openedID { peek.dismiss(restoreFocus: false) }
        sessionSearchActive = false
        let shown = sessionSearch.rows(sessions: allHistory, tabs: browserRegistry.entries).targets
        sessionSearch.end(targetIDs: shown.map(\.id), openedID: openedID)
        sidebar.scheduleHideIfPointerOutside()
        defer {
            preSearchResponder = nil
            preSearchSpace = nil
        }
        // The opened result or an editor the user moved into owns focus now.
        guard openedID == nil, spaceLayout.focused == preSearchSpace,
              sessionSearch.fieldFocused || !focusIsTextInput else { return }
        if let previous = preSearchResponder, let window, previous.window === window,
           !previous.isHiddenOrHasHiddenAncestor, (previous as? NSTextView)?.isFieldEditor != true,
           window.makeFirstResponder(previous) { return }
        guard spaceLayout.focused == .sessions, !isConductorSplitOverlay, let pane = selectedPane,
              !pane.inspectorState.isExpanded, pane.agentsStore.overview.mode != .expanded,
              !(pane.inspectorState.isOpen && pane.agentsStore.overview.inspectorOverlays),
              pane.composer?.btwDrawer.isOpen != true else { return }
        pane.focusInput()
    }

    /// ⌥Return in session search: Peek the result without opening it or leaving the
    /// search, the keyboard's Option-hover. Opening it afterwards promotes the Peek
    /// through the normal selection path. False when there is nothing to Peek.
    @MainActor
    @discardableResult
    func peekSearchResult(sessionID: String) -> Bool {
        if let pane = panes.first(where: { $0.sessionID == sessionID }) { return peekSession(pane) }
        guard let info = historyByID[sessionID] else {
            peek.dismiss()
            return false
        }
        peek.peekFromMenu(peekTarget(for: info))
        return true
    }

    /// Resolve on click, not when the sidebar menu was built. Both mounted editors
    /// already have an AppKit parent, so preview their saved transcript instead.
    @MainActor
    func peekSession(_ pane: PCodeSessionPane) -> Bool {
        if pane.id != selected, pane.id != alongsideID, otherOwner(of: pane) == nil {
            peek.peekFromMenu(peekTarget(for: pane))
        } else if let saved = info(for: pane) {
            peek.peekFromMenu(peekTarget(for: saved))
        } else {
            peek.dismiss()
            return false
        }
        return true
    }

    /// Open a search result, scrolled to `turnID` when given, and close the search.
    @MainActor
    func openSearchResult(sessionID: String, turnID: String?) {
        let reveal: @MainActor (PCodeSessionInfo) -> Void = { [weak self] info in
            guard let source = self else { return }
            source.endSessionSearch(openedID: info.id)
            let target = source.destination(for: info.id, project: info.normalizedProjectPath)
            target.presentSearchResult(info, turnID: turnID)
        }
        if let info = historyByID[sessionID] { return reveal(info) }
        reloadHistory { [weak self] _ in
            guard let info = self?.historyByID[sessionID] else { return }
            MainActor.assumeIsolated { reveal(info) }
        }
    }

    @MainActor
    private func presentSearchResult(_ info: PCodeSessionInfo, turnID: String?) {
        if let turnID, let current = self.selectedPane, current.sessionID == info.id, !self.showingBoard,
           current.navigationPosition?() != .turn(turnID, offset: -12) {
            self.leaveNavigationLocation()
        }
        guard let pane = self.open(info), let turnID else { return }
        // By now `select` has activated Sessions, but SwiftUI may still be reporting
        // the *previous* space's bounds. Use the restored sidebar and split proposal.
        let total = self.window?.contentView?.bounds.width ?? 0
        var width = self.detailSize.width
        if total > 0 {
            let detail = total - self.effectiveSidebarWidth(in: total) - PCodeChromeStyle.panelOuterInset
            width = self.spaceLayout.width(of: .sessions, in: detail, fraction: self.spaceFraction)
        }
        if self.showingConductor && !self.isConductorPoppedOut,
           PCodeConductorLayout.shouldUseOverlay(totalWidth: width) {
            self.dismissConductor(recordHistory: false)
        }
        if !self.spaceLayout.isSplit, self.alongsidePane != nil { width = (width - 1) / 2 }
        pane.uncoverSearchResult(width: width)
        // After the selection settles, so a pane already loaded scrolls now.
        let generation = self.navigationGeneration
        DispatchQueue.main.async { [weak self, weak pane] in
            guard let self, self.navigationGeneration == generation, self.selectedPane === pane else { return }
            pane?.revealTurn(turnID)
        }
    }

    func updateDockBadge() {
        let label = PCodeNotificationSettings().badge ? PCodeUnread.badgeLabel(unreadCount) : nil
        if NSApp.dockTile.badgeLabel != label { NSApp.dockTile.badgeLabel = label }
    }

    func select(_ pane: PCodeSessionPane, preservePeekPromotion: Bool = false, recordHistory: Bool = true) {
        if let owner = otherOwner(of: pane) {
            pendingSelection.settle()
            MainActor.assumeIsolated { PCodeWorkspaceController.focus(owner) }
            if owner.selected != pane.id || !owner.spaceLayout.visible.contains(.sessions) {
                owner.select(pane, recordHistory: recordHistory)
            }
            return
        }
        if !includesProject(projectPath(for: pane)) {
            let target = revealProject(projectPath(for: pane))
            if target !== self {
                pendingSelection.settle()
                return target.select(pane, recordHistory: recordHistory)
            }
        }
        waitingForSceneRestore = false
        PCodeHangWatchdog.shared.record(selected == pane.id ? .reselectBegin : .selectBegin)
        defer { PCodeHangWatchdog.shared.record(.selectEnd) }
        if recordHistory && (showingBoard || selected != pane.id) { leaveNavigationLocation() }
        if !preservePeekPromotion {
            peekPromotion = peek.promoteToActive(
                paneID: pane.id,
                sessionID: pane.sessionID,
                isTerminalPane: pane.surface != nil
            )
        }
        spaceLayout.activate(.sessions)
        let previous = selectedPane
        let changing = selected != pane.id
        if changing, let leaving = previous {
            // The composer being left keeps its unsent text as a draft (`drafts.py`).
            leaving.composer?.saveDrafts()
            recordLastSeen(leaving)
            leaving.newDividerPosition = nil
        }
        if changing {
            pane.noteOpenedForViewMode()
            // Unread as it is opened: the transcript marks where the new part starts.
            pane.newDividerPosition = pane.unseen
                ? pane.sessionID.flatMap { resources.lastSeenPositions[$0] }.flatMap(PCodeNewDivider.Position.init(encoded:))
                : nil
            let selectedKey = PCodeUnread.key(sessionID: pane.sessionID, paneID: pane.id)
            if unreadFilterOn {
                unreadFilterSticky = PCodeUnread.sticky(
                    afterSelecting: selectedKey, shown: unreadFilterRows.map(\.row.key))
            }
            statusGroupSticky = statusPosition(for: pane)
            pruneExpandedActiveForkParents()
        }
        // Hibernation counts from when a pane was last on screen, the one left included.
        let now = Date()
        previous?.lastShownAt = now
        pane.lastShownAt = now
        noteShown(previous)
        noteShown(pane)
        if let sessionID = pane.sessionID {
            revealFork(sessionID: sessionID)
        } else if let parent = pane.forkedFrom {
            collapsedForkParents.remove(parent)
            revealFork(sessionID: parent)
        }
        selected = pane.id
        pendingSelection.settle()
        conductorPreviousResponder = nil
        // Docked Conductor takes the right edge `/btw` uses, so don't leave a hidden drawer open
        // on the newly selected pane (its Side pill would look active and swallow the first click).
        if showingConductor && !isConductorPoppedOut,
           let composer = pane.composer, composer.btwDrawer.isOpen {
            composer.closeBtw()
        }
        saveSelected()
        // A new session left untouched goes away rather than lingering in the sidebar.
        // Selection has already moved, so `close` leaves it alone; and a pane `close`
        // removed first is no longer `selectedPane` when it selects the next one.
        if let previous, previous !== pane,
           PCodeBlankPane.shouldDiscardOnDeselect(
               isBlank: previous.isBlank,
               hasDraft: previous.hasDraft,
               hasShell: previous.shell != nil,
               restarting: restarting) {
            close(previous)
        }
        if changing { restartDwell() }
        syncOcclusion()
        // The pane just hidden keeps its size; the others follow the shown one.
        schedulePresize()
        // After SwiftUI has put the pane's views in the window.
        let skipFocus = suppressNextSelectFocus
        DispatchQueue.main.async { [weak self, weak pane] in
            guard let self, let pane, self.selectedPane === pane, self.spaceLayout.focused == .sessions,
                  !skipFocus, !self.isConductorSplitOverlay else {
                return
            }
            pane.focusInput()
        }
    }

    /// Maximum automatic host relaunches before showing the fallback error card with Reopen.
    static let maxHostRelaunchAttempts = 2
    /// How long a pane with a live host entry is allowed to boot before being treated as stuck.
    private static let bootingHostGrace: TimeInterval = 30

    /// Reset automatic relaunch state once a pane's transcript connects to its host.
    func noteHostConnected(for surface: Ghostty.SurfaceView) {
        surface.pcodeHostRelaunchAttempt = 0
        if let pane = panes.first(where: { $0.surface === surface }) {
            pane.hostRelaunchAttempts = 0
            pane.sawOpenElsewhere = false
        }
    }

    /// Decide whether a pane whose host never appeared (or stopped) should relaunch in place,
    /// keep waiting, or show the fallback failure card. Pure decision helper for unit tests.
    static func hostRecoveryAction(
        attempts: Int,
        maxAttempts: Int = maxHostRelaunchAttempts,
        isManual: Bool,
        needsInput: Bool,
        hostEntryAlive: Bool,
        unavailableDuration: TimeInterval,
        openElsewhere: Bool,
        sawOpenElsewhere: Bool = false
    ) -> PCodeLiveTranscriptController.RelaunchOutcome? {
        if !isManual {
            if needsInput { return .keepWaiting }
            if hostEntryAlive && unavailableDuration < bootingHostGrace { return .keepWaiting }
        }
        if openElsewhere {
            if !isManual && !sawOpenElsewhere {
                return .keepWaiting
            }
            return .failed("This session is open in another terminal.")
        }
        let effectiveAttempts = isManual ? 0 : attempts
        if effectiveAttempts >= maxAttempts {
            return nil // Caller attaches log tail and returns `.failed(...)`.
        }
        return .relaunched(attempt: effectiveAttempts + 1, maxAttempts: maxAttempts)
    }

    /// Relaunch a session pane's host in place when its host failed to start or died unexpectedly.
    func handleHostUnavailable(
        for surface: Ghostty.SurfaceView,
        isManual: Bool,
        unavailableDuration: TimeInterval = 0
    ) -> PCodeLiveTranscriptController.RelaunchOutcome {
        guard !restarting,
              let index = panes.firstIndex(where: { $0.surface === surface })
        else {
            return .keepWaiting
        }
        let pane = panes[index]
        let sessionID = pane.sessionID.flatMap { $0.isEmpty ? nil : $0 }
        let entries = PCodeSessionInfo.liveHostEntries()
        let hostEntryAlive = entries.contains { entry in
            if let sid = sessionID, entry.sessionID == sid { return true }
            if let hid = pane.hostID ?? pane.launchHostID, !hid.isEmpty, entry.id == hid { return true }
            return false
        }
        let openElsewhere: Bool = {
            guard let sid = sessionID else { return false }
            let isHosted = entries.contains { $0.sessionID == sid }
            return !isHosted && PCodeSessionInfo.isOpen(sid)
        }()
        let decision = Self.hostRecoveryAction(
            attempts: pane.hostRelaunchAttempts,
            maxAttempts: Self.maxHostRelaunchAttempts,
            isManual: isManual,
            needsInput: surface.existingPCodeDock?.needsInput == true,
            hostEntryAlive: hostEntryAlive,
            unavailableDuration: unavailableDuration,
            openElsewhere: openElsewhere,
            sawOpenElsewhere: pane.sawOpenElsewhere)
        pane.sawOpenElsewhere = openElsewhere
        guard let decision else {
            let tail = PCodeSessionInfo.hostLogTail(hostID: pane.launchHostID)
                ?? PCodeSessionInfo.hostLogTail(hostID: pane.hostID ?? pane.lastHostID)
            return .failed(tail ?? "The session host didn't start in time.")
        }
        guard case .relaunched(let attempt, let maxAttempts) = decision else {
            return decision
        }
        // Stop any stuck or broken host for this pane before spawning its replacement,
        // so the new pane doesn't reattach to the same host or leak an orphan.
        let oldHostID = pane.hostID ?? pane.lastHostID ?? pane.hostStatus?.hostID ?? pane.launchHostID
        if Self.stopHost(hostID: oldHostID, sessionID: sessionID).isEmpty,
           let launchHostID = pane.launchHostID {
            for delay in [2.0, 6.0] {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) {
                    _ = Self.stopHost(hostID: launchHostID, sessionID: nil)
                }
            }
        }
        let args = sessionID.map { ["--host", "-c", $0] } ?? ["--host"]
        guard let fresh = makePane(
            args: args,
            directory: pane.directory,
            projectPath: pane.projectPath,
            sessionID: sessionID
        ) else {
            return .failed("Could not start a new session pane.")
        }
        fresh.openedLabel = pane.openedLabel
        fresh.unseen = pane.unseen
        fresh.hostRelaunchAttempts = attempt
        fresh.surface?.pcodeHostRelaunchAttempt = attempt
        MainActor.assumeIsolated {
            fresh.inspectorState.isOpen = pane.inspectorState.isOpen
            fresh.inspectorState.activeTab = pane.inspectorState.activeTab
            fresh.inspectorState.adoptFileList(from: pane.inspectorState)
            fresh.inspectorState.viewerMode = pane.inspectorState.viewerMode
            fresh.inspectorState.activityFilter = pane.inspectorState.activityFilter
            fresh.inspectorState.activityToolFilter = pane.inspectorState.activityToolFilter
            fresh.inspectorState.diffScope = pane.inspectorState.diffScope
            fresh.inspectorState.uncommittedOnly = pane.inspectorState.uncommittedOnly
            fresh.inspectorState.diffLayout = pane.inspectorState.diffLayout
            fresh.inspectorState.splitFraction = pane.inspectorState.splitFraction
            fresh.inspectorState.isExpanded = pane.inspectorState.isExpanded
            fresh.inspectorState.focusedFilePath = pane.inspectorState.focusedFilePath
            fresh.inspectorState.focusedAgentID = pane.inspectorState.focusedAgentID
            fresh.inspectorState.focusedCommandID = pane.inspectorState.focusedCommandID
            fresh.inspectorState.collapsedFiles = pane.inspectorState.collapsedFiles
            fresh.inspectorState.followAgent = pane.inspectorState.followAgent
        }
        if !pane.shells.isEmpty {
            pane.moveShells(to: fresh)
            fresh.shellVisible = pane.shellVisible
        }
        adopt(fresh)
        panes[index] = fresh
        resources.pendingTakenTasks[fresh.id] = resources.pendingTakenTasks.removeValue(forKey: pane.id)
        resources.spacePresentations.replacePaneID(pane.id, with: fresh.id)
        for workspace in presentations {
            workspace.rebindRecoveredPane(pane.id, to: fresh.id)
        }
        if let surface = pane.surface { PCode.retire(surface) }
        pane.detachAgentHandlers()
        pane.composer?.stop()
        schedulePresize()
        syncOcclusion()
        if isManual, selected == fresh.id {
            DispatchQueue.main.async { [weak self, weak fresh] in
                guard let self, let fresh, self.selectedPane === fresh, self.window?.isKeyWindow == true,
                      self.spaceLayout.focused == .sessions, !self.isConductorSplitOverlay else { return }
                fresh.focusInput()
            }
        }
        return .relaunched(attempt: attempt, maxAttempts: maxAttempts)
    }

    /// Recovery replaces a resource, not a navigation destination. Calling select
    /// here would switch a window away from its current surface and settle pending clicks.
    func rebindRecoveredPane(_ old: UUID, to replacement: UUID) {
        peek.clearHover(paneID: old)
        if alongsideID == old { alongsideID = replacement }
        if pinnedTerminalID == old { pinnedTerminalID = replacement }
        if selected == old {
            selected = replacement
            restartDwell()
        }
    }

    /// Ask to close `pane`: pcode's terminal reports back through the close
    /// notification, which confirms first if pcode is still running.
    func requestClose(_ pane: PCodeSessionPane) {
        // A native pane has no terminal to ask: closing it just stops its host.
        guard let surface = pane.surface?.surface else { return close(pane) }
        ghostty.requestClose(surface: surface)
    }

    /// Stop any running background host for `hostID` or `sessionID` (`SIGTERM`),
    /// so closing a workspace pane ends its session rather than detaching.
    @discardableResult
    static func stopHost(
        hostID: String?,
        sessionID: String?,
        in directory: URL = PCodeSessionInfo.hostRoot,
        isAlive: (Int32) -> Bool = { kill($0, 0) == 0 && PCodeProcess.isPCodeOrHost($0) },
        signal: (Int32) -> Void = { _ = kill($0, SIGTERM) }
    ) -> [Int32] {
        let validHost = (hostID?.isEmpty == false) ? hostID : nil
        let validSession = (sessionID?.isEmpty == false) ? sessionID : nil
        guard validHost != nil || validSession != nil else { return [] }
        var stopped: [Int32] = []
        for entry in PCodeSessionInfo.liveHostEntries(in: directory, isAlive: isAlive) {
            let matchesHost = validHost != nil && entry.id == validHost
            let matchesSession = validSession != nil && !entry.sessionID.isEmpty && entry.sessionID == validSession
            guard matchesHost || matchesSession else { continue }
            signal(entry.pid)
            stopped.append(entry.pid)
        }
        return stopped
    }

    /// Remove `pane` and end its terminals (and its session host, unless quitting to restart).
    /// Not from inside one of their callbacks.
    func close(_ pane: PCodeSessionPane) {
        close(pane, stopHost: true, preserveLayout: false)
    }

    func close(_ pane: PCodeSessionPane, stopHost: Bool) {
        close(pane, stopHost: stopHost, preserveLayout: false)
    }

    func close(_ pane: PCodeSessionPane, stopHost: Bool = true, preserveLayout: Bool) {
        if let owner = otherOwner(of: pane) {
            return owner.close(pane, stopHost: stopHost, preserveLayout: preserveLayout)
        }
        if alongsideID == pane.id { alongsideID = nil }
        peek.clearHover(paneID: pane.id)
        resources.pendingTakenTasks.removeValue(forKey: pane.id)
        if statusGroupSticky?.key == PCodeUnread.key(sessionID: pane.sessionID, paneID: pane.id) {
            statusGroupSticky = nil
        }
        guard let index = panes.firstIndex(where: { $0 === pane }) else { return }
        if selected == pane.id {
            recordLastSeen(pane)
            cancelDwell()
        }
        panes.remove(at: index)
        if pinnedTerminalID == pane.id { pinnedTerminalID = nil }
        PCodeParkedTranscripts.shared.remove(pane)
        let shouldStopHost = stopHost && !restarting
        let hostID = pane.hostID ?? pane.lastHostID ?? pane.hostStatus?.hostID ?? pane.launchHostID
        let sessionID = pane.sessionID
        for shell in pane.shells { PCode.retire(shell) }
        if let surface = pane.surface { PCode.retire(surface) }
        pane.detachAgentHandlers()
        pane.composer?.stop()
        if shouldStopHost, Self.stopHost(hostID: hostID, sessionID: sessionID).isEmpty,
           let launchHostID = pane.launchHostID {
            // Closed before its host registered: it may still be importing, so
            // try the id the app gave it again once it has had time to appear.
            for delay in [2.0, 6.0] {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) {
                    _ = Self.stopHost(hostID: launchHostID, sessionID: nil)
                }
            }
        }
        saveOpen()
        reloadHistory()
        if selected == pane.id {
            navigationGeneration &+= 1
            let preserveNonSessionLayout = preserveLayout && spaceLayout.focused != .sessions
            let eligible = panes.filter { includesProject(projectPath(for: $0)) && otherOwner(of: $0) == nil }
            if eligible.isEmpty {
                selected = nil
                showingDirectoryPicker = false
                if !preserveNonSessionLayout {
                    launcherFocusTrigger += 1
                }
            } else {
                let fallback = eligible[min(index, eligible.count - 1)]
                if preserveNonSessionLayout {
                    // Keep split/maximized layout, space focus, and unread dwell untouched
                    // while updating the background session selection to the fallback pane.
                    selected = fallback.id
                    statusGroupSticky = statusPosition(for: fallback)
                    pendingSelection.settle()
                    conductorPreviousResponder = nil
                    saveSelected()
                    syncOcclusion()
                    schedulePresize()
                } else {
                    select(fallback, recordHistory: false)
                }
                if !replayingNavigation { navigation.didFallBack(to: fallback.id) }
            }
        }
    }

    func pane(for surface: Ghostty.SurfaceView) -> PCodeSessionPane? {
        panes.first { $0.surface === surface }
    }

    func toggleInspector() {
        guard !showingDirectoryPicker else { return }
        if showingGlobalBrowser && !isGlobalBrowserPoppedOut {
            MainActor.assumeIsolated { dismissGlobalBrowser() }
            return
        }
        guard let pane = selectedPane else { return }
        MainActor.assumeIsolated {
            if showingConductor && !isConductorPoppedOut {
                dismissConductor()
                // If Inspector was already open (just suppressed by docked Conductor),
                // dismissing Conductor reveals it without toggling it back off.
                if !pane.inspectorState.isOpen {
                    pane.inspectorState.toggle()
                }
                return
            }
            // Likewise an open inspector hidden behind `/btw`: ⌘I brings it back.
            if pane.inspectorState.isOpen, pane.composer?.btwDrawer.isOpen == true {
                pane.inspectorState.reveal()
                return
            }
            pane.inspectorState.toggle()
        }
    }

    func selectInspectorTab(_ tab: PCodeInspectorTab) {
        guard !showingDirectoryPicker else { return }
        if selectedPane == nil {
            if tab == .browser {
                MainActor.assumeIsolated { toggleGlobalBrowser() }
            }
            return
        }
        if showingGlobalBrowser && !isGlobalBrowserPoppedOut {
            MainActor.assumeIsolated { dismissGlobalBrowser() }
        }
        guard let pane = selectedPane else { return }
        MainActor.assumeIsolated {
            dismissDockedConductorIfNeeded()
            pane.inspectorState.selectTab(tab)
        }
    }

    /// The conversation tree popup (`/tree`, ⌥⌘T) for the selected session.
    func showConversationTree() {
        guard !showingDirectoryPicker, !isGlobalBrowserFullWidth, let pane = selectedPane else { return }
        MainActor.assumeIsolated {
            PCodeConversationTreePopup.present(for: pane, in: window, ghostty: ghostty)
        }
    }

    func toggleInspectorExpanded() {
        guard !showingDirectoryPicker else { return }
        if showingGlobalBrowser && !isGlobalBrowserPoppedOut {
            MainActor.assumeIsolated { dismissGlobalBrowser() }
            return
        }
        guard let pane = selectedPane else { return }
        MainActor.assumeIsolated {
            dismissDockedConductorIfNeeded()
            pane.inspectorState.toggleExpanded()
        }
    }

    func openInspectorChanges(in pane: PCodeSessionPane) {
        select(pane)
        MainActor.assumeIsolated {
            dismissDockedConductorIfNeeded()
            pane.inspectorState.openChanges(scope: .session)
        }
    }

    func openQuickFilePicker() {
        guard !showingDirectoryPicker, !isGlobalBrowserFullWidth, let pane = selectedPane else { return }
        MainActor.assumeIsolated {
            dismissDockedConductorIfNeeded()
            pane.flushDeferredInspectorEvents()
            pane.filesStore.ensureTreeAndIndexLoaded()
            pane.inspectorState.selectTab(.files)
            pane.inspectorState.isQuickOpenPresented = true
        }
    }

    func toggleShell() {
        if spaceLayout.visible.contains(.terminal),
           spaceLayout.focused == .terminal || terminalPane === selectedPane {
            dockTerminal()
            return
        }
        guard !isGlobalBrowserFullWidth, let pane = selectedPane else { return }
        spaceLayout.activate(.sessions)
        ensureShell(for: pane)
        guard let shell = pane.shell else { return }
        pane.shellVisible.toggle()
        syncOcclusion()
        if pane.shellVisible {
            DispatchQueue.main.async { Ghostty.moveFocus(to: shell) }
        } else {
            DispatchQueue.main.async { pane.focusInput() }
        }
    }

    func dockTerminal() {
        guard !focusOtherTerminalOwner(), let pane = terminalPane else { return }
        spaceLayout.dockTerminal()
        pinnedTerminalID = nil
        if pane !== selectedPane { select(pane) }
        pane.shellVisible = true
        syncOcclusion()
        if let shell = pane.shell {
            DispatchQueue.main.async { Ghostty.moveFocus(to: shell) }
        }
    }

    func hideShell(for pane: PCodeSessionPane) {
        pane.shellVisible = false
        syncOcclusion()
        DispatchQueue.main.async { pane.focusInput() }
    }

    func undockTerminal(from pane: PCodeSessionPane) {
        guard panes.contains(where: { $0 === pane }), !focusOtherTerminalOwner(of: pane),
              includesProject(projectPath(for: pane)) else { return }
        pane.shellVisible = false
        ensureShell(for: pane)
        pinnedTerminalID = (pane === selectedPane ? nil : pane.id)
        spaceLayout.undockTerminal()
        syncOcclusion()
    }

    private func finishClosingTerminalSpace() {
        pinnedTerminalID = nil
        syncOcclusion()
        if spaceLayout.focused == .sessions {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.spaceLayout.focused == .sessions, !self.isConductorSplitOverlay else { return }
                self.selectedPane?.focusInput()
            }
        }
    }

    func closeTerminalSpace() {
        guard spaceLayout.left == .terminal || spaceLayout.right == .terminal else { return }
        spaceLayout.remove(.terminal)
        finishClosingTerminalSpace()
    }

    @MainActor func toggleTerminalSpace() {
        if spaceLayout.visible.contains(.terminal) {
            closeTerminalSpace()
        } else {
            activateSurface(.terminal)
        }
    }

    @MainActor func toggleTerminalSplit() {
        guard !focusOtherTerminalOwner() else { return }
        var next = spaceLayout
        next.toggleSplit(with: .terminal)
        guard next != spaceLayout else { return }
        let removedTerminal = !next.visible.contains(.terminal)
        if !removedTerminal && !spaceLayout.visible.contains(.terminal) {
            activateSurface(.terminal)
        }
        spaceLayout = next
        if removedTerminal {
            finishClosingTerminalSpace()
        }
    }

    func ensureShell(for pane: PCodeSessionPane) {
        if pane.shells.isEmpty, let shell = makeShell(for: pane, directory: pane.directory) {
            pane.addShell(shell)
        }
    }

    /// Open another shell tab in the active shell's directory and focus it.
    func newShellTab(for pane: PCodeSessionPane) {
        let directory = PCodeShellDrawerLayout.effectivePath(pwd: pane.shell?.pwd, fallback: pane.directory)
        guard let shell = makeShell(for: pane, directory: directory) else { return }
        pane.addShell(shell)
        syncOcclusion()
        DispatchQueue.main.async { Ghostty.moveFocus(to: shell) }
    }

    func selectShellTab(_ shell: Ghostty.SurfaceView, for pane: PCodeSessionPane) {
        guard let index = pane.shells.firstIndex(where: { $0 === shell }) else { return }
        pane.selectShell(at: index)
        syncOcclusion()
        if let shell = pane.shell {
            DispatchQueue.main.async { Ghostty.moveFocus(to: shell) }
        }
    }

    /// Close one shell tab, asking first if a process is still running in it.
    func closeShellTab(_ shell: Ghostty.SurfaceView) {
        guard let surface = shell.surface else { return }
        ghostty.requestClose(surface: surface)
    }

    private func makeShell(for pane: PCodeSessionPane, directory: String) -> Ghostty.SurfaceView? {
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = directory
        let profile = MainActor.assumeIsolated {
            PCodeBrowserSettingsStore.shared.defaultProfile(forProject: pane.projectPath)
        }
        let enableShims = MainActor.assumeIsolated {
            PCodeBrowserSettingsStore.shared.isTerminalOpenRoutingEnabled
        }
        var existingForShell = ProcessInfo.processInfo.environment
        let profileBrowser = PCodeProfileStore.shellVisibleBrowser(forProfileID: profile.id)
        if let profileBrowser,
           (existingForShell["BROWSER"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
            existingForShell["BROWSER"] = profileBrowser
            config.environmentVariables["BROWSER"] = profileBrowser
        }
        let openURLEnv = PCodeOpenURLServer.terminalEnvironment(
            projectPath: pane.projectPath,
            profileID: profile.id,
            profileName: profile.name,
            paneID: pane.id,
            hostID: pane.composer?.hostID ?? pane.launchHostID,
            socketPath: PCodeOpenURLServer.shared.socketPath,
            enableShims: enableShims,
            pcodeBinaryPath: PCodeWorkspaceMode.cachedCommandPath,
            existingEnv: existingForShell,
            prependPath: false
        )
        for (key, value) in openURLEnv {
            config.environmentVariables[key] = value
        }
        guard let app = ghostty.app else { return nil }
        let shell = Ghostty.SurfaceView(app, baseConfig: config)
        PCode.applyColorScheme(to: shell)
        applyCurrentFontSize(to: shell)
        return shell
    }

    private func makePane(
        args: [String],
        directory: String,
        projectPath: String? = nil,
        sessionID: String?,
        allowHomeFallback: Bool = true,
        existingHostID: String? = nil,
        fork: PCodeForkSpawnOptions? = nil,
        taskID: String? = nil,
        model: String = "",
        effort: String = "",
        initialInfo: PCodeSessionInfo? = nil,
        draftSource: PCodeComposerSession? = nil
    ) -> PCodeSessionPane? {
        let fm = FileManager.default
        let isDir: (String) -> Bool = { path in
            var flag: ObjCBool = false
            return fm.fileExists(atPath: path, isDirectory: &flag) && flag.boolValue
        }
        let resolvedDir: String
        let resolvedProject: String
        if isDir(directory) {
            resolvedDir = directory
            resolvedProject = projectPath ?? directory
        } else if let projectPath, isDir(projectPath) {
            resolvedDir = projectPath
            resolvedProject = projectPath
        } else {
            guard allowHomeFallback else {
                reportUnavailableProject(directory)
                return nil
            }
            let home = Self.normalizePath(NSHomeDirectory())
            resolvedDir = home
            resolvedProject = home
        }
        if PCodeNativeComposer.enabled {
            return makeNativePane(
                directory: resolvedDir,
                projectPath: resolvedProject,
                sessionID: sessionID,
                existingHostID: existingHostID,
                fork: fork,
                taskID: taskID,
                model: model,
                effort: effort,
                initialInfo: initialInfo,
                draftSource: resolvedDir == directory ? draftSource : nil
            )
        }
        guard let app = ghostty.app else { return nil }
        var config = Ghostty.SurfaceConfiguration()
        let launch = PCodeWorkspaceMode.launchConfig(args, directory: resolvedDir)
        config.command = launch.command
        for (key, value) in launch.env where !PCodeProfileStore.credentialEnvKeys.contains(key) {
            config.environmentVariables[key] = value
        }
        for key in PCodeProfileStore.credentialEnvKeys {
            config.environmentVariables.removeValue(forKey: key)
        }
        for (key, value) in PCodeProfileStore.resolvedEnvironment(forProject: resolvedProject) {
            config.environmentVariables[key] = value
        }
        config.workingDirectory = resolvedDir
        // The pane's single surface runs pcode's editor-only host client (`PCodeDockCard`).
        config.environmentVariables["PCODE_EDITOR_ONLY"] = "1"
        // Tell pcode the native transcript renders the session, so it leaves out
        // the editor rows only a terminal needs (tool rows, live command previews).
        config.environmentVariables["PCODE_NATIVE_TRANSCRIPT"] = "1"
        // Suppress macOS `login(1)` "Last login:" banner in pcode session panes.
        config.environmentVariables["PCODE_HUSH_LOGIN"] = "1"
        // The id of the host pcode starts, known here before the host boots and
        // reports it, so closing the pane early still stops it. When attaching to an
        // existing host (`existingHostID`), track that host's ID instead of inventing one.
        let launchHostID = existingHostID ?? Self.newHostID()
        if existingHostID == nil {
            config.environmentVariables["PCODE_HOST_ID"] = launchHostID
        }
        let enableShims = MainActor.assumeIsolated {
            PCodeBrowserSettingsStore.shared.isTerminalOpenRoutingEnabled
        }
        var existingForShim = ProcessInfo.processInfo.environment
        existingForShim.merge(config.environmentVariables) { _, new in new }
        let openURLEnv = PCodeOpenURLServer.terminalEnvironment(
            projectPath: resolvedProject,
            socketPath: PCodeOpenURLServer.shared.socketPath,
            enableShims: enableShims,
            pcodeBinaryPath: PCodeWorkspaceMode.cachedCommandPath,
            existingEnv: existingForShim,
            prependPath: true
        )
        for (key, value) in openURLEnv {
            config.environmentVariables[key] = value
        }
        // pcode keeps its own startup errors on screen until Enter (`hold_failed_start`).
        config.waitAfterCommand = false
        let view = Ghostty.SurfaceView(app, baseConfig: config)
        PCodeStartupTrace.paneCreated(launch.command.hasPrefix("/usr/bin/env") ? "direct" : "login-shell fallback")
        view.pcodeSession = sessionID
        // A resumed session has a transcript to show while pcode starts (`PCodeStartupOverlay`).
        view.pcodeDock.bootCovered = sessionID != nil
        PCode.applyColorScheme(to: view)
        applyCurrentFontSize(to: view)
        let pane = PCodeSessionPane(
            surface: view,
            directory: resolvedDir,
            projectPath: resolvedProject,
            sessionID: sessionID,
            forkedFrom: fork?.sourceSessionID)
        pane.launchHostID = launchHostID
        return pane
    }

    /// A native-composer pane: no terminal; the host is spawned headless and the composer
    /// attaches to it over its socket (`PCodeComposerSession`).
    private func makeNativePane(
        directory: String,
        projectPath: String,
        sessionID: String?,
        existingHostID: String? = nil,
        fork: PCodeForkSpawnOptions? = nil,
        taskID: String? = nil,
        model: String = "",
        effort: String = "",
        initialInfo: PCodeSessionInfo? = nil,
        draftSource: PCodeComposerSession? = nil
    ) -> PCodeSessionPane {
        let launchHostID = existingHostID ?? Self.newHostID()
        let savedInfo = initialInfo
            ?? sessionID.flatMap { historyByID[$0] }
            ?? fork.flatMap { historyByID[$0.sourceSessionID] }
        var seed = PCodeSessionSeed.load(
            directory: directory,
            projectPath: projectPath,
            info: savedInfo
        )
        // Forking from an earlier turn must not display the source session's full-conversation context.
        if fork?.turnID != nil {
            seed.context = ""
        }
        // A task's own model (the host starts with it too): shown before the host reports.
        if !model.isEmpty {
            if model != savedInfo?.model {
                seed.rateLimitFallbackFrom = ""
            }
            if model.hasPrefix("team:") {
                let teamName = String(model.dropFirst("team:".count))
                let resolvedTeam = PCodeModelTeamInfo.loadTeamsFromDisk().first { $0.name == teamName }
                seed.team = resolvedTeam
                seed.model = resolvedTeam?.lead ?? model
            } else {
                if model != savedInfo?.model {
                    seed.team = nil
                }
                seed.model = model
            }
            seed.effort = PCodeSessionSeed.effort(forModel: seed.model, workspace: directory, projectPath: projectPath)
        }
        // A task's own effort: the host applies it to this session only.
        if !effort.isEmpty, PCodeSessionSeed.supportsEffort(model: seed.model) {
            seed.effort = effort
        }
        let session = PCodeComposerSession(
            directory: directory, resumeSessionID: sessionID, launchHostID: launchHostID,
            existingHostID: existingHostID, fork: fork, taskID: taskID, projectPath: projectPath,
            seed: seed)
        let pane = PCodeSessionPane(
            composer: session, directory: directory, projectPath: projectPath,
            sessionID: sessionID, restoringHost: existingHostID != nil,
            forkedFrom: fork?.sourceSessionID)
        pane.launchHostID = launchHostID
        session.onSessionReported = { [weak owner = serviceOwner, weak pane] sessionID, hostID in
            guard let owner, let pane else { return }
            owner.presentation(for: pane).sessionReported(pane, sessionID: sessionID, hostID: hostID)
        }
        session.onCloseRequested = { [weak owner = serviceOwner, weak pane] in
            guard let owner, let pane else { return }
            owner.close(pane)
        }
        session.onBtwWillOpen = { [weak owner = serviceOwner, weak pane] explicit in
            guard let owner, let pane else { return true }
            return MainActor.assumeIsolated { owner.presentation(for: pane).btwWillOpen(in: pane, explicit: explicit) }
        }
        // Apply the checkout before spawning so the project's default host never starts.
        draftSource?.moveDraft(to: session)
        session.start()
        return pane
    }

    /// A fresh host id in pcode's format (`new_host_id`: 8 lowercase hex digits).
    static func newHostID() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
    }

    // MARK: Workspace-Wide Font Scaling

    /// Every live Ghostty terminal surface owned by the workspace (editors, shells, and overlays).
    private var allLiveSurfaces: [Ghostty.SurfaceView] {
        var result = panes.flatMap(\.surfaces)
        for pane in panes {
            if let overlay = pane.surface?.existingPCodePopup?.slot?.surface,
               !result.contains(where: { $0 === overlay }) {
                result.append(overlay)
            }
        }
        if let overlay = PCode.keyboardOverlay(in: window), !result.contains(where: { $0 === overlay }) {
            result.append(overlay)
        }
        return result
    }

    /// Apply the current `PCodeTypography.shared` delta (relative to `defaultSize`) to a newly created surface.
    func applyCurrentFontSize(to view: Ghostty.SurfaceView) {
        guard let surface = view.surface else { return }
        let delta = Int((PCodeTypography.shared.size - PCodeTypography.defaultSize).rounded())
        if delta > 0 {
            ghostty.changeFontSize(surface: surface, .increase(delta))
        } else if delta < 0 {
            ghostty.changeFontSize(surface: surface, .decrease(-delta))
        }
    }

    private func applyFontSizeDelta(_ delta: Int, reset: Bool = false) {
        for view in allLiveSurfaces {
            guard let surface = view.surface else { continue }
            if reset {
                ghostty.changeFontSize(surface: surface, .reset)
            } else if delta > 0 {
                ghostty.changeFontSize(surface: surface, .increase(delta))
            } else if delta < 0 {
                ghostty.changeFontSize(surface: surface, .decrease(-delta))
            }
        }
    }

    func increaseFontSize() {
        PCodeTypography.shared.increaseSize()
    }

    func decreaseFontSize() {
        PCodeTypography.shared.decreaseSize()
    }

    func resetFontSize() {
        let wasDefault = PCodeTypography.shared.size == PCodeTypography.defaultSize
        PCodeTypography.shared.resetSize()
        if wasDefault {
            applyFontSizeDelta(0, reset: true)
        }
    }

    private func surfaceClosed(_ view: Ghostty.SurfaceView, processAlive: Bool) {
        if let pane = panes.first(where: { $0.shells.contains { $0 === view } }) {
            // A background tab has no window, so fall back to the key window for the sheet.
            if processAlive, let window = view.window ?? pane.shell?.window ?? NSApp.keyWindow {
                let alert = NSAlert()
                alert.messageText = "Close this terminal tab?"
                alert.informativeText = "A process is still running in it."
                alert.addButton(withTitle: "Close")
                alert.addButton(withTitle: "Cancel")
                alert.beginSheetModal(for: window) { [weak self, weak pane] response in
                    guard response == .alertFirstButtonReturn, let self, let pane,
                          pane.shells.contains(where: { $0 === view }) else { return }
                    self.removeShellTab(view, from: pane)
                }
                return
            }
            removeShellTab(view, from: pane)
            return
        }
        guard let pane = panes.first(where: { $0.surface === view }) else { return }
        guard processAlive, let window = view.window ?? NSApp.keyWindow else { return close(pane) }
        let alert = NSAlert()
        alert.messageText = "Close this session?"
        alert.informativeText = "pcode is still running in it. The session is saved and can be reopened from the sidebar."
        alert.addButton(withTitle: "Close")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self, weak pane] response in
            guard response == .alertFirstButtonReturn, let self, let pane else { return }
            self.close(pane)
        }
    }

    private func removeShellTab(_ view: Ghostty.SurfaceView, from pane: PCodeSessionPane) {
        let responder = view.window?.firstResponder as? NSView
        let hadFocus = responder === view || responder?.isDescendant(of: view) == true
        pane.removeShell(view)
        view.freeSurface()
        if let next = pane.shell {
            // Other tabs remain: show the neighbour and keep focus in the terminal.
            syncOcclusion()
            if hadFocus { DispatchQueue.main.async { Ghostty.moveFocus(to: next) } }
            return
        }
        if terminalPane === pane {
            spaceLayout.remove(.terminal)
            pinnedTerminalID = nil
        }
        pane.shellVisible = false
        if hadFocus && spaceLayout.focused == .sessions { selectedPane?.focusInput() }
    }

    private func saveOpen() {
        guard !restarting else { return }
        UserDefaults.standard.set(panes.compactMap(\.sessionID) + dormant.map(\.id), forKey: Self.openKey)
        let hostPanes = panes.compactMap { pane -> SavedHostPane? in
            guard let hostID = pane.draftHostID else { return nil }
            return SavedHostPane(hostID: hostID, directory: pane.directory, projectPath: pane.projectPath)
        }
        UserDefaults.standard.set(try? JSONEncoder().encode(hostPanes), forKey: Self.openHostsKey)
    }

    /// Remember the shown session, for `restore` to show again.
    private func saveSelected() {
        saveSpacePresentation()
        guard !restarting, let id = selectedPane?.sessionID else { return }
        UserDefaults.standard.set(id, forKey: Self.selectedKey)
    }

    /// Whether the app is quitting to restart (`PCodeRestart`): the saved
    /// open sessions and selection are kept as they were when it began,
    /// while pcode in each pane exits and the panes close.
    private(set) var restarting: Bool {
        get { resources.restarting }
        set { resources.restarting = newValue }
    }

    /// Save what is open and shown, then stop saving until the app quits.
    /// The sessions are marked as restarting, for the relaunched app to
    /// wait for their hosts (`PCodeSessionInfo.awaitRestarted`).
    func beginRestart() {
        MainActor.assumeIsolated {
            for workspace in presentations {
                workspace.saveSpacePresentation()
                workspace.closeBrowserWindows()
            }
            browserRegistry.flush()
        }
        saveOpen()
        saveSelected()
        let defaults = UserDefaults.standard
        defaults.set(panes.compactMap(\.sessionID), forKey: Self.restartIDsKey)
        defaults.set(Date(), forKey: Self.restartTimeKey)
        restarting = true
    }

    private static let restartIDsKey = "PCodeWorkspaceRestartIDs"
    private static let restartTimeKey = "PCodeWorkspaceRestartTime"

    /// The sessions a recent Restart Pcode moved to hosts. A marker older
    /// than the restart could take (the relaunch failed, and Pcode was
    /// opened by hand much later) is ignored.
    private static func restartMarker() -> [String] {
        let defaults = UserDefaults.standard
        guard let time = defaults.object(forKey: restartTimeKey) as? Date,
              abs(time.timeIntervalSinceNow) < 600 else { return [] }
        return defaults.stringArray(forKey: restartIDsKey) ?? []
    }

    private static func clearRestartMarker() {
        UserDefaults.standard.removeObject(forKey: restartIDsKey)
        UserDefaults.standard.removeObject(forKey: restartTimeKey)
    }
}

extension PCodeWorkspace {
    func observedSince(_ activity: PCodeSessionPane.Activity, for pane: PCodeSessionPane) -> Date? {
        let key = PCodeSidebarRow.pane(pane).key
        switch activity {
        case .running: return resources.activityTracker.runningSince[key]
        case .waiting: return resources.activityTracker.waitingSince[key]
        case .idle, .failed: return nil
        }
    }
}

extension PCodeWorkspace: PCodeSidebarAutoHideHost {
    var sidebarHideBlocked: Bool { sessionSearchActive || peek.isShowing }

    func sidebarAutoHideWillTurnOn() {
        MainActor.assumeIsolated { endSessionSearch() }
    }

    func sidebarDidHide() {
        guard let window, window.isKeyWindow,
              window.attachedSheet == nil, !showingDirectoryPicker
        else { return }
        guard let pane = selectedPane else {
            launcherFocusTrigger += 1
            return
        }
        if let responder = window.firstResponder as? NSView, pane.ownsInput(responder) {
            return
        }
        DispatchQueue.main.async { pane.focusInput() }
    }
}

extension PCodeWorkspace {
    /// One instance per application, also injectable in tests. Only the first
    /// workspace starts the watchers, restores sessions and reconciles hosts.
    /// Presentations read and mutate these same collections, never copies.
    final class Resources: ObservableObject {
        /// Provided by the host, in focus order. The model doesn't own the windows.
        var activePresentations: () -> [PCodeWorkspace] = { [] }
        @MainActor lazy var browserRegistry = PCodeBrowserRegistry()
        let spacePresentations = PCodeSpacePresentations()
        weak var conductorPresenter: PCodeWorkspace?
        @Published var conductorPane: PCodeSessionPane?
        @Published var conductorProfileID = PCodeConductor.loadProfileID()
        var conductorCancellable: AnyCancellable?
        var conductorProfileSwitchGeneration: UInt64 = 0
        var conductorStoppingSessionIDs: Set<String> = []
        var conductorStopWaiters: [String: [() -> Void]] = [:]
        var conductorPendingStopSessionID: String?
        @Published var panes: [PCodeSessionPane] = []
        @Published var dormant: [PCodeSessionInfo] = []
        /// When the user last had each open session on screen: selected, or shown until it
        /// hibernated. With the session's own `updated`, it decides when a dormant row
        /// expires (`expiredOpenIDs`).
        var openTouched: [String: Date] =
            (UserDefaults.standard.dictionary(forKey: PCodeWorkspace.openTouchedKey) as? [String: Date]) ?? [:]
        {
            didSet { UserDefaults.standard.set(openTouched, forKey: PCodeWorkspace.openTouchedKey) }
        }
        @Published var stableHistory: [PCodeSessionInfo] = []
        @Published var stableRemaining: [String: Int] = [:]
        @Published var history: [PCodeSessionInfo] = []
        @Published var remainingRecentCounts: [String: Int] = [:]
        let allHistoryChanged = PassthroughSubject<Void, Never>()
        var allHistory: [PCodeSessionInfo] = []
        @Published var archivedHistory: [PCodeSessionInfo] = []
        /// Sessions a live host held at the last history load.
        var hostedAtLastLoad: Set<String> = []
        @Published var detachedHostStatuses: [String: PCodeHostStatus] = [:]
        var allHostStatuses: [String: PCodeHostStatus] = [:]
        var historyByID: [String: PCodeSessionInfo] = [:]
        let taskWatcher = PCodeTaskWatcher()
        let trackedWorkWatcher = PCodeTrackedWorkWatcher()
        @Published var trackedWorkIndex = PCodeTrackedWorkIndex()
        let notificationWatcher = PCodeNotificationWatcher()
        @Published var trafficCues: [String: PCodeSessionTraffic.Cue] = [:]
        @Published var sessionAttention: [String: PCodeSessionAttention] = [:]
        /// Monotonic generation bumped on live `handleNotificationEvent` / `dismissAttention`
        /// so an overlapping `reloadHistory` merges instead of clobbering newer state.
        var attentionGeneration: UInt64 = 0
        /// Event IDs dismissed in memory (by session ID) so an overlapping disk scan cannot resurrect them.
        var dismissedAttentionIDs: [String: String] = [:]
        /// Timestamps of recent live kqueue attention arrivals (guards against polling-lag wipes).
        var liveAttentionReceivedAt: [String: Date] = [:]
        @Published var tasksByProject: [String: [PCodeTask]] = [:]
        let scheduleWatcher = PCodeScheduleWatcher()
        @Published var schedulesByProject: [String: [PCodeSchedule]] = [:]
        /// The schedule each run session (or a schedule's target session) belongs to, by session ID.
        var scheduleTitlesBySession: [String: String] = [:]
        /// Run sessions already handed to `--archive-session`, so a refusal is not retried all day.
        var archivedScheduleRuns = Set<String>()
        let workMonitor = PCodeWorkMonitor()
        @Published var reviewItems: [String: PCodeReviewItem] = [:]
        var taskStartDrafts: [String: String] = [:]
        /// Tasks taken in a blank pane before its session ID was created; bound on first report.
        var pendingTakenTasks: [UUID: [(project: String, taskID: String)]] = [:]
        let paneTitles = PCodePaneTitleSignal()
        let usageStore = PCodeUsageStore(routing: { .shared })
        @Published var unseenIDs: Set<String> = Set(
            UserDefaults.standard.stringArray(forKey: PCodeWorkspace.unseenKey) ?? []
        )
        @Published var lockedRunningIDs: Set<String> = []
        /// Bumped whenever an input of `activeDiskSessionIDs` changes.
        var activeDiskGeneration = 0
        var activeDiskMemo: (generation: Int, ids: Set<String>)?
        @Published var acknowledgedFailures: [String: String] =
            (UserDefaults.standard.dictionary(forKey: PCodeWorkspace.acknowledgedFailuresKey) as? [String: String]) ?? [:]
        var failuresSeeded: Bool = UserDefaults.standard.bool(forKey: PCodeWorkspace.failuresSeededKey) {
            didSet {
                if failuresSeeded != oldValue {
                    UserDefaults.standard.set(failuresSeeded, forKey: PCodeWorkspace.failuresSeededKey)
                }
            }
        }
        var archivedFailuresSeeded: Bool = UserDefaults.standard.bool(forKey: PCodeWorkspace.archivedFailuresSeededKey) {
            didSet {
                if archivedFailuresSeeded != oldValue {
                    UserDefaults.standard.set(archivedFailuresSeeded, forKey: PCodeWorkspace.archivedFailuresSeededKey)
                }
            }
        }
        /// Per session, the highest completed turn count (`session.json.turns`) the user has seen.
        /// Drives unread detection across restarts and host idle-stops.
        var lastSeenTurns: [String: Int] =
            (UserDefaults.standard.dictionary(forKey: PCodeWorkspace.lastSeenTurnsKey) as? [String: Int]) ?? [:] {
            didSet {
                if lastSeenTurns != oldValue {
                    UserDefaults.standard.set(lastSeenTurns, forKey: PCodeWorkspace.lastSeenTurnsKey)
                }
            }
        }
        var lastSeenTurnsSeeded: Bool = UserDefaults.standard.bool(forKey: PCodeWorkspace.lastSeenTurnsSeededKey) {
            didSet {
                if lastSeenTurnsSeeded != oldValue {
                    UserDefaults.standard.set(lastSeenTurnsSeeded, forKey: PCodeWorkspace.lastSeenTurnsSeededKey)
                }
            }
        }
        /// `hosts/stopped/<session_id>.json` timestamps already absorbed into `unseenIDs`,
        /// so marking read doesn't re-trigger unread while the stopped file remains for CLI `/attach`.
        var stoppedUnseenAbsorbed: [String: Double] =
            (UserDefaults.standard.dictionary(forKey: PCodeWorkspace.stoppedUnseenAbsorbedKey) as? [String: Double]) ?? [:] {
            didSet {
                if stoppedUnseenAbsorbed != oldValue {
                    UserDefaults.standard.set(stoppedUnseenAbsorbed, forKey: PCodeWorkspace.stoppedUnseenAbsorbedKey)
                }
            }
        }
        /// Per session, how much of its transcript the user had seen when they last left
        /// it read (`PCodeNewDivider.Position`, encoded), for the transcript's "New" divider.
        var lastSeenPositions: [String: String] =
            (UserDefaults.standard.dictionary(forKey: PCodeWorkspace.lastSeenKey) as? [String: String]) ?? [:] {
            didSet {
                if lastSeenPositions != oldValue {
                    UserDefaults.standard.set(lastSeenPositions, forKey: PCodeWorkspace.lastSeenKey)
                }
            }
        }
        var stableSessionOrder = PCodeProjectSessionOrder()
        var actionableReviewIDs: Set<String> = []
        /// Tracks when each row entered `.running` or `.waiting` for stable start-order sorting.
        var activityTracker = PCodeSidebarActivityTracker()
        /// Hosts whose `unseen` flag the user answered with Mark as Read, keyed by
        /// `sessionID -> "<hostID>:<turns>"`: the flag stays up until someone attaches, so
        /// persist dismissals across app restarts and host idle-stops without colliding across hosts.
        var hostUnseenDismissed: [String: String] =
            (UserDefaults.standard.dictionary(forKey: PCodeWorkspace.hostUnseenDismissedKey) as? [String: String]) ?? [:] {
            didSet {
                if hostUnseenDismissed != oldValue {
                    UserDefaults.standard.set(hostUnseenDismissed, forKey: PCodeWorkspace.hostUnseenDismissedKey)
                }
            }
        }
        var lastHistoryReload = Date.distantPast
        var restoring = false
        var hasRestored = false
        var historyReloadWork: DispatchWorkItem?
        var historyGeneration = 0
        var pendingHistoryCallbacks: [([PCodeSessionInfo]) -> Void] = []
        @Published var pinnedFolders: [String] = (UserDefaults.standard.stringArray(forKey: PCodeWorkspace.pinnedKey) ?? [])
            .map(PCodeWorkspace.normalizePath)
        @Published var hiddenFolders: Set<String> = Set(
            (UserDefaults.standard.stringArray(forKey: PCodeWorkspace.hiddenKey) ?? []).map(PCodeWorkspace.normalizePath)
        )
        @Published var folderOrder = UserDefaults.standard.stringArray(forKey: PCodeFolderOrdering.orderKey) ?? []
        /// Defer order reconciliation until a compound transition has finished.
        var folderOrderSyncSuppressionDepth = 0
        @Published var recentLimits: [String: Int] = [:]
        @Published var starredSessionIDs: Set<String> = Set(
            UserDefaults.standard.stringArray(forKey: PCodeWorkspace.starredKey) ?? []
        )
        /// Sessions this app hibernated, by the pid of the host still letting go of each.
        var releasing: [String: Int32] = [:]
        var restarting = false
    }
}
