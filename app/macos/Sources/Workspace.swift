import AppKit
import Combine
import GhosttyKit
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

/// A presentation: selection, navigation and layout belong here, not on the
/// application resources shared with the other windows.
final class Workspace: ObservableObject {
    let resources: Resources
    private var resourceSubscription: AnyCancellable?
    private var spacesSubscription: AnyCancellable?
    private let sharedOwner: Workspace?
    var serviceOwner: Workspace { sharedOwner ?? self }
    /// Do not use the key window to find a background session's host. The
    /// service owner may be detached while other presentations are visible.
    var presentations: [Workspace] {
        let visible = resources.activePresentations()
        return visible.isEmpty && window == nil ? [self] : visible
    }
    @Published var presentedSpaceID: UUID?
    var previousSpaceID: UUID?
    var restoringSpace = false
    var waitingForSceneRestore = false

    private(set) var panes: [SessionPane] {
        get { resources.panes }
        set {
            resources.panes = newValue
            paneTitles.observe(panes: panes)
            syncDetachedHostStatuses()
            resources.sessionHistory.publish()
        }
    }
    /// Sessions listed as open with no pcode running for them: not yet shown
    /// since launch (lazy restore) or hibernated while idle in the background.
    /// Selecting one starts it in a pane (`wake`).
    private(set) var dormant: [SessionInfo] {
        get { resources.dormant }
        set {
            resources.dormant = newValue
            syncDetachedHostStatuses()
            resources.sessionHistory.publish()
        }
    }
    /// Sessions open here, live or dormant.
    var openSessionIDs: Set<String> {
        Set(panes.compactMap(\.sessionID)).union(dormant.map(\.id))
    }
    @Published var selected: UUID? {
        didSet {
            if selected != oldValue {
                pendingSplit = []
                sessionSplit.select(selected)
                settleReadSessionsSoon()
            }
        }
    }
    /// The sessions shown side by side. `selected` is the focused one.
    @Published var sessionSplit = SessionSplit() {
        didSet {
            updateForkLinesInView()
            guard oldValue.isSplit || sessionSplit.isSplit else { return }
            settleReadSessionsSoon()
            MainActor.assumeIsolated { fitInspectorsToSplit(from: oldValue) }
        }
    }
    /// Every running session at once, over the split, while it is open (`RunningGrid`).
    @Published var runningGrid: RunningGrid? {
        didSet {
            guard runningGrid?.heldPaneIDs != oldValue?.heldPaneIDs else { return }
            updateForkLinesInView()
            settleReadSessionsSoon()
        }
    }
    @MainActor lazy var everyoneMessage = EveryoneMessage()
    @MainActor lazy var failedOffer = FailedSessionsOffer()
    @MainActor lazy var columnSpotlight = ColumnSpotlight()
    @MainActor lazy var forkTree = ForkTreePresenter(workspace: self)
    /// The saved sessions a split is waiting on while their old hosts exit.
    var pendingSplit = Set<String>()

    /// Only the main pane hosts the overview. Promote an interactive secondary pane
    /// through normal selection, but never switch sessions for a background request.
    @MainActor
    func prepareForAgentOverview(_ pane: SessionPane) {
        if Self.shouldPromoteForAgentOverview(
            pane.id, selected: selected, alongside: sessionSplit.paneIDs, peeked: peek.target?.paneID
        ), panes.contains(where: { $0 === pane }) {
            select(pane)
        }
        if selectedPane === pane { dismissDockedConductorIfNeeded() }
    }

    static func shouldPromoteForAgentOverview(
        _ target: UUID, selected: UUID?, alongside: [UUID], peeked: UUID?
    ) -> Bool {
        target != selected && (alongside.contains(target) || target == peeked)
    }

    /// Live scrub progress for switching workspace surfaces (Sessions, Browser, Board, Terminal).
    let spaceSwipe = SpaceSwipeProgress()
    /// Live scrub progress for switching Spaces (Personal, Work, ...) in the main sidebar.
    let activeSpaceSwipe = SpaceSwipeProgress()
    /// Discrete preview step (+1 / -1) for any active Space swipe, shared with `SpaceBar`.
    let spaceSwipePreview = SpaceSwipeStep()
    @Published var spaceLayout = SpaceLayout() {
        didSet {
            if spaceLayout.focused != .sessions { peekPromotion = nil }
            hideDrawerForTerminalSpace()
            // Maximizing a session hides its neighbours of both kinds, so they return together.
            if !oldValue.isSplit, spaceLayout.isSplit, sessionSplit.zoomed { sessionSplit.toggleZoom() }
            if oldValue.fractionKey != spaceLayout.fractionKey, spaceLayout.right != nil {
                spaceFraction = UserDefaults.standard.object(forKey: spaceLayout.fractionKey) as? Double ?? 0.5
            }
            if oldValue.visible.contains(.terminal) != spaceLayout.visible.contains(.terminal)
                || oldValue.visible.contains(.sessions) != spaceLayout.visible.contains(.sessions) {
                syncOcclusion()
            }
        }
    }
    @Published var spaceFraction: CGFloat = 0.5 {
        didSet {
            UserDefaults.standard.set(Double(spaceFraction), forKey: spaceLayout.fractionKey)
        }
    }
    /// Space-scoped shared shell tabs across all sessions in this Space.
    var terminals: TerminalStore { resources.terminals }
    private var terminalsSubscription: AnyCancellable?
    /// Whether the shared bottom shell drawer is open under Sessions in this window.
    @Published var shellDrawerVisible = false {
        didSet {
            if shellDrawerVisible != oldValue {
                syncOcclusion()
            }
        }
    }

    // A Ghostty NSView can have only one parent. Move it, never mirror it.
    private func hideDrawerForTerminalSpace() {
        if spaceLayout.visible.contains(.terminal), shellDrawerVisible {
            shellDrawerVisible = false
        }
    }

    var showingBoard: Bool { spaceLayout.focused == .board }

    @MainActor var spaceStore: SpaceStore { resources.spaceStore }

    /// The app-wide ⌘K palette, while it is up.
    @Published var commandPalette: CommandPaletteRequest?
    /// The palette's choice, run once its sheet has finished closing.
    var pendingCommandPaletteAction: CommandPalette.Action?
    /// This window's Conductor presentation (shown, docked or popped out, scope).
    let conductor = ConductorPresentation()
    private var conductorSubscription: AnyCancellable?
    let navigator = NavigationStore()
    private var navigatorSubscription: AnyCancellable?
    /// Temporarily suppresses `select(_:)` auto-focus when a Conductor RPC switches sessions in split mode.
    var suppressNextSelectFocus = false
    /// Account profile ID used by Conductor (defaults to Default profile).
    var conductorProfileID: UUID {
        get { resources.conductorProfileID }
        set { resources.conductorProfileID = newValue }
    }
    /// Whether the Archived Sessions sheet is up.
    @Published var showingArchivedSessions = false
    /// Live background hosts not currently open in a pane, published only when the detached subset changes.
    private(set) var detachedHostStatuses: [String: HostStatus] {
        get { resources.detachedHostStatuses }
        set {
            let oldValue = resources.detachedHostStatuses
            resources.detachedHostStatuses = newValue
            if Set(detachedHostStatuses.keys) != Set(oldValue.keys) { resources.sessionHistory.publish() }
        }
    }
    private var allHostStatuses: [String: HostStatus] {
        get { resources.allHostStatuses }
        set {
            resources.allHostStatuses = newValue
            resources.groupInputsChanged.send()
        }
    }
    private var projectPaneSubscription: AnyCancellable?

    private var hostWatcherSubscription: AnyCancellable?
    private var hostScanSubscription: AnyCancellable?
    @Published var editingSchedule: ScheduleEditTarget?
    @Published var collapsedScheduleFolders: Set<String> = []
    @Published var boardProjectPath: String?
    let boardFilter = BoardFilter()
    let boardKeyboard = MainActor.assumeIsolated { BoardKeyboard() }
    /// The session shown before the current one, for Quick Keys' last session.
    private(set) var previousSelection: (paneID: UUID, sessionID: String?)?
    var boardSearch: String {
        get { boardFilter.search }
        set { boardFilter.search = newValue }
    }
    var workMonitor: WorkMonitor { resources.workMonitor }
    var reviewItems: [String: ReviewItem] {
        get { resources.reviewItems }
        set {
            resources.reviewItems = newValue
            resources.sessionHistory.reviewed(newValue.values)
            let actionable = Set(newValue.compactMap { $0.value.snapshot.status.needsAction ? $0.key : nil })
            if actionable != resources.actionableReviewIDs {
                resources.actionableReviewIDs = actionable
                resources.sessionHistory.publish()
            } else {
                for workspace in presentations {
                    if let id = workspace.selectedPane?.sessionID, actionable.contains(id) {
                        workspace.sidebarList.captureSelectedPosition()
                    }
                }
            }
        }
    }
    @Published var reviewTarget: ReviewTarget?
    @Published var inProgressTarget: InProgressTarget?
    @Published var showingQuickAddTask = false
    @Published var quickAddProjectPath: String?
    @Published var editingTask: TaskEditTarget?
    @Published var expandedBacklogFolders: Set<String> = []

    let ghostty: Ghostty.App
    let peek = PeekController()
    /// Dedicated publisher for `peek.target` so sidebar rows can outline the peeked item
    /// without firing `Workspace.objectWillChange`.
    let peekTargetMirror: PeekTargetMirror
    /// The sidebar row a click chose, highlighted ahead of its session being shown.
    let pendingSelection = PendingSelection()
    /// Pane title changes, for the sidebar's short-id map (`SidebarTitleDetail`).
    var paneTitles: PaneTitleSignal { resources.paneTitles }
    /// Transient handoff when a peeked session is clicked/opened into the active scrollback.
    @Published private(set) var peekPromotion: PeekPromotion?
    var usageStore: UsageStore { resources.usageStore }

    func clearPeekPromotion(token: UUID) {
        if peekPromotion?.token == token {
            peekPromotion = nil
        }
    }
    let sessionSearch = SessionSearchModel()
    private var sessionSearchSubscription: AnyCancellable?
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
    let windowVisibility = WindowVisibility()
    /// The workspace window, for confirmation sheets; set by its controller.
    weak var window: NSWindow?
    private var observers: [NSObjectProtocol] = []
    private var typographySizeSubscription: AnyCancellable?
    private var ghosttyOverrideSubscription: AnyCancellable?
    private var lastTypographySize: Double = Typography.shared.size
    private static let openKey = "PCodeWorkspaceOpenSessions"
    private static let openTouchedKey = "PCodeWorkspaceOpenTouched"
    /// A one-time copy of the open list from before open sessions expired (`sweepExpiredOpen`).
    private static let openBackupKey = "PCodeWorkspaceOpenSessions.backupPreExpiry"
    private static let selectedKey = "PCodeWorkspaceSelectedSession"

    /// Since when the selected pane has been continuously viewed, for the read dwell.
    private var viewedSince: Date?
    private var dwellWork: DispatchWorkItem?
    private var badgeSubscription: AnyCancellable?
    private var profileConfigSubscription: AnyCancellable?

    init(ghostty: Ghostty.App, sharing owner: Workspace? = nil) {
        sharedOwner = owner?.serviceOwner
        resources = owner?.resources ?? Resources()
        self.ghostty = ghostty
        resources.terminals.attach(ghostty: ghostty)
        sidebarList = SidebarStore(history: resources.sessionHistory, readState: resources.readState)
        self.peekTargetMirror = PeekTargetMirror(peek: peek)
        resourceSubscription = resources.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        conductorSubscription = conductor.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        navigatorSubscription = navigator.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        terminalsSubscription = resources.terminals.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        if sharedOwner == nil {
            resources.terminals.shownTabChanged = { [weak self] in self?.syncOcclusion() }
            resources.terminals.lastTabClosed = { [weak self] spaceID, hadFocus in
                self?.lastShellTabClosed(in: spaceID, hadFocus: hadFocus)
            }
        }
        connectSidebarList()
        sidebarList.projectGroupsCache.observe(resources.objectWillChange)
        sidebarList.projectGroupsCache.observe(resources.groupInputsChanged)
        sidebarList.projectGroupsCache.observe(resources.sessionHistory.allHistoryChanged)
        projectPaneSubscription = resources.$panes.sink { [weak self] panes in
            self?.sidebarList.projectGroupsCache.observe(panes: panes)
        }
        MainActor.assumeIsolated {
            // Only opening and closing: its query and results redraw the panel alone.
            sessionSearchSubscription = sessionSearch.$isActive.dropFirst().sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            spacesSubscription = spaceStore.objectWillChange.sink { [weak self] _ in
                self?.sidebarList.objectWillChange.send()
            }
            sidebarList.projectGroupsCache.observe(ProfileStore.shared.$config)
            profileConfigSubscription = ProfileStore.shared.$config
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.sidebarList.projectGroupsCache.invalidate()
                    if let self, !self.activeSpace.projectScope.profileIDs.isEmpty { self.reconcileSpaceMembership() }
                    self?.sidebarList.objectWillChange.send()
                }
        }
        if sharedOwner == nil { connectHistory() }
        StartupTrace.mark("workspace init")
        sidebar.host = self
        WorkspaceMode.warmLoginShellCache()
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
            }
        }
        peek.windowProvider = { [weak self] in self?.window }
        peek.canOpenOnHover = { [weak self] in
            guard let self else { return false }
            return self.sidebar.menuTrackingDepth == 0 && !self.isConductorSplitOverlay
        }
        peek.handleEscape = { [weak self] in
            guard let self else { return .dismissPeek }
            if let win = self.window, WorkspacePreview.active(in: win) != nil {
                return .passThrough
            }
            // Or the next result's preview would reopen what Escape is closing.
            MainActor.assumeIsolated { self.sessionSearch.cancelPreview() }
            if let win = self.window,
               let input = win.firstResponder as? NSTextInputClient,
               input.hasMarkedText() {
                return .passThrough
            }
            if let paneID = self.peek.target?.paneID,
               let composer = self.panes.first(where: { $0.id == paneID })?.composer {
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
               children.contains(where: { $0.isVisible && ($0.className.contains("Popover") || $0 is FloatingPanel) }) {
                return .passThrough
            }
            return .dismissPeek
        }
        peek.onRestoreFocus = { [weak self] in
            guard let self, !self.showingDirectoryPicker,
                  self.window?.isKeyWindow == true
            else { return }
            // A Peek opened from session search hands the keyboard back to its field.
            let searching = MainActor.assumeIsolated {
                guard self.sessionSearch.isActive else { return false }
                self.sessionSearch.focus()
                return true
            }
            if searching { return }
            guard let pane = self.selectedPane else { return }
            DispatchQueue.main.async { pane.focusInput() }
        }
        let center = NotificationCenter.default
        // Ensure menu tracking observers are installed before the first sidebar hover/menu click.
        _ = MenuTracking.shared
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

    private func connectSidebarList() {
        sidebarList.rowFacts = { [weak self] in self?.rowFacts ?? .init() }
        sidebarList.dormant = { [weak self] in self?.dormant ?? [] }
        sidebarList.detachedHosts = { [weak self] in self?.detachedHostStatuses ?? [:] }
        sidebarList.hostsKnown = { [weak self] in self?.resources.hostsKnown ?? false }
        sidebarList.selectedPane = { [weak self] in self?.selectedPane }
        sidebarList.currentSpace = { [weak self] in self?.activeSpace }
        sidebarList.unreadCount = { [weak self] in self?.unreadCount ?? 0 }
        sidebarList.rowsWillMove = { [weak self] in
            self?.peek.clearHoverAndUnpinned()
        }
        // Other views still observe the whole workspace.
        sidebarList.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }.store(in: &sidebarListSubscriptions)
        // The list's views don't, and its rows depend on these.
        Publishers.Merge($selected.dropFirst().map { _ in }, $presentedSpaceID.dropFirst().map { _ in })
            .sink { [weak self] in self?.sidebarList.objectWillChange.send() }
            .store(in: &sidebarListSubscriptions)
    }

    /// The application host starts these once, never when constructing a presentation.
    func startApplicationServices() {
        guard sharedOwner == nil, reconcileTimer == nil else { return }
        typographySizeSubscription = Typography.shared.$size
            .map(Typography.clampSize)
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] newSize in
                guard let self else { return }
                let apply = {
                    let delta = Int((newSize - self.lastTypographySize).rounded())
                    self.lastTypographySize = newSize
                    guard delta != 0 else { return }
                    self.applyFontSizeDelta(delta, reset: newSize == Typography.defaultSize)
                }
                if Thread.isMainThread {
                    apply()
                } else {
                    DispatchQueue.main.async(execute: apply)
                }
            }
        ghosttyOverrideSubscription = Typography.shared.ghosttyOverridePublisher
            .sink { [weak self] _ in
                self?.ghostty.reloadConfig()
            }
        // Anything the sidebar redraws for can change the unread count.
        badgeSubscription = objectWillChange
            .debounce(for: .milliseconds(120), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateDockBadge() }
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
                self.terminals.surfaceClosed(view, processAlive: processAlive)
            }
        })
        observers.append(center.addObserver(
            forName: ProfileStore.profileWillBeDeletedNotification,
            object: ProfileStore.shared,
            queue: nil
        ) { [weak self] note in
            guard let self, let deletedID = note.userInfo?["profileID"] as? UUID else { return }
            MainActor.assumeIsolated {
                if self.conductorProfileID == deletedID {
                    self.setConductorProfile(Profile.defaultID)
                }
            }
        })
        hostWatcherSubscription = HostWatcher.shared.$statuses
            .receive(on: DispatchQueue.main)
            .sink { [weak self] statuses in
                self?.handleHostStatusesUpdate(statuses)
            }
        // Delivered like the statuses above, so after the first of them.
        hostScanSubscription = HostWatcher.shared.$hasScanned
            .filter { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.resources.hostsKnown = true
                self.shareUnreadOnceKnown()
                self.presentations.first { $0.sidebarList.groupMode == .todo }?.sidebarList.startToDoIfNeeded()
            }
        resources.taskBoard.start(
            isSettledRun: { [weak self] in self?.isSettledScheduleRun($0) ?? false },
            archiveRun: { [weak self] in self?.runSessionCommand(.archive, id: $0, quiet: true) })
        if TaskBoardStore.firesSchedules {
            workMonitor.start(self)
        }
        let attention = resources.attention
        let notificationWatcher = attention.notificationWatcher
        notificationWatcher.onTraffic = { [weak attention] event in
            MainActor.assumeIsolated {
                attention?.showTraffic(event)
            }
        }
        notificationWatcher.onEvent = { [weak attention] event in
            MainActor.assumeIsolated {
                attention?.receive(event)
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
                guard !event.sessionID.isEmpty, let target = WorkspaceController.navigationWorkspace() else { return }
                let pane = target.openSessionFromNotification(
                    sessionID: event.sessionID,
                    workspacePath: event.workspace,
                    event: event)
                let owner = pane.map { target.presentation(for: $0) } ?? target
                owner.window?.makeKeyAndOrderFront(nil)
            }
        }
        notificationWatcher.onPeek = { event in
            MainActor.assumeIsolated {
                guard !event.sessionID.isEmpty, let target = WorkspaceController.navigationWorkspace() else { return }
                target.window?.makeKeyAndOrderFront(nil)
                target.peekNotificationSession(event.sessionID)
            }
        }
        notificationWatcher.sessionLabel = { [weak self] sessionID in
            self?.notificationCardLabel(sessionID: sessionID) ?? (nil, nil)
        }
        notificationWatcher.onSendReply = { [weak self] event, answer, inline in
            await self?.replyToSessionAttention(event, answer: answer, inline: inline) ?? false
        }
        MainActor.assumeIsolated {
            notificationWatcher.start()
            AgentStatusStore.shared.start(self)
            StatusMenu.shared.apply()
            QuestionPanel.shared.start(notificationWatcher)
        }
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
    func sessionReported(_ pane: SessionPane, sessionID: String?, hostID: String?) {
        if let sessionID, !sessionID.isEmpty {
            resources.taskBoard.bindTakenTasks(paneID: pane.id, sessionID: sessionID)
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
        sessionIDChanged(pane, from: old)
        syncDetachedHostStatuses()
        saveOpen()
        if pane.id == selected { saveSelected() }
        resources.sessionHistory.scheduleReload()
    }

    private var reconcileTimer: Timer?
    private static let reconcileInterval: TimeInterval = 5
    /// How often the reconcile tick rereads saved sessions. History otherwise
    /// reloads only on this window's own events, so sessions updated elsewhere
    /// (a terminal, another window, a worker) went missing or kept a stale age.
    private static let historyReconcileInterval: TimeInterval = 30

    /// The periodic backstop: hibernate idle panes and reread saved sessions.
    @MainActor
    func reconcilePanes(now: Date = Date()) {
        hibernateIdlePanes(now: now)
        if resources.hostsKnown, resources.readState.hasReconciled {
            resources.readState.pollMobileUnread()
        }
        // Nobody sees the sidebar while the window is hidden; `syncOcclusion`
        // reloads when it shows again. Keep polling while unhosted CLI locks are
        // held so Keep Awake releases promptly once they finish with the display off.
        if (presentations.contains(where: { $0.windowVisibility.onScreen }) || !resources.sessionHistory.lockedRunningIDs.isEmpty),
           now.timeIntervalSince(resources.sessionHistory.lastHistoryReload) >= Self.historyReconcileInterval {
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
        activity: SessionPane.Activity,
        hostState: String?,
        work: PaneWork?,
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
        let mounted = Set(presentations.flatMap { $0.sessionSplit.paneIDs + ($0.runningGrid?.heldPaneIDs ?? []) + [$0.selected, $0.peek.target?.paneID].compactMap { $0 } })
        for pane in panes {
            if mounted.contains(pane.id) || otherOwner(of: pane) != nil {
                pane.lastShownAt = now
                noteShown(pane)
                continue
            }
            guard !pane.hibernating, !isInFollowedFork(pane),
                  Self.shouldHibernate(
                    hiddenFor: now.timeIntervalSince(pane.lastShownAt),
                    after: after,
                    ready: pane.isReady,
                    activity: pane.activity,
                    hostState: pane.hostStatus?.state,
                    work: pane.work,
                    hasShell: false,
                    turns: info(for: pane)?.turns ?? 0)
            else { continue }
            hibernate(pane)
        }
    }

    /// Have the host stop once this pane lets go (`release`), then let go:
    /// the pane becomes a dormant row that `wake` starts again.
    @MainActor
    private func hibernate(_ pane: SessionPane) {
        guard let sessionID = pane.sessionID, let info = info(for: pane) else { return }
        pane.hibernating = true
        let hostID = pane.hostID ?? pane.hostStatus?.hostID
        let hostPID = pane.hostStatus?.pid
        let after = Self.hibernateMinutes * 60
        HostControlRPC.release(sessionID: sessionID, hostID: hostID) { [weak self, weak pane] ok in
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
                && !self.holdsSession(pane.id) && self.otherOwner(of: pane) == nil
                && Date().timeIntervalSince(pane.lastShownAt) >= after
                && pane.work?.isQuiet == true && pane.sessionID == sessionID
            guard stillIdle, let index = self.panes.firstIndex(where: { $0 === pane }) else {
                // Shown or busy again: take the release back, so the host neither
                // stops when this pane later lets go nor keeps its worktree then.
                HostControlRPC.release(sessionID: sessionID, hostID: hostID, cancel: true) { _ in }
                return
            }
            if let hostPID { self.resources.releasing[sessionID] = hostPID }
            // Listed as dormant first, so the session is never briefly a detached host.
            self.dormant.append(info)
            self.peek.clearHover(paneID: pane.id)
            self.panes.remove(at: index)
            // As `close` lets go of a pane, but leaving its host to `release`.
            // Out of `panes` first: a terminal's close notification finds no pane.
            ParkedTranscripts.shared.remove(pane)
            pane.detachAgentHandlers()
            pane.composer.stop()
            self.saveOpen()
        }
    }

    private func syncDetachedHostStatuses() {
        let openIDs = openSessionIDs
        let detached = allHostStatuses.filter { !openIDs.contains($0.key) }
        if detached != detachedHostStatuses {
            detachedHostStatuses = detached
        }
    }

    private func handleHostStatusesUpdate(_ statuses: [String: HostStatus]) {
        let readState = resources.readState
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
                resources.attention.resolveAlerts(sessionID: id, kinds: ["approval"])
            }
        }
        for (id, host) in newDetached {
            guard let old = prevDetached[id], old.hostID == host.hostID else { continue }
            if !old.waitingForUser && host.waitingForUser {
                announceTransition(sessionID: id, title: host.title, kind: "approval")
            } else if !host.isWorking, old.isWorking || host.turns > old.turns,
                      readState.hostReportsUnseen(host), host.outcome == "done" || host.isFailedOutcome {
                announceTransition(sessionID: id, title: host.title, kind: host.isFailedOutcome ? "failed" : "completed")
            }
        }

        // Persist unseen responses from detached hosts so the badge survives host idle-stop
        // and non-selected pane opens (`reopen()`).
        for (id, host) in newDetached { readState.absorbUnseen(id, from: host) }
        // A dormant row shows its host's state while one runs (still letting go
        // after hibernating, or a terminal attached to it elsewhere).
        let dormantIDs = dormant.map(\.id)
        for id in dormantIDs {
            if let host = statuses[id] { readState.absorbUnseen(id, from: host) }
        }
        // Reopened open panes (e.g. across app restart) also inherit a background host's unseen flag
        // unless the user is actively viewing that pane right now.
        for pane in panes {
            guard let id = pane.sessionID, let host = statuses[id],
                  readState.hostReportsUnseen(host) else { continue }
            let owner = presentation(for: pane)
            if !owner.isViewed(pane) { owner.markUnseen(pane) }
        }
        // Starting a new turn clears any previous error acknowledgment and prior attention flag.
        // Require an observed idle -> working transition (`previous[id]?.isWorking == false`)
        // and a short grace window so a fast mid-turn `notify_user` arriving ahead of the poll
        // or a reconnect to an already-working host never wipes live attention.
        let now = Date()
        for (id, host) in statuses where host.isWorking {
            if readState.acknowledgedFailures[id] != nil { readState.clearAcknowledgedFailure(id) }
            readState.restoreWarning(id)
            if previous[id]?.isWorking == false { resources.attention.turnStarted(id, now: now) }
        }
        readState.pruneDismissedHosts(liveStatuses: statuses)
        if dormantIDs.contains(where: { previous[$0] != statuses[$0] })
            || newDetached.contains(where: {
                previous[$0.key]?.runningCommands != $0.value.runningCommands
                    || previous[$0.key]?.quietSince != $0.value.quietSince
            }) {
            resources.objectWillChange.send()
        }
        syncActivityTracker()

        // Reload history when a newly-seen detached host isn't in history yet, a detached host
        // disappears (cleaning up zero-turn stopped hosts / refreshing finished metadata), or a
        // detached host finishes a turn.
        let appearedUnknown = newDetached.keys.contains { previous[$0] == nil && resources.sessionHistory.historyByID[$0] == nil }
        let disappeared = prevDetached.keys.contains { newDetached[$0] == nil && !openIDs.contains($0) }
        let turnFinished = newDetached.contains { id, host in
            guard let prev = prevDetached[id] else { return false }
            return host.turns != prev.turns
        }
        if appearedUnknown || disappeared || turnFinished {
            resources.sessionHistory.scheduleReload()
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
            DispatchQueue.main.async {
                let isDark = NSApplication.shared.effectiveAppearance.isDark
                if Typography.shared.overrideIsStale(systemIsDark: isDark) { self?.ghostty.reloadConfig() }
                self?.syncColorScheme()
            }
        }
    }

    func syncColorScheme() {
        terminals.allSurfaces.forEach(PCode.applyColorScheme)
    }

    var selectedPane: SessionPane? { panes.first { $0.id == selected } }

    // MARK: Window navigation

    @MainActor var navigationBackTitle: String? { navigator.history.next(.back, valid: canRestore)?.title }
    @MainActor var navigationForwardTitle: String? { navigator.history.next(.forward, valid: canRestore)?.title }
    @MainActor var canNavigateBack: Bool { navigationBackTitle != nil }
    @MainActor var canNavigateForward: Bool { navigationForwardTitle != nil }
    @MainActor func navigateBack() { navigate(.back) }
    @MainActor func navigateForward() { navigate(.forward) }

    @MainActor private func navigationLocation() -> NavigationLocation? {
        let pane = selectedPane
        let board = showingBoard ? effectiveBoardProjectPath : nil
        let conductorLocation = conductor.isDockedVisible
            ? NavigationLocation.Conductor(profile: conductorProfileID, scope: conductor.scope,
                                                project: conductor.selectedProjectPath) : nil
        guard pane != nil || board != nil || conductorLocation != nil else { return nil }
        let inspector = pane.map { NavigationLocation.Inspector($0) }
        let title: String
        if conductorLocation != nil {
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
                     boardSearch: showingBoard ? boardSearch : "", conductor: conductorLocation,
                     inspector: inspector, position: pane?.navigationPosition?(), title: title,
                     responder: window?.firstResponder as? NSView, split: sessionSplit)
    }

    /// Called by explicit navigation commands, not by observers of selected or activeFilePath.
    func leaveNavigationLocation() {
        guard !resources.restoring, !navigator.replaying else { return }
        MainActor.assumeIsolated { navigator.leave(navigationLocation()) }
    }

    @MainActor private func navigationPane(_ location: NavigationLocation) -> SessionPane? {
        panes.first { $0.id == location.paneID || (location.sessionID != nil && $0.sessionID == location.sessionID) }
    }

    @MainActor private func canRestore(_ location: NavigationLocation) -> Bool {
        if let board = location.board { return !board.isEmpty && includesProject(board) && TaskBoardVisibility.shared.enabled }
        if location.conductor != nil { return !conductor.isPoppedOut }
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

    @MainActor private func navigate(_ direction: NavigationHistory.Direction) {
        guard !navigator.replaying else { return }
        let generation = navigator.supersede()
        guard let destination = navigator.history.next(direction, valid: canRestore) else { return }
        if navigationPane(destination) == nil, let id = destination.sessionID,
           let info = dormant.first(where: { $0.id == id }) {
            // Keep both stacks untouched until the host lets go. A newer navigation
            // or a closed destination must not resurrect the dormant pane.
            afterHostRelease(id) { [weak self] in
                guard let self, self.navigator.generation == generation,
                      self.canRestore(destination),
                      self.dormant.contains(where: { $0.id == id }) || self.navigationPane(destination) != nil,
                      self.open(self.resources.sessionHistory.historyByID[id] ?? info, select: false) != nil else { return }
                self.commitNavigation(direction)
            }
            return
        }
        commitNavigation(direction)
    }

    @MainActor private func commitNavigation(_ direction: NavigationHistory.Direction) {
        // Before the place being left is noted, so coming forward again finds the split.
        closeRunningGrid()
        navigator.move(direction, from: navigationLocation()) { canRestore($0) && restoreNavigation($0) }
    }

    @MainActor private func restoreNavigation(_ location: NavigationLocation) -> Bool {
        let pane = navigationPane(location)
        if let pane, !includesProject(projectPath(for: pane)) || otherOwner(of: pane) != nil { return false }
        guard pane != nil || location.board != nil || location.conductor != nil else { return false }
        endSessionSearch()
        peek.dismiss(restoreFocus: false)
        showingDirectoryPicker = false
        if location.conductor == nil { dismissDockedConductorIfNeeded() }
        if let pane {
            if pane !== selectedPane || showingBoard {
                select(pane)
            }
            pendingSplit = []
            if var split = location.split, split.contains(pane.id) {
                split.select(pane.id)
                split.retain { id in
                    panes.contains { $0.id == id && includesProject(projectPath(for: $0)) && otherOwner(of: $0) == nil }
                }
                replaceSplit(with: split)
            }
            location.inspector?.restore(in: pane)
        }
        if let board = location.board {
            openBoard(for: board)
            boardSearch = location.boardSearch
        } else {
            if showingBoard { spaceLayout.activate(.sessions) }
        }
        if let saved = location.conductor {
            setConductorProfile(saved.profile)
            conductor.selectedProjectPath = saved.project
            setConductorScope(saved.scope)
            showConductor()
        }
        let generation = navigator.generation
        DispatchQueue.main.async { [weak self, weak pane] in
            guard let self, self.navigator.generation == generation else { return }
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

    // MARK: Session Attention & Notifications (`notify_user`)

    @discardableResult
    private func announceTransition(sessionID: String, title: String, kind: String) -> Bool {
        if kind == "completed" { workMonitor.settled(sessionID, in: self) }
        return resources.attention.announceTransition(
            sessionID: sessionID, title: title, workspace: resources.sessionHistory.historyByID[sessionID]?.workspace ?? "", kind: kind)
    }

    @MainActor
    @discardableResult
    func openSessionFromNotification(
        sessionID: String,
        workspacePath: String = "",
        allowWorkspaceFallback: Bool = true,
        event: SessionAttention? = nil
    ) -> SessionPane? {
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
        let openedPane: SessionPane?
        if let pane = panes.first(where: { $0.sessionID == sessionID }) {
            select(pane)
            openedPane = pane
        } else if let info = notificationInfo(sessionID: sessionID) {
            openedPane = open(info, select: true)
        } else if allowWorkspaceFallback, !workspacePath.isEmpty {
            let norm = Paths.normalize(workspacePath)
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

    /// Open a session from a review sheet, review notification, or past PR row, landing on its result.
    @MainActor
    @discardableResult
    func openSessionForReview(
        sessionID: String,
        allowWorkspaceFallback: Bool = false
    ) -> SessionPane? {
        guard let pane = openSessionFromNotification(
            sessionID: sessionID,
            allowWorkspaceFallback: allowWorkspaceFallback
        ) else { return nil }
        pane.openForReview()
        return pane
    }

    @MainActor
    private func applyNotificationViewModeRoute(_ event: SessionAttention, to pane: SessionPane) {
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
        case SessionAttention.handover:
            pane.showLiveBrowser()
        default:
            break
        }
    }

    /// The saved or open session a `pcode://session/<id>` link names, by its ID or a prefix of
    /// 8 or more characters that only one has. Reads the folder, since the history isn't
    /// loaded yet when a link launches the app.
    func linkedSessionID(_ id: String, root: URL = SessionInfo.root) -> String? {
        let saved = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        let known = Set(saved).union(panes.compactMap(\.sessionID))
        if known.contains(id) { return id }
        let matches = id.count >= 8 ? known.filter { $0.hasPrefix(id) } : []
        return matches.count == 1 ? matches.first : nil
    }

    func notificationInfo(sessionID: String) -> SessionInfo? {
        if let info = resources.sessionHistory.historyByID[sessionID] ?? resources.sessionHistory.allHistory.first(where: { $0.id == sessionID }) { return info }
        if SessionAttention.isSafeSessionID(sessionID) {
            let sessionDir = SessionInfo.root.appendingPathComponent(sessionID, isDirectory: true)
            let infoURL = sessionDir.appendingPathComponent("session.json", isDirectory: false)
            if !SessionAttention.isSymlink(sessionDir),
               !SessionAttention.isSymlink(infoURL),
               let data = try? Data(contentsOf: infoURL),
               let info = try? JSONDecoder().decode(SessionInfo.self, from: data),
               info.id == sessionID
            {
                return info
            }
        }
        return nil
    }

    /// Reopen the sessions open at last quit, and every session a background
    /// host holds; if none reopen, stays on the inline project launcher.
    func restore() {
        // Not into a window that is quitting to restart (a Dock click while
        // its panes close): the relaunched app reopens them. Nor twice.
        guard !restarting, !resources.restoring else { return }
        resources.restoring = true
        resources.sessionHistory.suspendFolderOrderSync()
        hasRestored = true
        StartupTrace.mark("restore start")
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
        var loaded: [SessionInfo] = []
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
            ready = SessionInfo.awaitRestarted(marked)
            StartupTrace.mark("restarted sessions awaited (\(marked.count))")
            // The panes launch next: without the login shell's env each runs
            // its own login shell to start pcode. Bounded; a slow shell
            // config falls back to that as before.
            WorkspaceMode.awaitLoginShellCache(timeout: 2)
            StartupTrace.mark("login-shell env awaited")
            // What `reopen` checks, read here rather than on the main thread.
            hosted = SessionInfo.hosted()
            openElsewhere = Set(saved.filter { !hosted.contains($0) && SessionInfo.isOpen($0) })
            if !savedHosts.isEmpty { liveHosts = SessionInfo.liveHostEntries() }
            steps.leave()
        }
        steps.notify(queue: .main) { [weak self] in
            guard let self else { return }
            self.resources.restoring = false
            Self.clearRestartMarker()
            let reopen: ([SessionInfo]) -> Void = { [weak self] all in
                StartupTrace.mark("history loaded (\(all.count) sessions)")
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
                self.resources.sessionHistory.resumeFolderOrderSync()
                StartupTrace.mark("reopen done (\(self.panes.count) panes)")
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

    /// Panes whose session had no id yet (no turn had run) are saved by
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

    /// The saved host panes still worth reopening: their host is alive, and it holds
    /// no session that is open already.
    static func reopenableHostPanes(
        _ saved: [SavedHostPane], live: [(id: String, pid: Int32, sessionID: String)],
        openSessions: Set<String>
    ) -> [(pane: SavedHostPane, sessionID: String?)] {
        return saved.compactMap { pane in
            guard PCode.valid(pane.hostID, length: 8...8, hex: true),
                  let entry = live.first(where: { $0.id == pane.hostID }) else { return nil }
            if !entry.sessionID.isEmpty, openSessions.contains(entry.sessionID) { return nil }
            return (pane, entry.sessionID.isEmpty ? nil : entry.sessionID)
        }
    }

    private func reopenHostPanes(_ saved: [SavedHostPane], live: [(id: String, pid: Int32, sessionID: String)]) {
        let reopenable = Self.reopenableHostPanes(
            saved, live: live, openSessions: Set(panes.compactMap(\.sessionID)))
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
        all: [SessionInfo], selectedID: String?,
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
            touched: resources.openTouched, unseen: resources.readState.unseenIDs, now: Date())
        var asleep: [SessionInfo] = []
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

    /// Give the shared history what it reads from the panes, hosts and windows, and what
    /// follows from it. Only the service owner does: every window shares one history.
    private func connectHistory() {
        let history = resources.sessionHistory
        history.inputs = { [weak self] in self?.historyInputs ?? .init() }
        history.didPublish = { [weak self] in self?.syncActivityTracker() }
        history.reload = { [weak self] in self?.reloadHistory() }
        resources.readState.unseenChanged = { [weak history] in history?.publish() }
        resources.readState.acknowledgedFailuresChanged = { [weak history] in
            history?.invalidateActiveDisk()
            history?.publish()
        }
    }

    private var historyInputs: HistoryStore.Inputs {
        .init(
            hasRestored: hasRestored,
            panes: panes,
            dormant: dormant,
            hosts: allHostStatuses,
            detachedHosts: detachedHostStatuses,
            unseenIDs: resources.readState.unseenIDs,
            acknowledgedFailures: resources.readState.acknowledgedFailures,
            actionableReviewIDs: resources.actionableReviewIDs,
            pages: presentations.filter { $0.sidebarList.historyLimit > 0 && $0.sidebarList.groupMode != .todo }.map {
                (limit: $0.sidebarList.historyLimit, scope: $0.sidebarList.historyScope)
            },
            todoPages: presentations.filter { $0.sidebarList.groupMode == .todo }.map {
                (limit: $0.sidebarList.historyLimit, scope: $0.sidebarList.historyScope)
            })
    }

    /// Reload the saved sessions off the main thread, and reconcile what depends on them.
    func reloadHistory(then done: (([SessionInfo]) -> Void)? = nil) {
        if let sharedOwner { return sharedOwner.reloadHistory(then: done) }
        let attentionGeneration = resources.attention.generation
        let tracked = resources.readState.trackedSessionIDs
            .union(resources.sessionHistory.starredSessionIDs).union(dormant.map(\.id))
        resources.sessionHistory.load(tracked: tracked, then: done) { [weak self] load in
            self?.historyLoaded(load, attentionGeneration: attentionGeneration)
        }
    }

    /// `attentionGeneration` is the attention store's as the load began.
    private func historyLoaded(_ load: HistoryStore.Load, attentionGeneration: UInt64) {
        let readState = resources.readState
        resources.sessionHistory.accept(load)
        resources.attention.merge(disk: load.attention, scanGeneration: attentionGeneration)
        // Archived elsewhere (CLI, /resume) while dormant here: it leaves the sidebar too.
        let archivedIDs = Set(load.archived.map(\.id))
        if dormant.contains(where: { archivedIDs.contains($0.id) }) {
            dormant.removeAll { archivedIDs.contains($0.id) }
            saveOpen()
        }
        let gone = load.gone
        if !gone.isEmpty {
            readState.prune(gone: gone)
            resources.sessionHistory.pruneStarred(gone: gone)
            resources.sessionHistory.forgetDone(gone)
            if dormant.contains(where: { gone.contains($0.id) }) {
                dormant.removeAll { gone.contains($0.id) }
                saveOpen()
            }
        }
        readState.seedFailures(
            listed: load.listed, archived: load.archived, hosted: load.hosted,
            hostStatuses: allHostStatuses, lockedRunning: load.lockedRunning)
        // Reconcile unread state from persisted turn counts and remembered stopped hosts.
        let viewedID = presentations.lazy.compactMap { workspace in
            workspace.selectedPane.flatMap { workspace.isViewed($0) ? $0.sessionID : nil }
        }.first
        let newlyUnseen = readState.reconcileTurnCounts(
            sessions: load.listed, viewedSessionID: viewedID, stoppedEntries: load.stoppedEntries)
        for id in newlyUnseen {
            if let pane = panes.first(where: { $0.sessionID == id }) {
                presentation(for: pane).markUnseen(pane)
            } else {
                readState.markUnread(id)
            }
        }
        shareUnreadOnceKnown()
        presentations.first { $0.sidebarList.groupMode == .todo }?.sidebarList.startToDoIfNeeded()
        resources.sessionHistory.publish()
        syncWatchedTaskProjects()
        resources.taskBoard.archiveSettledScheduleRuns()
        StartupTrace.mark("sidebar history set", once: true)
    }

    /// Hosts and history arrive in either order.
    private func shareUnreadOnceKnown() {
        guard resources.hostsKnown, resources.readState.hasReconciled else { return }
        applyMobileUnread()
        resources.readState.startSharing()
        resources.readState.startWatchingMobileUnread { [weak self] in
            self?.applyMobileUnread()
        }
    }

    /// Fold read/unread changes recorded by `pcode mobile` (`mobile-unread.json`) into the Mac app.
    func applyMobileUnread() {
        if let sharedOwner { return sharedOwner.applyMobileUnread() }
        let readState = resources.readState
        let pending = readState.pendingMobileMarks()
        guard !pending.isEmpty else { return }
        let maxUpdated = pending.map(\.entry.updated).max() ?? readState.mobileApplied
        readState.batchMobileApply(maxUpdated) {
            for (id, mark) in pending {
                let diskState = SessionInfo.diskReadState(sessionID: id)
                if diskState?.archived == true
                    || resources.sessionHistory.archivedHistory.contains(where: { $0.id == id }) {
                    continue
                }
                let pane = panes.first(where: { $0.sessionID == id })
                let liveHost = HostStatus.liveStatus(forSessionID: id)
                let savedTurns = resources.sessionHistory.historyByID[id]?.turns
                // Skip sessions deleted on disk so ghost IDs don't enter unseenIDs/lastSeenTurns.
                guard diskState != nil || pane != nil || liveHost != nil || savedTurns != nil else { continue }
                let stoppedEntry = liveHost == nil ? HostStatus.stoppedUnseenEntry(forSessionID: id) : nil
                guard ReadStateStore.shouldApplyMobileMark(
                    mark,
                    diskTurns: diskState?.turns,
                    savedTurns: savedTurns,
                    liveHost: liveHost,
                    stoppedEntry: stoppedEntry,
                    lastSeenTurns: readState.lastSeenTurns[id]
                ) else { continue }
                if let pane {
                    presentation(for: pane).setUnread(mark.unread, row: .pane(pane))
                } else {
                    let rowKey = Unread.key(sessionID: id, paneID: nil)
                    for workspace in presentations {
                        workspace.peek.clearHover(sessionID: id)
                        workspace.sidebarList.releasePosition(of: rowKey)
                    }
                    if mark.unread {
                        readState.markUnread(id)
                    } else {
                        MainActor.assumeIsolated { resources.attention.notificationWatcher.acknowledge(sessionID: id) }
                        readState.markRead(id, savedTurns: savedTurns, liveHost: liveHost, rowTurns: mark.turns)
                        for workspace in presentations {
                            workspace.sidebarList.pruneExpandedActiveForkParents()
                        }
                    }
                }
            }
        }
    }

    /// Reconcile per-row running/waiting entry timestamps so the conveyor-belt sections
    /// preserve start order across host heartbeats and history reloads.
    private func syncActivityTracker() {
        var entries: [(key: String, activity: SessionPane.Activity, fallbackDate: Date?)] = []
        entries.reserveCapacity(panes.count + dormant.count + detachedHostStatuses.count)
        let facts = rowFacts
        for pane in panes {
            let row = SidebarRow.pane(pane)
            entries.append((row.key, facts.activity(for: row), nil))
        }
        for info in dormant {
            let row = SidebarRow.dormant(info)
            entries.append((row.key, facts.activity(for: row), nil))
        }
        for (id, host) in detachedHostStatuses {
            let saved = resources.sessionHistory.historyByID[id]
            let res = SidebarStatus.resolve(
                host: host,
                info: saved,
                isLockHeld: resources.sessionHistory.lockedRunningIDs.contains(id),
                acknowledgedToken: resources.readState.acknowledgedFailures[id])
            let fallback = host.updated > 0 ? Date(timeIntervalSince1970: host.updated) : nil
            entries.append((Unread.key(sessionID: id, paneID: nil), res.activity, fallback))
        }
        for id in resources.sessionHistory.lockedRunningIDs where !openSessionIDs.contains(id) && detachedHostStatuses[id] == nil {
            entries.append((Unread.key(sessionID: id, paneID: nil), .running, nil))
        }
        resources.sessionHistory.activityTracker.sync(activities: entries)
        for workspace in presentations {
            workspace.sidebarList.captureSelectedPosition()
            workspace.sidebarList.pruneExpandedActiveForkParents()
        }
        syncKeepAwake()
    }

    /// True when any pane, Conductor, detached host, or CLI session currently has active work.
    var hasActiveRunningSession: Bool {
        if resources.conductorPane?.activity == .running { return true }
        let facts = rowFacts
        if panes.contains(where: { facts.activity(for: .pane($0)) == .running }) { return true }
        if dormant.contains(where: { facts.activity(for: .dormant($0)) == .running }) { return true }
        if detachedHostStatuses.values.contains(where: { $0.isWorking && !$0.waitingForUser }) { return true }
        if !resources.sessionHistory.lockedRunningIDs.isEmpty { return true }
        return false
    }

    func syncKeepAwake() {
        let working = hasActiveRunningSession
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                KeepAwake.shared.setWorkspaceWorking(working)
            }
        } else {
            DispatchQueue.main.async {
                KeepAwake.shared.setWorkspaceWorking(working)
            }
        }
    }

    /// Whether the ⌘⇧N floating Command Center overlay is open (used when a session pane is active).
    @Published var showingDirectoryPicker = false
    /// Incremented to focus the inline project launcher when no session pane is open.
    @Published var launcherFocusTrigger = 0

    /// Saved sidebar width in points (clamped at layout time to the current window width).
    var sidebarWidth: CGFloat {
        get { sidebar.width }
        set { if sidebar.width != newValue { sidebar.width = newValue } }
    }

    /// The auto-hiding sidebar's state and hover timers, observed on its own (`SidebarAutoHide`).
    let sidebar = SidebarAutoHide()
    /// This window's session list: its grouping, filters, folds and rows.
    let sidebarList: SidebarStore
    private var sidebarListSubscriptions: Set<AnyCancellable> = []

    func toggleStar(_ sessionID: String) {
        setStarred(!resources.sessionHistory.isStarred(sessionID), sessionID: sessionID)
    }

    func setStarred(_ starred: Bool, sessionID: String) {
        guard !sessionID.isEmpty else { return }
        // The row moves between ForEach blocks, so SwiftUI may never send it hover(false).
        peek.clearHover(sessionID: sessionID)
        if selectedPane?.sessionID == sessionID { sidebarList.releasePosition() }
        resources.sessionHistory.setStarred(starred, sessionID: sessionID)
    }

    /// Dismiss what a session asked for with `notify_user`, from its sidebar icon.
    func dismissAttention(row: SidebarRow) {
        guard let id = row.sessionID, !id.isEmpty else { return }
        peek.clearHover(sessionID: id)
        sidebarList.releasePosition(of: row.key)
        MainActor.assumeIsolated { resources.attention.dismiss(id) }
    }

    /// Dismiss a sidebar row's work warning until a new turn or a different problem.
    func dismissWarning(row: SidebarRow) {
        guard let id = row.sessionID, let work = reviewItems[id]?.snapshot else { return }
        peek.clearHover(sessionID: id)
        sidebarList.releasePosition(of: row.key)
        resources.readState.dismissWarning(id, token: work.warningToken)
        sidebarList.objectWillChange.send()
    }

    /// Mark a session done, which also answers its unread reply, failure or question, or put it back in To Do.
    func setDone(_ done: Bool, row: SidebarRow) {
        guard let id = row.sessionID, !id.isEmpty else { return }
        settle(done, row: row, id: id)
        resources.sessionHistory.setDone(
            done, sessionID: id, needsAction: reviewItems[id]?.snapshot.status.needsAction == true)
    }

    /// What marking a session done or reopening it does besides the mark itself.
    func settle(_ done: Bool, row: SidebarRow, id: String) {
        // Decided by hand, so leaving it must not decide again.
        for pane in panes where pane.sessionID == id { pane.readThisVisit = false }
        // The row moves between sections, so SwiftUI may never send it hover(false).
        peek.clearHover(sessionID: id)
        if done {
            if isUnread(row) { setUnread(false, row: row) }
            let resolution = statusResolution(for: row)
            if resolution.hasUnderlyingFailure, !resolution.isFailureAcknowledged {
                setErrorAcknowledged(true, row: row)
            }
            dismissAttention(row: row)
            if let work = reviewItems[id]?.snapshot, work.status.needsAction {
                resources.readState.dismissWarning(id, token: work.warningToken)
            }
        } else {
            resources.readState.restoreWarning(id)
        }
    }

    func effectiveSidebarWidth(in totalWidth: CGFloat) -> CGFloat {
        SidebarLayout.clampedWidth(sidebarWidth, totalWidth: totalWidth)
    }

    func resetSidebarWidth() {
        sidebarWidth = SidebarLayout.defaultWidth
    }

    /// Canonical project path for an open pane (uses `session.json`'s `project` once loaded).
    func projectPath(for pane: SessionPane) -> String {
        resources.sessionHistory.projectPath(for: pane)
    }

    /// The current project first, then known projects in this Space. The
    /// launcher still accepts any typed, dropped or browsed directory.
    var pickerCandidates: [DirectoryCandidate] {
        let currentProject = selectedPane.map { projectPath(for: $0) }
        let pinnedSet = Set(resources.sessionHistory.pinnedFolders).subtracting(resources.sessionHistory.hiddenFolders)
        let groups = sidebarList.projectGroups
        var seen: Set<String> = []
        var result: [DirectoryCandidate] = []
        // Saved sessions per project from the full index (the sidebar shows a slice).
        let openIDs = openSessionIDs
        var recentCounts: [String: Int] = [:]
        var recentOrder: [String] = []
        for info in resources.sessionHistory.allHistory where !openIDs.contains(info.id) && detachedHostStatuses[info.id] == nil {
            let path = info.normalizedProjectPath
            if recentCounts[path] == nil { recentOrder.append(path) }
            recentCounts[path, default: 0] += 1
        }

        func append(_ group: ProjectGroup, isCurrent: Bool) {
            guard seen.insert(group.path).inserted else { return }
            result.append(DirectoryCandidate(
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
        let profileNames = ProjectGroup.currentProfileNames()
        for path in recentOrder where seen.insert(path).inserted && includesProject(path) {
            result.append(DirectoryCandidate(
                path: path,
                name: ProjectGroup.displayName(forPath: path, profileName: { profileNames[$0] }),
                abbreviatedPath: Paths.abbreviate(path),
                openCount: 0,
                recentCount: recentCounts[path] ?? 0,
                isCurrent: currentProject == path,
                isPinned: false,
                isRawPath: false))
        }
        let home = Paths.normalize(NSHomeDirectory())
        if seen.insert(home).inserted, includesProject(home) {
            result.append(DirectoryCandidate(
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

    func info(for pane: SessionPane) -> SessionInfo? {
        resources.sessionHistory.info(for: pane)
    }

    /// Only the project launcher retargets a prompt. Sidebar + and ⌘N still open the
    /// destination's own draft, and a follow-up belongs to its existing conversation.
    var pickerDraft: ComposerSession? {
        guard showingDirectoryPicker, let pane = selectedPane, pane.isBlank,
              case let composer = pane.composer, !composer.isConductor,
              pane.hasDraft || composer.worktreeChoice != .automatic else { return nil }
        return composer
    }

    private func reportUnavailableProject(_ path: String) {
        let alert = NSAlert()
        alert.messageText = "Project folder unavailable"
        alert.informativeText = path
        if let window = alertWindow { alert.beginSheetModal(for: window) } else { alert.runModalOnUserScreen() }
    }

    /// ⌘N: new session in the current session's project, or open the picker if none is open.
    @discardableResult
    func newSession(directory: String? = nil, reuseDraft: Bool = true, fromPicker: Bool = false) -> SessionPane? {
        let dir: String
        if let directory {
            dir = Paths.normalize(directory)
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
        sidebarList.includeInProjectFilter(dir)
        return resources.sessionHistory.withDeferredFolderOrderSync {
            resources.sessionHistory.hiddenFolders.remove(dir)
            sidebarList.collapsedFolders.remove(dir)
            let source = fromPicker ? pickerDraft : nil
            if source != nil, let current = selectedPane, projectPath(for: current) == dir {
                showingDirectoryPicker = false
                select(current)
                return current
            }
            // Never overwrite another project's waiting draft.
            let candidates = panes.map {
                BlankPane.Candidate(directory: $0.directory, isBlank: $0.isBlank, hasDraft: $0.hasDraft)
            }
            let pane: SessionPane
            if let index = BlankPane.reusableIndex(
                in: candidates, directory: dir, allowDraft: reuseDraft && source == nil
            ) {
                pane = panes[index]
                source?.moveDraft(to: pane.composer)
            } else {
                guard let created = makePane(
                    directory: dir, projectPath: dir, sessionID: nil,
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

    /// Start an agent on `prompt` without showing it: the user's selection, Space and
    /// focus stay as they are. Nil when the folder is missing.
    func startSession(directory: String, prompt: String) -> SessionPane? {
        let dir = Paths.normalize(directory)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDirectory), isDirectory.boolValue,
              let pane = makePane(directory: dir, projectPath: dir, sessionID: nil, allowHomeFallback: false)
        else { return nil }
        resources.sessionHistory.hiddenFolders.remove(dir)
        adopt(pane)
        panes.insert(pane, at: 0)
        syncWatchedTaskProjects()
        saveOpen()
        _ = pane.composer.submitPrompt(prompt)
        return pane
    }

    /// Ask the models `draft` names the same `prompt`: a read-only session each, side by
    /// side, in place of the draft. False leaves the draft as it was.
    @MainActor func startComparison(from draft: SessionPane, prompt: String) -> Bool {
        let source = draft.composer
        let models = ModelComparison.models(lead: source.state.model, added: source.comparedModels)
        guard source.state.team == nil, ModelComparison.canCompare(source.state.model), models.count > 1 else {
            source.showToast("Comparing needs two different models that can run read-only.")
            return false
        }
        let id = UUID().uuidString.lowercased()
        let members = models.compactMap { model in
            makePane(
                directory: draft.directory, projectPath: projectPath(for: draft), sessionID: nil,
                allowHomeFallback: false, model: model, comparisonID: id)
        }
        guard members.count == models.count, let first = members.first else {
            members.forEach { $0.composer.stop() }
            return false
        }
        if source.state.effort != first.composer.state.effort { first.composer.setEffort(source.state.effort) }
        members.reversed().forEach { member in
            adopt(member)
            panes.insert(member, at: 0)
        }
        var split = SessionSplit()
        split.select(first.id)
        members.dropFirst().forEach { split.open($0.id) }
        // First, so nothing else is selected (or recorded for Back) as the draft goes.
        select(first)
        replaceSplit(with: split)
        syncWatchedTaskProjects()
        saveOpen()
        members.forEach { $0.composer.submitPrompt(prompt) }
        source.comparedModels = []
        // Its composer is still handling this send.
        DispatchQueue.main.async { [weak self, weak draft] in
            guard let self, let draft, draft.isBlank, !draft.hasDraft else { return }
            self.close(draft)
        }
        return true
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

    func peekTarget(for info: SessionInfo) -> PeekTarget {
        PeekTarget(
            sessionID: info.id,
            // As its sidebar row is titled: a host still holding the session may have a newer name.
            title: SidebarRowFacts.displayTitle(paneTitle: hostStatus(forSession: info.id)?.title ?? "", savedLabel: info.label),
            subtitle: info.worktreeName ?? TimeFormat.relative(info.updatedDate),
            directory: info.workspace,
            turnsHint: info.turns,
            updatedDate: info.updatedDate,
            isOpen: false,
            paneID: nil,
            info: info)
    }

    func peekTarget(for hosted: HostedSession) -> PeekTarget {
        PeekTarget(
            sessionID: hosted.id,
            title: hosted.title,
            subtitle: hosted.info.worktreeName ?? TimeFormat.relative(hosted.updatedDate),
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
    func displayTitle(for pane: SessionPane) -> String {
        SidebarRowFacts.displayTitle(paneTitle: pane.title, savedLabel: pane.savedLabel(saved: info(for: pane)))
    }

    func projectName(for pane: SessionPane) -> String {
        let path = projectPath(for: pane)
        let profileNames = ProjectGroup.currentProfileNames()
        return ProjectGroup.displayName(forPath: path, profileName: { profileNames[$0] })
    }

    func peekTarget(for pane: SessionPane) -> PeekTarget {
        let saved = info(for: pane)
        if let saved, otherOwner(of: pane) != nil { return peekTarget(for: saved) }
        let title = SidebarRowFacts.displayTitle(paneTitle: pane.title, savedLabel: pane.savedLabel(saved: saved))
        let responseDate = pane.lastResponseDate(saved: saved)
        return PeekTarget(
            sessionID: pane.sessionID,
            title: title,
            subtitle: SidebarRowList.sessionSubtitle(worktreeName: saved?.worktreeName ?? pane.worktreeName, updatedDate: responseDate),
            directory: pane.directory,
            turnsHint: saved?.turns,
            updatedDate: responseDate,
            isOpen: true,
            paneID: pane.id,
            info: saved)
    }

    @MainActor
    func openPeekTarget(_ target: PeekTarget) {
        if let match = target.searchMatch, let sessionID = target.sessionID {
            return openSearchResult(sessionID: sessionID, match: match)
        }
        if sessionSearch.isActive { endSessionSearch(openedID: target.sessionID) }
        if let paneID = target.paneID, let pane = panes.first(where: { $0.id == paneID }) {
            select(pane)
        } else if let info = target.info ?? target.sessionID.flatMap({ resources.sessionHistory.historyByID[$0] }) {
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
        } else if sessionSearch.isActive && !focusIsTextInput {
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
        sessionSearch.isActive && (sessionSearch.fieldFocused || !focusIsTextInput)
    }

    /// Whether the keyboard is in a terminal or an editable text view (composer,
    /// address bar...), which use Escape themselves.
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
            || (sessionSearch.isActive && sessionSearch.fieldFocused)
            || PCode.keyboardPicker(in: window) != nil
            || PCode.keyboardOverlay(in: window) != nil
    }

    /// ⌘O: the selected session's directory in the external editor (Finder when the
    /// editor can't open folders). A focused diff keeps its own ⌘O, the file at the
    /// focused line, since this shortcut can reach the window before that view does.
    @MainActor
    func openSelectedInEditor() {
        if let diff = window?.firstResponder as? DiffDocumentView,
           diff.onOpenFocusedInEditor?() == true {
            return
        }
        guard !showingDirectoryPicker, !showingQuickAddTask,
              let pane = selectedPane,
              ExternalEditor.openDirectory(path: pane.directory)
        else {
            NSSound.beep()
            return
        }
    }

    @discardableResult
    func addFolder(_ path: String) -> Bool {
        // A newly added folder may sit behind a symlink created since we last looked.
        PathMemos.invalidateAll()
        let normalized = Paths.normalize(path)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: normalized, isDirectory: &isDir), isDir.boolValue else { return false }
        sidebarList.includeInProjectFilter(normalized)
        resources.sessionHistory.withDeferredFolderOrderSync {
            if !includesProject(normalized) { addProject(normalized, toSpace: activeSpaceID) }
            resources.sessionHistory.hiddenFolders.remove(normalized)
            sidebarList.collapsedFolders.remove(normalized)
            if !resources.sessionHistory.pinnedFolders.contains(normalized) {
                resources.sessionHistory.pinnedFolders.append(normalized)
            }
        }
        syncWatchedTaskProjects()
        return true
    }

    /// Hide a folder from the sidebar. Its dormant rows close first (they drop to
    /// recents, which a hidden folder doesn't list), so nothing idle keeps it showing.
    func removeFolder(_ path: String) {
        peek.clearHoverAndUnpinned()
        let normalized = Paths.normalize(path)
        // Or the filter would come back on its own with the folder's next session.
        sidebarList.setProjectFilter(sidebarList.projectFilter.subtracting([normalized]))
        // Matched as `ProjectGroupBuilder` lists them.
        closeDormant(ids: Set(dormant.filter { $0.normalizedProjectPath == normalized }.map(\.id)))
        resources.sessionHistory.withDeferredFolderOrderSync {
            resources.sessionHistory.pinnedFolders.removeAll { $0 == normalized }
            resources.sessionHistory.hiddenFolders.insert(normalized)
            resources.sessionHistory.resetRecentLimit(normalized)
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
    func open(_ info: SessionInfo, select shouldSelect: Bool = true) -> SessionPane? {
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
        var promoted: PeekPromotion?
        if shouldSelect {
            promoted = peek.promoteToActive(paneID: nil, sessionID: info.id)
            showingDirectoryPicker = false
        }
        guard PCode.valid(info.id, length: 1...64) else { return nil }
        let project = info.normalizedProjectPath
        var createdPane: SessionPane?
        resources.sessionHistory.withDeferredFolderOrderSync {
            // Startup reconnects sessions for every Space through the service
            // owner. Only an interactive open should expand its sidebar.
            if shouldSelect {
                resources.sessionHistory.hiddenFolders.remove(project)
                sidebarList.collapsedFolders.remove(project)
            }
            guard let pane = makePane(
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
            saveOpen()
            if shouldSelect {
                if let promoted {
                    peekPromotion = PeekPromotion(
                        token: promoted.token,
                        paneID: pane.id,
                        sessionID: info.id,
                        wasLiveCard: promoted.wasLiveCard,
                        placement: promoted.placement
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
    ) -> SessionPane? {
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
        let normalizedDir = Paths.normalize(directory)
        let resolvedProjectRaw: String
        if let projectPath, !projectPath.isEmpty {
            resolvedProjectRaw = projectPath
        } else {
            resolvedProjectRaw = TaskStore.resolveMainCheckout(for: normalizedDir)
        }
        let normalizedProject = Paths.normalize(resolvedProjectRaw)
        let cleanTaskID = taskID.flatMap { $0.isEmpty ? nil : $0 }
        var createdPane: SessionPane?
        resources.sessionHistory.withDeferredFolderOrderSync {
            resources.sessionHistory.hiddenFolders.remove(normalizedProject)
            sidebarList.collapsedFolders.remove(normalizedProject)
            showingDirectoryPicker = false
            guard let pane = makePane(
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
            saveOpen()
            if shouldSelect {
                select(pane)
            }
            syncWatchedTaskProjects()
            if cleanTaskID != nil {
                resources.taskBoard.reloadTasks(projectPath: normalizedProject)
            }
        }
        return createdPane
    }

    /// Use the same background wake as Peek without selecting the session or stealing
    /// the current pane's focus. A later click supersedes an outstanding host release.
    @MainActor
    func openAlongside(_ row: SidebarRow) {
        guard selectedPane != nil else { choose(row); return }
        openAlongside(peekTarget(for: row))
    }

    func peekTarget(for row: SidebarRow) -> PeekTarget {
        switch row {
        case .pane(let pane): peekTarget(for: pane)
        case .recent(let info), .dormant(let info): peekTarget(for: info)
        case .hosted(let hosted): peekTarget(for: hosted)
        }
    }

    @MainActor
    func openAlongside(_ target: PeekTarget) { openAlongside([target]) }

    /// Several at once: each keeps its place while another's old host is still exiting.
    @MainActor
    func openAlongside(_ targets: [PeekTarget]) {
        pendingSplit = []
        targets.forEach(openOneAlongside)
    }

    @MainActor
    private func openOneAlongside(_ target: PeekTarget) {
        let project = target.paneID.flatMap { id in panes.first { $0.id == id } }.map { projectPath(for: $0) }
            ?? target.info?.normalizedProjectPath
        // A session from another Space can't join this one's split; opening it goes there.
        guard selectedPane != nil, project.map(includesProject) != false else { return openPeekTarget(target) }
        navigator.supersede()
        if sessionSearch.isActive { endSessionSearch(openedID: target.sessionID, keepingFocus: true) }
        peek.dismiss(restoreFocus: false)
        spaceLayout.activate(.sessions)
        if let sessionID = target.sessionID { pendingSplit.insert(sessionID) }
        let add: @MainActor (SessionPane) -> Void = { [weak self] pane in
            guard let self else { return }
            self.addSessionColumn(pane)
            if let match = target.searchMatch, self.sessionSplit.contains(pane.id) {
                self.revealSearchMatch(match, in: pane, alongside: true)
            }
        }
        if let paneID = target.paneID, let pane = panes.first(where: { $0.id == paneID }) {
            add(pane)
        } else {
            openForPeek(target, forSplit: true) { pane in
                MainActor.assumeIsolated { add(pane) }
            }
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
        pendingSplit = []
        pendingWakes.removeAll()
    }

    private func afterWake(_ id: String, perform: @escaping @MainActor (Workspace) -> Void) {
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
        _ target: PeekTarget,
        forSplit: Bool = false,
        onReady: @escaping (SessionPane) -> Void
    ) {
        let freshInfo = target.sessionID.flatMap { resources.sessionHistory.historyByID[$0] } ?? target.info
        guard let info = freshInfo else { return }
        if let pid = resources.releasing[info.id], kill(pid, 0) == 0 {
            guard pendingWakes[info.id] == nil else { return }
            if !forSplit { peek.engage() }
            let sessionID = info.id
            afterWake(sessionID) { workspace in
                // A click on the row while this waited (`choose`) is answered here:
                // `wake` left the session to this open.
                let key = Unread.key(sessionID: sessionID, paneID: nil)
                let clicked = workspace.pendingSelection.rowKey == key
                defer { workspace.pendingSelection.settle(key) }
                let wanted = forSplit ? workspace.pendingSplit.contains(sessionID) : workspace.peek.target?.sessionID == sessionID
                guard clicked || wanted else { return }
                let latest = workspace.resources.sessionHistory.historyByID[sessionID] ?? info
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
    func wakePeekTarget(_ target: PeekTarget, action: PeekWakeAction) {
        openForPeek(target) { [weak self] pane in
            guard let self else { return }
            MainActor.assumeIsolated { _ = self.presentWokenPeek(pane) }
            let composer = pane.composer
            switch action {
            case .focusEditor:
                DispatchQueue.main.async { composer.focus() }
            case .openModelPicker:
                composer.pendingPopover = .model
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

    /// A session already in a column cannot also mount inside Peek. Use it in place.
    @MainActor
    func presentWokenPeek(_ pane: SessionPane) -> Workspace {
        // The saved transcript may have been opened from another Space, or
        // another window may have claimed the session while its host released.
        let owner = otherOwner(of: pane)
        if owner != nil || !includesProject(projectPath(for: pane)) {
            endSessionSearch(openedID: pane.sessionID)
            peek.dismiss(restoreFocus: false)
            let target = owner ?? revealProject(projectPath(for: pane))
            if owner != nil { WorkspaceController.focus(target) }
            if !target.hasSessionPlace(pane.id) {
                target.select(pane)
            } else if target.spaceLayout.focused != .sessions || !target.isShowingColumn(pane.id) {
                target.select(pane)
            }
            return target
        }
        guard hasSessionPlace(pane.id) else {
            peek.promoteToLive(peekTarget(for: pane))
            return self
        }
        endSessionSearch(openedID: pane.sessionID)
        peek.dismiss(restoreFocus: false)
        if spaceLayout.focused != .sessions || !isShowingColumn(pane.id) {
            select(pane)
        }
        return self
    }

    private var composerShortcutPeek: PeekTarget? {
        peek.composerShortcutTarget(activeOwnsFocus: selectedPane?.ownsFocus(window?.firstResponder) == true)
    }

    /// Route ⌘L to Conductor when it is focused (or in narrow overlay mode), to the
    /// currently peeked session when Peek is showing, else to the active pane's composer.
    func openModelPickerForActiveOrPeek() {
        guard !showingDirectoryPicker else { return }
        if (isConductorSplitOverlay || isConductorFocused), let composer = conductorPane?.composer {
            composer.openModelPicker()
            return
        }
        if let target = composerShortcutPeek, target.taskTarget == nil {
            if target.isOpen, let paneID = target.paneID,
               let composer = panes.first(where: { $0.id == paneID })?.composer {
                peek.engage()
                composer.openModelPicker()
            } else if !target.isOpen {
                wakePeekTarget(target, action: .openModelPicker)
            }
            return
        }
        selectedPane?.composer.openModelPicker()
    }

    /// Route ⌘⌥N / ⌘⌥P to Conductor when it is focused (or in narrow overlay mode), to the
    /// currently peeked session when Peek is showing, else to the active pane.
    func adjustEffortForActiveOrPeek(_ direction: Int) {
        guard !showingDirectoryPicker else { return }
        if (isConductorSplitOverlay || isConductorFocused), let composer = conductorPane?.composer {
            composer.adjustEffort(direction)
            return
        }
        if let target = composerShortcutPeek, target.taskTarget == nil {
            if target.isOpen, let paneID = target.paneID,
               let composer = panes.first(where: { $0.id == paneID })?.composer {
                peek.engage()
                composer.adjustEffort(direction)
            } else if !target.isOpen {
                openForPeek(target) { [weak self] pane in
                    guard let self else { return }
                    let host = MainActor.assumeIsolated { self.presentWokenPeek(pane) }
                    pane.composer.adjustEffort(direction)
                    // A mounted editor replaces search and its focused field. A
                    // newly live preview leaves search open for keyboard navigation.
                    if !host.peek.isShowing { DispatchQueue.main.async { pane.focusInput() } }
                }
            }
            return
        }
        selectedPane?.composer.adjustEffort(direction)
    }

    /// Route ⇧⌘K to Conductor when it is focused (or in narrow overlay mode), to the
    /// currently peeked live session when Peek is showing, else to the active pane's composer.
    func togglePlanForActiveOrPeek() {
        onActiveOrPeekComposer(inPeekIf: { !$0.state.plan.isEmpty }) { $0.togglePlan() }
    }

    /// Route ⌃⌘T the same way.
    func toggleThinkingForActiveOrPeek() {
        onActiveOrPeekComposer { $0.toggleThinking() }
    }

    private func onActiveOrPeekComposer(
        inPeekIf applies: (ComposerSession) -> Bool = { _ in true }, _ act: (ComposerSession) -> Void
    ) {
        guard !showingDirectoryPicker else { return }
        if (isConductorSplitOverlay || isConductorFocused), let composer = conductorPane?.composer {
            return act(composer)
        }
        if let target = composerShortcutPeek, target.taskTarget == nil {
            if target.isOpen, let paneID = target.paneID,
               let composer = panes.first(where: { $0.id == paneID })?.composer, applies(composer) {
                peek.engage()
                act(composer)
            }
            return
        }
        if let composer = selectedPane?.composer { act(composer) }
    }

    // MARK: Session Forking

    /// Build a fork target for a saved session info (dormant, hosted, or recent).
    func forkTarget(for info: SessionInfo) -> ForkTarget {
        let host = hostStatus(forSession: info.id)
        let title = SidebarRowFacts.displayTitle(paneTitle: host?.title ?? "", savedLabel: info.label)
        let directory = ForkWorkspaceProbe.resolveExistingDirectory(
            info.workspace,
            fallback: info.normalizedProjectPath
        )
        return ForkTarget(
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
        forPeek target: PeekTarget,
        turnID: String,
        turnNumber: Int?,
        promptExcerpt: String
    ) {
        guard let info = target.info ?? target.sessionID.flatMap({ resources.sessionHistory.historyByID[$0] }) else {
            NSSound.beep()
            return
        }
        let base = forkTarget(for: info)
        presentForkSheet(ForkTarget(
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
        for pane: SessionPane,
        turnID: String? = nil,
        turnNumber: Int? = nil,
        turnPromptExcerpt: String? = nil
    ) -> ForkTarget? {
        guard let sessionID = pane.sessionID, !sessionID.isEmpty else { return nil }
        let project = projectPath(for: pane)
        let liveWorkspace = info(for: pane)?.workspace ?? pane.directory
        let directory = ForkWorkspaceProbe.resolveExistingDirectory(
            liveWorkspace,
            fallback: ForkWorkspaceProbe.resolveExistingDirectory(pane.directory, fallback: project)
        )
        return ForkTarget(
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
    func presentForkSheet(_ target: ForkTarget) {
        peek.dismiss(restoreFocus: false)
        showingDirectoryPicker = false
        ForkSheetPresenter.present(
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
        guard !showingDirectoryPicker, let pane = selectedPane else { return }
        guard let target = forkTarget(for: pane) else {
            pane.composer.showToast("Nothing to fork yet: send a message first.")
            return
        }
        presentForkSheet(target)
    }

    /// Spawn a new forked session pane from `request`. Returns the created pane, if any.
    @discardableResult
    func forkSession(_ request: ForkRequest) -> SessionPane? {
        let target = request.target
        guard PCode.valid(target.sourceSessionID, length: 1...64) else { return nil }
        if request.switchToFork {
            peek.dismiss(restoreFocus: false)
            showingDirectoryPicker = false
        }
        let project = Paths.normalize(target.projectPath)
        var createdPane: SessionPane?
        resources.sessionHistory.withDeferredFolderOrderSync {
            resources.sessionHistory.hiddenFolders.remove(project)
            sidebarList.collapsedFolders.remove(project)
            sidebarList.collapsedForkParents.remove(target.sourceSessionID)
            sidebarList.revealFork(sessionID: target.sourceSessionID)

            let prompt = request.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            let spawnOptions = ForkSpawnOptions(
                sourceSessionID: target.sourceSessionID,
                turnID: target.turnID,
                worktree: true,
                keepsRunningTurn: !prompt.isEmpty
            )
            if !request.switchToFork && prompt.isEmpty && sidebarList.sortMode == .byStatus {
                sidebarList.revealActiveFork(sessionID: target.sourceSessionID)
            }
            guard let pane = makePane(
                directory: target.directory,
                projectPath: project,
                sessionID: nil,
                fork: spawnOptions
            ) else { return }
            pane.openedLabel = target.sourceTitle
            adopt(pane)
            panes.append(pane)
            saveOpen()

            if !prompt.isEmpty {
                _ = pane.composer.submit(prompt)
            }
            if request.switchToFork {
                select(pane)
            } else if BackgroundFork.follows(prompt), !prompt.isEmpty,
                      let composer = forkOrigin(sessionID: target.sourceSessionID)?.composer {
                followFork(pane, from: composer)
            } else {
                forkOrigin(sessionID: target.sourceSessionID)?.composer.showToast("Forked in the background.", action: .init(title: "Open Fork") { [weak self, weak pane] in
                    guard let self, let pane, self.panes.contains(where: { $0 === pane }) else { return NSSound.beep() }
                    self.select(pane)
                })
            }
            createdPane = pane
        }
        return createdPane
    }

    // MARK: Tasks & Board

    var effectiveBoardProjectPath: String {
        if let explicit = boardProjectPath, !explicit.isEmpty, includesProject(explicit) {
            return Paths.normalize(explicit)
        }
        if let pane = selectedPane {
            return projectPath(for: pane)
        }
        if let first = sidebarList.projectGroups.first {
            return first.path
        }
        return ""
    }

    func syncWatchedTaskProjects() {
        let projects = sidebarList.allProjectGroups.map(\.path)
        let explicit = presentations.compactMap(\.boardProjectPath).filter { !$0.isEmpty }
        resources.taskBoard.watch(projects: projects, boards: explicit)
    }

    /// Tasks with a session pane open in `projectPath`, even before the host binds the session.
    /// Terminal panes have no composer, so `launchedTaskID` covers them.
    func startingTaskIDs(in projectPath: String) -> Set<String> {
        let normalized = Paths.normalize(projectPath)
        var ids = Set<String>()
        for pane in panes where self.projectPath(for: pane) == normalized {
            if let id = pane.launchedTaskID { ids.insert(id) }
            if let id = pane.composer.pendingTaskID { ids.insert(id) }
        }
        return ids
    }

    // MARK: Scheduled prompts

    func isScheduleGroupCollapsed(_ projectPath: String) -> Bool {
        collapsedScheduleFolders.contains(Paths.normalize(projectPath))
    }

    func toggleScheduleGroupCollapsed(_ projectPath: String) {
        let normalized = Paths.normalize(projectPath)
        if collapsedScheduleFolders.remove(normalized) == nil {
            collapsedScheduleFolders.insert(normalized)
        }
    }

    /// Open the sheet for a new schedule in `projectPath`; `session` makes it one that
    /// sends its prompt to that existing session.
    func presentNewSchedule(projectPath: String, session: (id: String, title: String)? = nil) {
        let normalized = Paths.normalize(projectPath)
        guard !normalized.isEmpty else { return }
        peek.dismiss(restoreFocus: false)
        editingSchedule = ScheduleEditTarget(
            projectPath: normalized, schedule: nil,
            sessionID: session?.id ?? "", sessionTitle: session?.title ?? "")
    }

    func presentSchedule(_ schedule: Schedule, projectPath: String) {
        peek.dismiss(restoreFocus: false)
        if schedule.isWorkWake {
            // Both sidebar and transcript arrive here. Unlike openSessionByID, never match a prefix.
            let id = schedule.sessionID
            if !id.isEmpty, let pane = panes.first(where: { $0.sessionID == id }) {
                select(pane)
            } else if let info = savedSession(id) {
                open(info)
            } else {
                selectedPane?.composer.showToast("Check-in session not found.")
            }
            return
        }
        let title = schedule.sessionID.isEmpty ? "" : (savedSession(schedule.sessionID)?.label ?? "")
        editingSchedule = ScheduleEditTarget(
            projectPath: Paths.normalize(projectPath), schedule: schedule,
            sessionID: schedule.sessionID, sessionTitle: title)
    }

    /// "Schedule a Prompt…" on a session row.
    func presentNewSchedule(forSession row: SidebarRow) {
        guard let id = row.sessionID else { return }
        let project: String
        switch row {
        case .pane(let pane): project = projectPath(for: pane)
        case .dormant(let info), .recent(let info): project = info.normalizedProjectPath
        case .hosted(let hosted): project = hosted.info.normalizedProjectPath
        }
        presentNewSchedule(projectPath: project, session: (id, rowFacts.displayTitle(for: row)))
    }

    /// A saved (not archived) session by ID.
    func savedSession(_ sessionID: String) -> SessionInfo? {
        sessionID.isEmpty ? nil : resources.sessionHistory.historyByID[sessionID]
    }

    /// A one-word schedule command from a row's menu: `pause`, `resume`, `delete`, or `run` (now).
    func scheduleAction(_ verb: String, schedule: Schedule, projectPath: String) {
        let project = Paths.normalize(projectPath)
        var arguments = ["schedules", verb, schedule.id]
        if verb == "run" { arguments.append("--detach") }
        resources.taskBoard.runScheduleCommand(arguments + ["-C", project], projectPath: project) { [weak self] status, output in
            guard status != 0, let self else { return }
            let alert = NSAlert()
            alert.messageText = "Could not \(verb) “\(schedule.title)”"
            alert.informativeText = ScheduleStore.failureReason(output)
            if let window = self.alertWindow { alert.beginSheetModal(for: window) } else { alert.runModalOnUserScreen() }
        }
    }

    func confirmDeleteSchedule(_ schedule: Schedule, projectPath: String) {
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
            finish(alert.runModalOnUserScreen())
        }
    }

    /// Whether a schedule's older run may be archived: only one that is closed and settled, never
    /// one that is open, hosted, working, unread, failed, flagged for attention, or pinned.
    private func isSettledScheduleRun(_ id: String) -> Bool {
        guard let info = resources.sessionHistory.historyByID[id], !info.isArchived else { return false }
        if panes.contains(where: { $0.sessionID == id }) || dormant.contains(where: { $0.id == id }) { return false }
        if allHostStatuses[id] != nil || resources.sessionHistory.hostedAtLastLoad.contains(id) || resources.sessionHistory.lockedRunningIDs.contains(id) { return false }
        if resources.readState.unseenIDs.contains(id) || resources.attention.bySession[id] != nil || resources.sessionHistory.starredSessionIDs.contains(id) { return false }
        let status = statusResolution(for: .recent(info))
        return status.activity == .idle && !status.hasUnderlyingFailure
    }

    /// Sidebar Backlog sections start collapsed; only folders the user opened are tracked.
    func isBacklogCollapsed(_ projectPath: String) -> Bool {
        !expandedBacklogFolders.contains(Paths.normalize(projectPath))
    }

    func toggleBacklogCollapsed(_ projectPath: String) {
        let normalized = Paths.normalize(projectPath)
        if expandedBacklogFolders.remove(normalized) != nil {
            return
        }
        expandedBacklogFolders.insert(normalized)
    }

    func toggleBoard(for projectPath: String? = nil) {
        if showingBoard {
            if let projectPath, Paths.normalize(projectPath) != effectiveBoardProjectPath {
                openBoard(for: projectPath)
            } else {
                closeBoard()
            }
        } else {
            openBoard(for: projectPath ?? effectiveBoardProjectPath)
        }
    }

    func openBoard(for projectPath: String) {
        let normalized = Paths.normalize(projectPath)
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
            resources.taskBoard.reloadTasks(projectPath: normalized)
        }
        syncWatchedTaskProjects()
        spaceLayout.activate(.board)
    }

    func closeBoard() {
        if showingBoard && MainActor.assumeIsolated({ TaskBoardVisibility.shared.enabled }) {
            leaveNavigationLocation()
        }
        spaceLayout.remove(.board)
    }

    func openQuickAddTask(for projectPath: String? = nil) {
        let target = projectPath.map(Paths.normalize) ?? effectiveBoardProjectPath
        let resolved = target.isEmpty ? Paths.normalize(NSHomeDirectory()) : target
        quickAddProjectPath = resolved
        showingQuickAddTask = true
    }

    func setTaskDone(_ done: Bool, id: String, projectPath: String) {
        let normalized = Paths.normalize(projectPath)
        guard let saved = try? TaskStore.setDone(done, id: id, projectPath: normalized) else { return }
        var decisions = BoardDecision.load(normalized)
        forgetWork(saved.sessionID)
        decisions["task:\(id)"] = done || saved.sessionID.isEmpty ? nil : BoardDecision(sessionID: saved.sessionID, date: Date(), reason: "")
        saveBoardDecisions(decisions, project: normalized)
        if done {
            closeUnboundLaunchPanes(forTaskID: id, projectPath: normalized)
        }
        resources.taskBoard.reloadTasks(projectPath: normalized)
    }

    func deleteTask(id: String, projectPath: String) {
        let normalized = Paths.normalize(projectPath)
        TaskStore.delete(id: id, projectPath: normalized)
        closeUnboundLaunchPanes(forTaskID: id, projectPath: normalized)
        resources.taskBoard.reloadTasks(projectPath: normalized)
    }

    private func closeUnboundLaunchPanes(forTaskID id: String, projectPath normalized: String) {
        let matching = panes.filter { pane in
            self.projectPath(for: pane) == normalized
                && (pane.sessionID?.isEmpty ?? true)
                && (pane.launchedTaskID == id || pane.composer.pendingTaskID == id)
        }
        for pane in matching {
            close(pane, preserveLayout: true)
        }
    }

    func moveTask(id: String, projectPath: String, to column: TaskColumn) {
        let normalized = Paths.normalize(projectPath)
        let all = resources.taskBoard.tasks(for: normalized)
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
        _ task: BoardTask,
        projectPath: String,
        switchToSession: Bool = true,
        addingPrompt: String = ""
    ) -> SessionPane? {
        let normalized = Paths.normalize(projectPath)
        // Re-read from disk so we never double-start a card that was already claimed or started.
        var latest = TaskStore.get(id: task.id, projectPath: normalized) ?? task
        let blockers = TaskBoard.activeBlockers(for: latest, in: resources.taskBoard.taskPrerequisites(for: normalized))
        guard blockers.isEmpty else {
            selectedPane?.composer.showToast("Blocked by: \(blockers.map(\.title).joined(separator: ", "))")
            return nil
        }
        if panes.contains(where: { $0.launchedTaskID == latest.id || $0.composer.pendingTaskID == latest.id }) {
            selectedPane?.composer.showToast("Task \(latest.id) is already starting.")
            return nil
        }
        guard latest.sessionID.isEmpty, !latest.done else {
            if !latest.sessionID.isEmpty {
                _ = openSessionByID(latest.sessionID)
            }
            return nil
        }
        if TaskStore.isClaimed(id: latest.id, projectPath: normalized) {
            selectedPane?.composer.showToast("Task \(latest.id) is already being started by another process.")
            return nil
        }
        let addition = addingPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !addition.isEmpty {
            let body = latest.body.trimmingCharacters(in: .whitespacesAndNewlines)
            latest.body = body.isEmpty ? addition : "\(body)\n\n\(addition)"
            guard let saved = resources.taskBoard.saveTask(latest, projectPath: normalized) else {
                selectedPane?.composer.showToast("Could not save task \(latest.id).")
                return nil
            }
            latest = saved
        }
        resources.sessionHistory.hiddenFolders.remove(normalized)
        sidebarList.collapsedFolders.remove(normalized)
        showingDirectoryPicker = false

        guard let pane = makePane(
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
        withAnimation(SidebarMotion.taskLaunchAnimation) {
            panes.insert(pane, at: 0)
        }
        // Drop the shared id once the glide has landed. No redraw needed: the next render
        // (e.g. a section move) reads the cleared value.
        DispatchQueue.main.asyncAfter(deadline: .now() + Motion.scaled(0.5)) { [weak pane] in
            pane?.launchGlideTaskID = nil
        }
        saveOpen()
        if !latest.promptText.isEmpty {
            // Literal prompt submission: never treat leading `/` or `!` as a slash/shell command.
            _ = pane.composer.submitPrompt(latest.promptText)
        }
        if switchToSession {
            select(pane)
        }
        syncWatchedTaskProjects()
        return pane
    }

    func takeTask(_ task: BoardTask, in pane: SessionPane) {
        let project = projectPath(for: pane)
        let latest = TaskStore.get(id: task.id, projectPath: project) ?? task
        let blockers = TaskBoard.activeBlockers(for: latest, in: resources.taskBoard.taskPrerequisites(for: project))
        guard blockers.isEmpty else {
            pane.composer.showToast("Blocked by: \(blockers.map(\.title).joined(separator: ", "))")
            return
        }
        guard latest.sessionID.isEmpty, !latest.done else {
            pane.composer.showToast("Task \(latest.id) is already started or done.")
            return
        }
        if TaskStore.isClaimed(id: latest.id, projectPath: project) {
            pane.composer.showToast("Task \(latest.id) is already being started by another process.")
            return
        }
        let composer = pane.composer
        resources.taskBoard.takeTask(id: latest.id, project: project, paneID: pane.id, sessionID: pane.sessionID)
        select(pane)
        if !latest.promptText.isEmpty {
            _ = composer.submitPrompt(latest.promptText)
        }
    }

    @discardableResult
    func openSessionByID(_ sessionID: String) -> SessionPane? {
        let needle = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return nil }
        if let pane = panes.first(where: { $0.sessionID == needle || ($0.sessionID?.hasPrefix(needle) ?? false) }) {
            select(pane)
            return pane
        }
        if let info = resources.sessionHistory.historyByID[needle] ?? resources.sessionHistory.allHistory.first(where: { $0.id == needle || $0.id.hasPrefix(needle) }) {
            open(info, select: true)
            return panes.first(where: { $0.sessionID == info.id })
        }
        selectedPane?.composer.showToast("Session \(String(needle.prefix(8))) not found.")
        return nil
    }

    private func pane(forBoardCard card: BoardCard) -> SessionPane? {
        if let paneID = card.session?.paneID, let pane = panes.first(where: { $0.id == paneID }) {
            return pane
        }
        if let sid = card.sessionID, let pane = panes.first(where: { $0.sessionID == sid }) {
            return pane
        }
        return nil
    }

    @discardableResult
    func openBoardCard(_ card: BoardCard) -> SessionPane? {
        if let paneID = card.session?.paneID, let pane = panes.first(where: { $0.id == paneID }) {
            select(pane)
            return pane
        }
        if let sid = card.sessionID {
            return openSessionByID(sid)
        }
        return nil
    }

    func canRetryBoardCard(_ card: BoardCard) -> Bool {
        guard let pane = pane(forBoardCard: card) else { return false }
        return TaskBoard.canRetry(card, connection: pane.composer.connection)
    }

    func retryBoardCard(_ card: BoardCard) {
        guard canRetryBoardCard(card),
              let pane = pane(forBoardCard: card) else { return }
        pane.composer.triggerManualReopen()
    }

    func returnBoardCardToBacklog(_ card: BoardCard) {
        guard let task = card.task, task.sessionID.isEmpty,
              let paneID = card.session?.paneID,
              let pane = panes.first(where: { $0.id == paneID }),
              pane.sessionID?.isEmpty ?? true else { return }
        close(pane, preserveLayout: true)
    }

    /// Re-lock dependent tasks when a session starts another turn, even off the board.
    private func reopenBoardTasks(sessionID: String) {
        forgetWork(sessionID)
        for (project, tasks) in resources.taskBoard.tasksByProject {
            let linked = tasks.filter { $0.sessionID == sessionID && !$0.archived && $0.done }
            guard !linked.isEmpty else { continue }
            var decisions = BoardDecision.load(project)
            for task in linked {
                let key = "task:\(task.id)"
                guard let decision = decisions[key], decision.sessionID == sessionID, !decision.reason.isEmpty,
                      resources.taskBoard.updateBoardTask(task, done: false, project: project) else { continue }
                decisions.removeValue(forKey: key)
                saveBoardDecisions(decisions, project: project)
            }
        }
    }

    func saveBoardDecisions(_ decisions: [String: BoardDecision], project: String) {
        guard BoardDecision.save(decisions, project: project) else { return }
        // Through the store, so a board open in another window redraws too.
        resources.taskBoard.objectWillChange.send()
    }

    func setSessionDone(_ done: Bool, card: BoardCard, project: String) {
        guard let sid = card.sessionID, card.task == nil else { return }
        var decisions = BoardDecision.load(project)
        forgetWork(sid)
        decisions[card.id] = BoardDecision(sessionID: sid, date: Date(), reason: done ? "Marked done" : "")
        saveBoardDecisions(decisions, project: project)
    }

    private func boardSessionSnapshot(
        for pane: SessionPane,
        sessionID: String,
        activity: SessionPane.Activity,
        resolution: SidebarStatus.Resolution
    ) -> BoardSessionSnapshot {
        let saved = info(for: pane)
        let plan = pane.composer.state.plan
        let planCount = PlanProgress.count(plan)
        let headline = PlanProgress.headline(plan)
        let updated = sessionID.isEmpty
            ? (pane.lastResponseDate(saved: saved) ?? pane.sessionStartedAt)
            : pane.lastResponseDate(saved: saved)
        return BoardSessionSnapshot(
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
            attention: sessionID.isEmpty ? nil : resources.attention.event(for: sessionID),
            runningCommands: resolution.runningCommands
        )
    }

    func boardColumns(for projectPath: String) -> [TaskColumn: [BoardCard]] {
        let normalized = Paths.normalize(projectPath)
        guard !normalized.isEmpty else {
            return Dictionary(uniqueKeysWithValues: TaskColumn.allCases.map { ($0, []) })
        }
        let projectTasks = resources.taskBoard.tasks(for: normalized)
        var snapshots: [BoardSessionSnapshot] = []
        var launchingSessions: [String: BoardSessionSnapshot] = [:]
        var seenSessionIDs = Set<String>()

        for pane in panes where self.projectPath(for: pane) == normalized {
            let resolution = statusResolution(for: .pane(pane))
            let taskID = [pane.launchedTaskID, pane.composer.pendingTaskID]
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
                let activity = TaskBoard.launchingActivity(
                    resolution: resolution,
                    composerConnection: pane.composer.connection,
                    composerIsBusy: pane.composer.isBusy
                )
                launchingSessions[taskID] = boardSessionSnapshot(
                    for: pane,
                    sessionID: "",
                    activity: activity,
                    resolution: resolution
                )
            }
        }

        if let group = sidebarList.projectGroups.first(where: { $0.path == normalized }) {
            for hosted in group.hostedSessions where seenSessionIDs.insert(hosted.info.id).inserted {
                let resolution = statusResolution(for: .hosted(hosted))
                snapshots.append(BoardSessionSnapshot(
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
                    attention: resources.attention.event(for: hosted.info.id),
                    runningCommands: resolution.runningCommands
                ))
            }
            // To Do lists more sessions than the other views; the Board keeps to theirs.
            let shared = sidebarList.groupMode == .todo ? Set(resources.sessionHistory.history.map(\.id)) : nil
            for saved in group.recentSessions where shared?.contains(saved.id) != false
                && seenSessionIDs.insert(saved.id).inserted {
                let resolution = statusResolution(for: .recent(saved))
                snapshots.append(BoardSessionSnapshot(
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
                    attention: resources.attention.event(for: saved.id),
                    runningCommands: resolution.runningCommands
                ))
            }
        }

        let decisions = BoardDecision.load(normalized)
        let tracked = resources.taskBoard.trackedWorkIndex.board[normalized] ?? [:]
        let referencedIDs = Set(projectTasks.map(\.sessionID).filter { !$0.isEmpty })
            .union(decisions.values.map(\.sessionID)).union(tracked.keys)
        for sid in referencedIDs where seenSessionIDs.insert(sid).inserted {
            if let saved = resources.sessionHistory.historyByID[sid] ?? resources.sessionHistory.allHistory.first(where: { $0.id == sid }) {
                let resolution = statusResolution(for: .recent(saved))
                snapshots.append(BoardSessionSnapshot(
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
                    attention: resources.attention.event(for: saved.id),
                    runningCommands: resolution.runningCommands
                ))
            }
        }

        return TaskBoard.buildColumns(
            tasks: projectTasks,
            sessions: snapshots,
            launchingSessions: launchingSessions,
            decisions: decisions,
            trackedWork: tracked,
            policy: tracked.isEmpty ? .init() : .load(project: normalized)
        )
    }

    // MARK: Sidebar actions

    /// Delete a session for good, after asking (the Archived Sessions sheet offers it).
    func confirmDelete(info: SessionInfo) {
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
    func archive(info: SessionInfo) {
        let wasDormant = dormant.contains { $0.id == info.id }
        if wasDormant { closeDormant(info.id) }
        // A hibernating host may still be letting go of it.
        runSessionCommand(.archive, id: info.id, retries: wasDormant ? 10 : 0)
    }

    /// Close an open pane, ending pcode in it, then archive its session. Only a
    /// pane mid-turn asks first: one click would otherwise end a running agent.
    func archive(pane: SessionPane) {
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
    func restore(info: SessionInfo) {
        resources.taskBoard.archivedScheduleRuns.insert(info.id)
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
    func hostStatus(forSession sessionID: String) -> HostStatus? {
        allHostStatuses[sessionID]
    }

    /// Start a dormant session in a pane and show it.
    func wake(_ sessionID: String) {
        guard let info = dormant.first(where: { $0.id == sessionID }), pendingWakes[sessionID] == nil else { return }
        // Hibernated moments ago, its host may still be on its way out: a pane
        // would attach to it just before it goes. Wait for it, briefly, first.
        guard let pid = resources.releasing[sessionID], kill(pid, 0) == 0 else {
            resources.releasing[sessionID] = nil
            open(resources.sessionHistory.historyByID[sessionID] ?? info)
            return
        }
        if peek.target?.matches(paneID: nil, sessionID: sessionID) == true {
            peek.engage()
        }
        let key = Unread.key(sessionID: sessionID, paneID: nil)
        let fromClick = pendingSelection.rowKey == key
        afterWake(sessionID) { workspace in
            defer { workspace.pendingSelection.settle(key) }
            guard !fromClick || workspace.pendingSelection.rowKey == key,
                  let info = workspace.dormant.first(where: { $0.id == sessionID }),
                  workspace.includesProject(info.normalizedProjectPath) else { return }
            workspace.open(workspace.resources.sessionHistory.historyByID[sessionID] ?? info)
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
        _ candidates: [SessionInfo], touched: [String: Date], unseen: Set<String>, now: Date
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
    private func noteShown(_ pane: SessionPane?) {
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
            candidates.map { resources.sessionHistory.historyByID[$0.id] ?? $0 }, touched: resources.openTouched, unseen: resources.readState.unseenIDs, now: now)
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
        for entry in SessionInfo.liveHostEntries() where closing.contains(entry.sessionID) {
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
    var alertWindow: NSWindow? { window?.attachedSheet ?? window }

    /// `pcode --delete-session`/`--archive-session`/`--unarchive-session <id>`,
    /// each refusing a session still open in a process: retried while one is
    /// letting go of it.
    /// `quiet` is for housekeeping nobody asked for: a failure is not put in front of the user.
    private func runSessionCommand(
        _ action: SessionCommand, id: String, retries: Int = 0, quiet: Bool = false
    ) {
        guard PCode.valid(id, length: 1...64) else { return }
        let command = "\(WorkspaceMode.command) \(action.flag) \(PCode.shellQuoted(id))"
        let shell = WorkspaceMode.loginShell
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
                    self.resources.readState.forgetUnread(id)
                    // An archived session keeps its star for when it is restored.
                    if action == .delete {
                        self.resources.sessionHistory.setStarred(false, sessionID: id)
                        self.resources.sessionHistory.forgetDone([id])
                    }
                    self.peek.clearHover(sessionID: id)
                }
                self.reloadHistory()
                guard status != 0, !quiet else { return }
                let alert = NSAlert()
                alert.messageText = action.failureTitle
                alert.informativeText = message.isEmpty ? "pcode exited with status \(status)." : message
                if let window = self.alertWindow { alert.beginSheetModal(for: window) } else { alert.runModalOnUserScreen() }
            }
        }
    }

    /// Tell each terminal's renderer whether it is on screen, as Ghostty's own
    /// windows do: a hidden session must not keep drawing frames that
    /// compete with the one being watched.
    func syncOcclusion() {
        let nextActivityState: WindowActivityState = {
            guard windowVisible() else { return .hidden }
            if let window {
                return MainActor.assumeIsolated {
                    WindowActivityState.current(for: window)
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
               Date().timeIntervalSince(resources.sessionHistory.lastHistoryReload) >= Self.historyReconcileInterval {
                reloadHistory()
            }
        }
        // Occlusion is a property of the live surface, not the window which
        // delivered this notification. Include the other visible windows too.
        let visibleWindows = presentations.filter { $0.windowVisibility.onScreen }
        let visibleShells = visibleWindows.compactMap { workspace -> Ghostty.SurfaceView? in
            let terminalShowing = workspace.spaceLayout.visible.contains(.terminal)
            let drawerShowing = workspace.spaceLayout.visible.contains(.sessions) && workspace.isTerminalDrawerMounted
            return (terminalShowing || drawerShowing) ? workspace.activeTerminalSurface : nil
        }
        for view in terminals.allSurfaces {
            let visible = visibleShells.contains { $0 === view }
            // Always sent: a new surface's flag starts false while its
            // renderer starts visible, so comparing would skip hiding it.
            guard let surface = view.surface else { continue }
            ghostty_surface_set_occlusion(surface, visible)
            view.isWindowVisible = visible
        }
    }

    /// The session area's size, measured by the view.
    var detailSize: CGSize = .zero

    func adopt(_ pane: SessionPane) {
        // The creating presentation may disappear before the first turn. Bind
        // callbacks to the long-lived owner and resolve UI targets at delivery.
        if let sharedOwner { return sharedOwner.adopt(pane) }
        MainActor.assumeIsolated {
            pane.onLiveHandedBack = { [weak pane, attention = resources.attention] in
                if let id = pane?.sessionID { attention.handedBack(id) }
            }
            pane.filesStore.willNavigate = { [weak self, weak pane] destination in
                guard let pane, let self = self?.presentation(for: pane), !self.showingBoard else { return }
                if self.selectedPane !== pane, self.hasSessionPlace(pane.id) {
                    // Navigating in an unfocused column focuses it. Selection records the split for Back.
                    self.select(pane)
                    return
                }
                guard self.selectedPane === pane else { return }
                if self.conductor.isShowing || !destination.isVisible(in: pane) {
                    self.leaveNavigationLocation()
                }
            }
        }
        if let id = pane.sessionID {
            if resources.readState.unseenIDs.contains(id) { pane.unseen = true }
            resources.readState.startCounting(id, from: resources.sessionHistory.historyByID[id]?.turns ?? 0)
        }
        let initialKey = Unread.key(sessionID: pane.sessionID, paneID: pane.id)
        let initialActivity = rowFacts.activity(for: .pane(pane))
        resources.sessionHistory.activityTracker.record(key: initialKey, activity: initialActivity)
        pane.onTurnStarted = { [weak self, weak pane] in
            guard let self, let pane else { return }
            pane.readThisVisit = false
            self.clearAcknowledgedFailure(for: pane)
        }
        pane.onTurnFinished = { [weak self, weak pane] in
            guard let pane, let self = self?.presentation(for: pane) else { return }
            if Unread.finishedResponseStaysRead(viewed: self.isViewed(pane), alreadyUnread: pane.unseen) {
                self.markSeen(pane)
            } else {
                self.markUnseen(pane)
                // Watching it with something older unread: reading starts counting now.
                if pane.id == self.selected {
                    self.restartDwell()
                }
            }
            self.resources.sessionHistory.scheduleReload()
        }
        var previousActivity = pane.activity
        pane.onActivityChange = { [weak self, weak pane] in
            guard let self = pane.flatMap({ self?.presentation(for: $0) }) ?? self else { return }
            if let pane {
                let old = previousActivity
                previousActivity = pane.activity
                if old != pane.activity, let id = pane.sessionID {
                    if old == .waiting { self.resources.attention.resolveAlerts(sessionID: id, kinds: ["approval"]) }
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
                let key = Unread.key(sessionID: pane.sessionID, paneID: pane.id)
                let resolved = self.rowFacts.activity(for: .pane(pane))
                self.resources.sessionHistory.activityTracker.record(key: key, activity: resolved)
                if resolved == .running, old != .running, let id = pane.sessionID {
                    self.reopenBoardTasks(sessionID: id)
                }
                if pane.id == self.selected {
                    if old == .running, pane.activity == .idle { self.peek.rowsMoveUnderPointer() }
                    self.sidebarList.captureSelectedPosition()
                }
            }
            // Folder headers always surface live running/waiting/failed dots (collapsed or expanded).
            self.syncKeepAwake()
            self.resources.objectWillChange.send()
        }
        // Sending a prompt in a session is as deliberate as reading gets, and resolves prior errors.
        pane.composer.onUserSubmit = { [weak self, weak pane] isPrompt in
            guard let pane, let self = self?.presentation(for: pane) else { return }
            let key = Unread.key(sessionID: pane.sessionID, paneID: pane.id)
            self.sidebarList.releasePosition(of: key)
            // Work resumes here, even if this turn is stopped before it counts. Commands such
            // as `/rename` aren't work. Peek may be what sent it, so leave Peek open.
            if isPrompt {
                if let id = pane.sessionID, self.rowFacts.isMarkedDoneOrQuiet(id, row: .pane(pane)) {
                    self.resources.sessionHistory.setDone(false, sessionID: id)
                }
                // Typed under the question, this is its answer, even when it joins a running turn.
                MainActor.assumeIsolated { self.settleQuestion(in: pane) }
            }
            self.markSeen(pane)
            self.clearAcknowledgedFailure(for: pane)
            pane.dismissFailure()
        }
        pane.composer.onSendToEveryone = { [weak self, weak pane] in
            guard let pane, let self = self?.presentation(for: pane), self.sendsToEveryone(from: pane) else { return false }
            pane.composer.sendDraftToEveryone(through: self)
            return true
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
    private func isViewed(_ pane: SessionPane) -> Bool {
        // The fork tree has the keyboard while the user reads the sessions it opens.
        let hasKeyboard = window?.isKeyWindow == true || MainActor.assumeIsolated { forkTree.isOpen }
        return pane.id == selected && hasKeyboard && windowVisible()
            && spaceLayout.visible.contains(.sessions) && !isConductorSplitOverlay
    }

    private func markUnseen(_ pane: SessionPane) {
        if !pane.unseen {
            pane.unseen = true
            sidebarList.objectWillChange.send()  // collapsed folder headers
        }
        if let id = pane.sessionID { resources.readState.responseUnseen(id) }
        if pane.id == selected { sidebarList.captureSelectedPosition() }
    }

    private func markSeen(_ pane: SessionPane) {
        let notificationWatcher = resources.attention.notificationWatcher
        if let id = pane.sessionID, notificationWatcher.isViewingSession?(id) == true {
            MainActor.assumeIsolated { notificationWatcher.acknowledge(sessionID: id) }
        }
        if pane.unseen {
            // Its row goes to Read, and another may slide under a pointer still resting there.
            if pane.id == selected { peek.rowsMoveUnderPointer() }
            pane.unseen = false
            pane.readThisVisit = pane.id == selected
            sidebarList.objectWillChange.send()
        }
        if let id = pane.sessionID {
            resources.readState.markRead(
                id, savedTurns: resources.sessionHistory.historyByID[id]?.turns, liveHost: allHostStatuses[id] ?? pane.hostStatus)
        }
    }

    /// pcode switched the pane to another session (`/resume`, `/new`, or its
    /// first report): carry an unseen response over to the new ID.
    private func sessionIDChanged(_ pane: SessionPane, from old: String?) {
        guard old != pane.sessionID else { return }
        let readState = resources.readState
        if let id = pane.sessionID { readState.startCounting(id, from: resources.sessionHistory.historyByID[id]?.turns ?? 0) }
        let oldKey = Unread.key(sessionID: old, paneID: pane.id)
        let newKey = Unread.key(sessionID: pane.sessionID, paneID: pane.id)
        if old == nil {
            // First session ID binding for a newly created pane (`p:<uuid> -> s:<id>`).
            if let id = pane.sessionID, !pane.resuming,
               resources.sessionHistory.historyByID[id] == nil || (resources.sessionHistory.historyByID[id]?.createdDate ?? .distantPast) >= pane.sessionStartedAt {
                resources.sessionHistory.stableSessionOrder.bindDraft(pane.sessionStartedAt, to: id)
            }
            resources.sessionHistory.activityTracker.remap(from: oldKey, to: newKey)
            sidebarList.rowKeyChanged(from: oldKey, to: newKey)
        } else {
            // Switching sessions in-place (`/resume`, `/new`): do not carry over old session pins.
            sidebarList.rowKeyChanged(from: oldKey, to: nil)
        }
        resources.sessionHistory.publish()  // The open set changed without `panes` changing.
        // Recompute sidebar grouping/sorting even when `history` itself didn't change.
        sidebarList.objectWillChange.send()
        // A response that ended before the new ID arrived belongs to it, not the old one.
        let carried = pane.unseen && (old.map { readState.unseenIDs.contains($0) } ?? true)
        if let old, carried { readState.forgetUnread(old) }
        if carried || pane.sessionID.map(readState.unseenIDs.contains) == true {
            markUnseen(pane)
        } else if pane.unseen {
            pane.unseen = false
            sidebarList.objectWillChange.send()
        }
        // Another session is in front now, read or not.
        if pane.id == selected { restartDwell() }
    }

    /// The window became key or came on screen: the session it shows starts being read.
    func selectedMaybeSeen() {
        // A session can finish while its window is in the background, without a remount.
        if let pane = selectedPane, pane.unseen, pane.unreadBoundary == nil, isViewed(pane),
           let position = pane.sessionID.flatMap(resources.readState.lastSeenPosition) {
            pane.unreadBoundary = position
            let completed = pane.activity == .idle
            pane.shownTranscript?.transcriptDocumentView.showUnread(
                after: position, scroll: completed, preferAnswer: completed, previous: pane.previousReadingPosition)
        }
        sidebarList.captureSelectedPosition()
        restartDwell()
    }

    /// The window stopped being key: nobody is reading, and what the session showed
    /// then is what the user has seen of it.
    func windowStoppedViewing() {
        cancelDwell()
        MainActor.assumeIsolated { resources.attention.notificationWatcher.stoppedViewing() }
        guard let pane = selectedPane else { return }
        recordLastSeen(pane)
        if !pane.unseen, pane.unreadBoundary != nil {
            pane.unreadBoundary = nil
            pane.shownTranscript?.transcriptDocumentView.showUnread(after: nil, scroll: false)
        }
    }

    private var settlingReadSessions = false

    private func cancelDwell() {
        dwellWork?.cancel()
        dwellWork = nil
        viewedSince = nil
    }

    /// Count the selected session as read once it has been viewed for `Unread.dwell`.
    /// Restarted whenever what is viewed changes, so stepping past a session with the
    /// next-session shortcuts never reads it.
    private func restartDwell() {
        cancelDwell()
        let notificationWatcher = resources.attention.notificationWatcher
        MainActor.assumeIsolated { notificationWatcher.stoppedViewing() }
        guard let pane = selectedPane, isViewed(pane) else { return }
        MainActor.assumeIsolated { notificationWatcher.viewing(sessionID: pane.sessionID ?? "") }
        if !pane.unseen {
            guard let id = pane.sessionID, notificationWatcher.isViewingSession?(id) == true,
                  notificationWatcher.history.contains(where: {
                      $0.sessionID == id && !notificationWatcher.readIDs.contains($0.id)
                  }) else { return }
        }
        viewedSince = Date()
        let id = pane.id
        let work = DispatchWorkItem { [weak self, notificationWatcher] in
            guard let self, let pane = self.selectedPane, pane.id == id, self.isViewed(pane),
                  Unread.dwellElapsed(viewedSince: self.viewedSince, now: Date()) else { return }
            self.viewedSince = nil
            if pane.unseen {
                self.markSeen(pane)
            } else if let id = pane.sessionID, notificationWatcher.isViewingSession?(id) == true {
                MainActor.assumeIsolated { notificationWatcher.acknowledge(sessionID: id) }
            }
        }
        dwellWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Unread.dwell, execute: work)
    }

    /// The user scrolled `pane`'s transcript to its end: read at once.
    func userReachedTranscriptEnd(_ pane: SessionPane) {
        if pane.unseen, isViewed(pane) { markSeen(pane) }
    }

    /// `settleReadSessions` once the change under way is over: closing the running grid, for
    /// one, moves the selection before it puts the split back.
    private func settleReadSessionsSoon() {
        guard !settlingReadSessions, panes.contains(where: \.readThisVisit) else { return }
        settlingReadSessions = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.settlingReadSessions = false
            self.settleReadSessions()
        }
    }

    /// Mark sessions done whose unread reply was read and which no window shows any more, if the user
    /// chose so in Settings. Never while one is open, so a row doesn't leave under its reader,
    /// and never one still in use.
    func settleReadSessions() {
        // Closing the window or leaving its Space isn't switching to another session.
        guard selected != nil else { return }
        let left = panes.filter { pane in
            pane.readThisVisit && !holdsSession(pane.id) && selected != pane.id
                && !presentations.contains { $0.selected == pane.id || $0.holdsSession(pane.id) }
        }
        guard !left.isEmpty else { return }
        let marksRead = UserDefaults.standard.bool(forKey: HistoryStore.doneAfterReadingKey)
        let facts = rowFacts, history = resources.sessionHistory
        for pane in left {
            pane.readThisVisit = false
            let row = SidebarRow.pane(pane)
            guard marksRead, let id = pane.sessionID, !id.isEmpty, !pane.unseen, !pane.hasDraft,
                  facts.activity(for: row) == .idle, facts.runningCommands(for: row) == 0,
                  !facts.workNeedsAction(id), !history.isStarred(id) else { continue }
            history.setDone(true, sessionID: id, automatic: true)
        }
    }

    /// Remember how much of `pane`'s transcript the user has seen, as they leave it
    /// read. Left unread (stepped past), what they had seen before still stands.
    private func recordLastSeen(_ pane: SessionPane) {
        guard !pane.unseen, let id = pane.sessionID,
              let document = pane.shownTranscript?.transcriptDocumentView else { return }
        let prompts = document.mainPromptCount
        guard prompts > 0 else { return }
        pane.previousReadingPosition = document.navigationPosition(snapshotBottom: true)
        resources.readState.recordLastSeen(UnreadBoundary.Position(
            prompts: prompts, complete: pane.activity != .running && pane.activity != .waiting), for: id)
    }

    /// Context menu or shortcut: mark a session unread or read, whatever kind of row shows it.
    func setUnread(_ unread: Bool, row: SidebarRow) {
        if let sid = row.sessionID {
            peek.clearHover(sessionID: sid)
        }
        if !unread, let id = row.sessionID {
            MainActor.assumeIsolated { resources.attention.notificationWatcher.acknowledge(sessionID: id) }
        }
        // Explicit actions may move a row; the automatic read dwell never releases it.
        sidebarList.releasePosition(of: row.key)
        if case .pane(let pane) = row {
            peek.clearHover(paneID: pane.id)
            if unread { markUnseen(pane) } else { markSeen(pane) }
            // Marked by hand, which says nothing about being finished with it.
            pane.readThisVisit = false
            if pane.id == selected { cancelDwell() }
            if !unread { sidebarList.pruneExpandedActiveForkParents() }
            return
        }
        guard let id = row.sessionID else { return }
        if unread {
            resources.readState.markUnread(id)
        } else {
            let liveHost: HostStatus?
            if case .hosted(let hosted) = row {
                liveHost = allHostStatuses[id] ?? hosted.host
            } else {
                liveHost = allHostStatuses[id]
            }
            resources.readState.markRead(
                id, savedTurns: resources.sessionHistory.historyByID[id]?.turns, liveHost: liveHost, rowTurns: row.sessionTurns ?? 0)
            sidebarList.pruneExpandedActiveForkParents()
        }
    }

    /// Whether ⌥⌘U / Window > Mark as Unread can act on the selected session right now.
    var canToggleSelectedUnread: Bool {
        !showingDirectoryPicker
            && !showingBoard
            && window?.attachedSheet == nil
            && selectedPane.map { !$0.isBlank } == true
    }

    /// ⌥⌘U / Window > Mark as Unread (or Mark as Read): toggle the selected session's unread state.
    func toggleSelectedUnread() {
        guard canToggleSelectedUnread, let pane = selectedPane else { return }
        setUnread(!pane.unseen, row: .pane(pane))
    }

    // MARK: Row status and error acknowledgment

    /// What every sidebar row is resolved from, as it stands now.
    var rowFacts: SidebarRowFacts {
        let history = resources.sessionHistory
        return SidebarRowFacts(
            panes: panes,
            historyByID: history.historyByID,
            hosts: allHostStatuses,
            lockedRunningIDs: history.lockedRunningIDs,
            acknowledgedFailures: resources.readState.acknowledgedFailures,
            attention: resources.attention.bySession,
            unseenIDs: resources.readState.unseenIDs,
            reviewItems: reviewItems,
            trackedWork: resources.taskBoard.trackedWorkIndex,
            activityTracker: history.activityTracker,
            doneMarks: history.doneMarks,
            doneAfterDays: history.doneAfterDays,
            dismissedWarnings: resources.readState.dismissedWarnings,
            savedForks: history.savedForks,
            starredIDs: history.starredSessionIDs)
    }

    /// Clear or restore a session's error state (context menu or inline Dismiss button).
    func setErrorAcknowledged(_ acknowledged: Bool, row: SidebarRow) {
        if let sid = row.sessionID {
            peek.clearHover(sessionID: sid)
            if acknowledged { resources.attention.resolveAlerts(sessionID: sid, kinds: ["failed"]) }
        }
        if case .pane(let pane) = row {
            peek.clearHover(paneID: pane.id)
            pane.paneErrorDismissed = acknowledged
            if acknowledged {
                pane.dismissFailure()
                pane.composer.dismissAuthRetry()
            } else {
                pane.restoreFailure()
            }
            if let id = pane.sessionID {
                if acknowledged {
                    let host = pane.hostStatus ?? allHostStatuses[id]
                    if let token = SidebarStatus.currentFailureToken(host: host, info: resources.sessionHistory.historyByID[id]) {
                        resources.readState.acknowledgeFailure(id, token: token)
                    }
                } else {
                    resources.readState.clearAcknowledgedFailure(id)
                }
            }
            if acknowledged { sidebarList.pruneExpandedActiveForkParents() }
            sidebarList.objectWillChange.send()
            return
        }
        guard let id = row.sessionID else { return }
        if acknowledged {
            let host = allHostStatuses[id]
            if let token = SidebarStatus.currentFailureToken(host: host, info: resources.sessionHistory.historyByID[id]) {
                resources.readState.acknowledgeFailure(id, token: token)
            }
            sidebarList.pruneExpandedActiveForkParents()
        } else {
            resources.readState.clearAcknowledgedFailure(id)
        }
        sidebarList.objectWillChange.send()
    }

    /// Forget any persisted error acknowledgment for `pane`'s session when a new turn starts or the user submits.
    private func clearAcknowledgedFailure(for pane: SessionPane) {
        pane.paneErrorDismissed = false
        if let id = pane.sessionID, resources.readState.acknowledgedFailures[id] != nil {
            resources.readState.clearAcknowledgedFailure(id)
        }
    }

    /// How many sessions have an unread response.
    var unreadCount: Int {
        let store = resources.sessionHistory
        return SidebarRowList.countUnread(
            panes: panes,
            projectPathForPane: { projectPath(for: $0) },
            dormant: dormant,
            projectPathForDormant: { (store.historyByID[$0.id] ?? $0).normalizedProjectPath },
            history: store.history,
            detachedHostStatuses: detachedHostStatuses,
            hiddenFolders: store.hiddenFolders,
            starredSessionIDs: store.starredSessionIDs,
            unseenIDs: resources.readState.unseenIDs
        )
    }

    /// Show `row`'s session, starting it if it has no pane, as a click on it does.
    func activate(_ row: SidebarRow) {
        switch row {
        case .pane(let pane): select(pane)
        case .dormant(let info): wake(info.id)
        case .hosted(let hosted): open(hosted.info)
        case .recent(let info): open(info)
        }
    }

    /// A click on `row` in the sidebar: its highlight moves at once, and the session is
    /// shown (`activate`) once that is on screen, so a slow switch still answers the click.
    func choose(_ row: SidebarRow) {
        HangWatchdog.shared.record(.sidebarClick)
        navigator.supersede()
        pendingSplit = []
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

    /// Show another session of a fork family, and its row in the sidebar.
    func openForkRelative(_ sessionID: String) {
        sidebarList.revealWhenSelected(sessionID)
        if let row = sidebarList.rows.first(where: { $0.sessionID == sessionID }) {
            choose(row)
        } else {
            openSessionByID(sessionID)
        }
    }

    /// Next/Previous Unread: the next unread session after the selected one, in sidebar
    /// order (the filter's order while it is on), wrapping around.
    func selectUnread(forward: Bool) {
        let rows = sidebarList.unreadFilterOn ? sidebarList.unreadFilterRows.map(\.row) : sidebarList.rows
        let unreadKeys = rows.filter(isUnread).map(\.key), unread = Set(unreadKeys)
        // The filter keeps the open row in place itself.
        let around = sidebarList.unreadFilterOn ? nil : sidebarList.orderAroundReadSelection(unreadKeys)
        guard let key = Unread.neighbour(
            in: around ?? rows.map(\.key), unread: unread, current: sidebarList.selectedRowKey, forward: forward),
            let row = rows.first(where: { $0.key == key })
        else {
            sidebarList.signalNothingUnread()
            MainActor.assumeIsolated {
                Unread.announceNothingUnread()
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
        guard !sessionSearch.isActive else { return sessionSearch.focus() }
        peek.dismiss(restoreFocus: false)
        let origin = SessionSearchModel.Origin(
            responder: window?.firstResponder as? NSView, surface: spaceLayout.focused)
        let roots: Set<String>? = activeSpace.projectScope == .all ? nil
            : Set(resources.sessionHistory.allHistory.map(\.normalizedProjectPath)).filter(includesProject).union(sidebarList.projectGroups.map(\.path))
        sessionSearch.begin(projectPath: (projectPath ?? selectedPane.map { self.projectPath(for: $0) }).map(Paths.normalize),
                            spaceID: activeSpaceID, projects: roots, explicitProject: projectPath != nil,
                            origin: origin)
    }

    /// Close session search. It remembers its query and selected row (`openedID` when a
    /// result was clicked open), so reopening it returns to the same match.
    @MainActor
    func endSessionSearch(openedID: String? = nil, keepingFocus: Bool = false) {
        guard sessionSearch.isActive else { return }
        // A matching result will promote the Peek in `select`; Done, a browser
        // result or a different session must not leave a preview behind.
        if openedID == nil || peek.target?.sessionID != openedID { peek.dismiss(restoreFocus: false) }
        let shown = sessionSearch.rows(sessions: resources.sessionHistory.allHistory).targets
        let origin = sessionSearch.end(targetIDs: shown.map(\.id), openedID: openedID)
        sidebar.scheduleHideIfPointerOutside()
        // Opening alongside keeps the original pane selected. Restore its responder
        // just as for Done, without losing the opened result in search history.
        guard openedID == nil || keepingFocus, spaceLayout.focused == origin?.surface,
              sessionSearch.fieldFocused || !focusIsTextInput else { return }
        if let previous = origin?.responder, let window, previous.window === window,
           !previous.isHiddenOrHasHiddenAncestor, (previous as? NSTextView)?.isFieldEditor != true,
           window.makeFirstResponder(previous) { return }
        guard spaceLayout.focused == .sessions, !isConductorSplitOverlay, let pane = selectedPane,
              !pane.inspectorState.isExpanded, pane.agentsStore.overview.mode != .expanded,
              !(pane.inspectorState.isOpen && pane.agentsStore.overview.inspectorOverlays),
              pane.composer.btwDrawer.isOpen != true else { return }
        pane.focusInput()
    }

    /// Peek a session search's result, at `match` when it has one, without opening it or
    /// leaving the search. Opening it afterwards promotes the Peek through the normal
    /// selection path. False when there is nothing to Peek.
    @MainActor
    @discardableResult
    func peekSearchResult(sessionID: String, match: SearchMatch? = nil) -> Bool {
        guard let target = searchPeekTarget(sessionID: sessionID, match: match) else {
            peek.dismiss()
            return false
        }
        peek.peekFromMenu(target)
        return true
    }

    /// A match always shows in the saved transcript, even of an open session: scrolling the
    /// live one there would lose the place its reader left it at.
    @MainActor
    func searchPeekTarget(sessionID: String, match: SearchMatch?) -> PeekTarget? {
        let info = resources.sessionHistory.historyByID[sessionID]
        if let match, let info {
            var target = peekTarget(for: info)
            target.searchMatch = match
            return target
        }
        if let pane = panes.first(where: { $0.sessionID == sessionID }) { return peekTarget(preferringLive: pane) }
        return info.map { peekTarget(for: $0) }
    }

    /// Whether a Peek opened from session search has room beside its results. Previews that
    /// nobody asked for by name (`⌥Return`) must not cover the list.
    @MainActor
    var searchPeekFitsBeside: Bool {
        guard let width = window?.contentView?.bounds.width else { return false }
        let panel = SidebarLayout.searchWidth(effectiveSidebarWidth(in: width), totalWidth: width)
        return PeekOverlay.searchLayout(totalWidth: width, panelWidth: panel).leading > 0
    }

    /// A notification card's Peek: the card a sidebar hover shows. Peek only draws over
    /// the Sessions surface, so bring Sessions on screen first when the window is showing
    /// the browser, board or terminal; otherwise the Peek opened with nowhere to render.
    @MainActor
    @discardableResult
    func peekNotificationSession(_ sessionID: String) -> Bool {
        // Peek isn't drawn under session search, so it would pop up only once search closed.
        if sessionSearch.isActive { endSessionSearch() }
        if !spaceLayout.visible.contains(.sessions) { activateSurface(.sessions) }
        if let pane = panes.first(where: { $0.sessionID == sessionID }) { return peekSession(pane) }
        guard let info = notificationInfo(sessionID: sessionID) else { return false }
        peek.peekFromMenu(peekTarget(for: info))
        return true
    }

    /// Resolve on click, not when the sidebar menu was built. Both mounted editors
    /// already have an AppKit parent, so preview their saved transcript instead.
    @MainActor
    func peekSession(_ pane: SessionPane) -> Bool {
        guard let target = peekTarget(preferringLive: pane) else {
            peek.dismiss()
            return false
        }
        peek.peekFromMenu(target)
        return true
    }

    @MainActor
    private func peekTarget(preferringLive pane: SessionPane) -> PeekTarget? {
        if !hasSessionPlace(pane.id), otherOwner(of: pane) == nil { return peekTarget(for: pane) }
        return info(for: pane).map { peekTarget(for: $0) }
    }

    /// Open a search result, at `match` when given, and close the search.
    @MainActor
    func openSearchResult(sessionID: String, match: SearchMatch?, alongside: Bool = false) {
        let reveal: @MainActor (SessionInfo) -> Void = { [weak self] info in
            guard let source = self else { return }
            // A result in another Space or window opens there instead of splitting this one.
            if alongside, source.selectedPane != nil, source.includesProject(info.normalizedProjectPath),
               source.panes.first(where: { $0.sessionID == info.id }).flatMap({ source.otherOwner(of: $0) }) == nil {
                var result = source.peekTarget(for: info)
                result.searchMatch = match
                return source.openAlongside(result)
            }
            source.endSessionSearch(openedID: info.id)
            let target = source.destination(for: info.id, project: info.normalizedProjectPath)
            target.presentSearchResult(info, match: match)
        }
        if let info = resources.sessionHistory.historyByID[sessionID] { return reveal(info) }
        reloadHistory { [weak self] _ in
            guard let info = self?.resources.sessionHistory.historyByID[sessionID] else { return }
            MainActor.assumeIsolated { reveal(info) }
        }
    }

    @MainActor
    private func presentSearchResult(_ info: SessionInfo, match: SearchMatch?) {
        if let match, let current = self.selectedPane, current.sessionID == info.id, !self.showingBoard,
           current.navigationPosition?() != .turn(match.turnID, offset: -12) {
            self.leaveNavigationLocation()
        }
        guard let pane = self.open(info), let match else { return }
        revealSearchMatch(match, in: pane, alongside: false)
    }

    @MainActor
    private func revealSearchMatch(_ match: SearchMatch, in pane: SessionPane, alongside: Bool) {
        // Sessions is active, but SwiftUI may still be reporting
        // the *previous* space's bounds.
        var width = self.proposedSessionsWidth(in: self.spaceLayout)
        if self.conductor.isDockedVisible,
           ConductorLayout.shouldUseOverlay(totalWidth: width) {
            self.dismissConductor(recordHistory: false)
        }
        width = self.sessionColumnWidth(of: pane.id, in: width)
        pane.uncoverSearchResult(width: width)
        // After the selection settles, so a pane already loaded scrolls now.
        let generation = self.navigator.generation
        DispatchQueue.main.async { [weak self, weak pane] in
            guard let self, let pane, self.navigator.generation == generation,
                  alongside ? self.sessionSplit.contains(pane.id) : self.selectedPane === pane else { return }
            pane.revealMatch(match)
        }
    }

    func updateDockBadge() {
        let label = NotificationSettings().badge ? Unread.badgeLabel(unreadCount) : nil
        if NSApp.dockTile.badgeLabel != label { NSApp.dockTile.badgeLabel = label }
    }

    func select(_ pane: SessionPane, preservePeekPromotion: Bool = false, recordHistory: Bool = true) {
        if let owner = otherOwner(of: pane) {
            pendingSelection.settle()
            MainActor.assumeIsolated { WorkspaceController.focus(owner) }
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
        // Choosing a session the grid doesn't show leaves it, for the split underneath.
        if let runningGrid, !runningGrid.contains(pane.id) {
            MainActor.assumeIsolated { closeRunningGrid() }
        }
        waitingForSceneRestore = false
        HangWatchdog.shared.record(selected == pane.id ? .reselectBegin : .selectBegin)
        defer { HangWatchdog.shared.record(.selectEnd) }
        if recordHistory && (showingBoard || selected != pane.id) { leaveNavigationLocation() }
        if !preservePeekPromotion {
            let promotion = peek.promoteToActive(paneID: pane.id, sessionID: pane.sessionID)
            // The reveal grows the card over the whole session area, which a split doesn't have.
            peekPromotion = sessionSplit.isSplit ? nil : promotion
        }
        spaceLayout.activate(.sessions)
        let previous = selectedPane
        let changing = selected != pane.id
        if changing, let leaving = previous {
            previousSelection = (leaving.id, leaving.sessionID)
            // The composer being left keeps its unsent text as a draft (`drafts.py`).
            leaving.composer.saveDrafts()
            recordLastSeen(leaving)
            leaving.unreadBoundary = nil
        }
        if changing {
            // Unread as it is opened: the transcript opens at the new part.
            pane.unreadBoundary = pane.unseen
                ? pane.sessionID.flatMap(resources.readState.lastSeenPosition)
                : nil
            sidebarList.willSelect(pane)
        }
        // Hibernation counts from when a pane was last on screen, the one left included.
        let now = Date()
        previous?.lastShownAt = now
        pane.lastShownAt = now
        noteShown(previous)
        noteShown(pane)
        if let sessionID = pane.sessionID {
            sidebarList.revealFork(sessionID: sessionID)
        } else if let parent = pane.forkedFrom {
            sidebarList.collapsedForkParents.remove(parent)
            sidebarList.revealFork(sessionID: parent)
        }
        selected = pane.id
        pendingSelection.settle()
        sidebarList.didSelect(pane.sessionID)
        conductor.previousResponder = nil
        // Docked Conductor takes the right edge `/btw` uses, so don't leave a hidden drawer open
        // on the newly selected pane (its Side pill would look active and swallow the first click).
        if conductor.isDockedVisible, pane.composer.btwDrawer.isOpen {
            pane.composer.closeBtw()
        }
        saveSelected()
        // A new session left untouched goes away rather than lingering in the sidebar.
        // Selection has already moved, so `close` leaves it alone; and a pane `close`
        // removed first is no longer `selectedPane` when it selects the next one.
        if let previous, previous !== pane, !sessionSplit.contains(previous.id),
           runningGrid?.returnSplit.contains(previous.id) != true,
           BlankPane.shouldDiscardOnDeselect(
               isBlank: previous.isBlank,
               hasDraft: previous.hasDraft,
               hasShell: false,
               restarting: restarting) {
            close(previous)
        }
        if changing { restartDwell() }
        syncOcclusion()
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

    /// Close `pane`: it runs no terminal to ask, so this just stops its host.
    func requestClose(_ pane: SessionPane) {
        close(pane)
    }

    /// Stop any running background host for `hostID` or `sessionID` (`SIGTERM`),
    /// so closing a workspace pane ends its session rather than detaching.
    @discardableResult
    static func stopHost(
        hostID: String?,
        sessionID: String?,
        in directory: URL = SessionInfo.hostRoot,
        isAlive: (Int32) -> Bool = { kill($0, 0) == 0 && HostProcess.isPCodeOrHost($0) },
        signal: (Int32) -> Void = { _ = kill($0, SIGTERM) }
    ) -> [Int32] {
        let validHost = (hostID?.isEmpty == false) ? hostID : nil
        let validSession = (sessionID?.isEmpty == false) ? sessionID : nil
        guard validHost != nil || validSession != nil else { return [] }
        var stopped: [Int32] = []
        for entry in SessionInfo.liveHostEntries(in: directory, isAlive: isAlive) {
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
    func close(_ pane: SessionPane) {
        close(pane, stopHost: true, preserveLayout: false)
    }

    func close(_ pane: SessionPane, stopHost: Bool) {
        close(pane, stopHost: stopHost, preserveLayout: false)
    }

    func close(_ pane: SessionPane, stopHost: Bool = true, preserveLayout: Bool) {
        if let owner = otherOwner(of: pane) {
            return owner.close(pane, stopHost: stopHost, preserveLayout: preserveLayout)
        }
        // In a split, closing the focused session moves on to the column beside it.
        let neighbourID = MainActor.assumeIsolated { runningGrid == nil ? nil : closeGridSession(pane) }
            ?? sessionSplit.remove(pane.id)
        peek.clearHover(paneID: pane.id)
        resources.taskBoard.forgetTakenTasks(paneID: pane.id)
        sidebarList.releasePosition(of: Unread.key(sessionID: pane.sessionID, paneID: pane.id))
        guard let index = panes.firstIndex(where: { $0 === pane }) else { return }
        if selected == pane.id {
            recordLastSeen(pane)
            cancelDwell()
        }
        panes.remove(at: index)
        ParkedTranscripts.shared.remove(pane)
        let shouldStopHost = stopHost && !restarting
        let hostID = pane.hostID ?? pane.lastHostID ?? pane.hostStatus?.hostID ?? pane.launchHostID
        let sessionID = pane.sessionID
        pane.detachAgentHandlers()
        pane.composer.stop()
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
            navigator.supersede()
            let preserveNonSessionLayout = preserveLayout && spaceLayout.focused != .sessions
            let eligible = panes.filter { includesProject(projectPath(for: $0)) && otherOwner(of: $0) == nil }
            if eligible.isEmpty {
                selected = nil
                showingDirectoryPicker = false
                if !preserveNonSessionLayout {
                    launcherFocusTrigger += 1
                }
            } else {
                let fallback = eligible.first { $0.id == neighbourID } ?? eligible[min(index, eligible.count - 1)]
                if preserveNonSessionLayout {
                    // Keep split/maximized layout, space focus, and unread dwell untouched
                    // while updating the background session selection to the fallback pane.
                    selected = fallback.id
                    sidebarList.holdPosition(of: fallback)
                    pendingSelection.settle()
                    conductor.previousResponder = nil
                    saveSelected()
                    syncOcclusion()
                } else {
                    select(fallback, recordHistory: false)
                }
                navigator.didFallBack(to: fallback.id)
            }
        }
    }

    /// The conversation tree popup (`/tree`, ⌥⌘T) for the selected session.
    func showConversationTree() {
        guard !showingDirectoryPicker, let pane = selectedPane else { return }
        MainActor.assumeIsolated {
            ConversationTreePopup.present(for: pane, in: window, ghostty: ghostty)
        }
    }

    func openQuickFilePicker() {
        guard !showingDirectoryPicker, let pane = selectedPane else { return }
        MainActor.assumeIsolated {
            dismissDockedConductorIfNeeded()
            pane.flushDeferredInspectorEvents()
            pane.filesStore.ensureTreeAndIndexLoaded()
            pane.inspectorState.selectTab(.files)
            pane.inspectorState.isQuickOpenPresented = true
        }
    }

    private func makePane(
        directory: String,
        projectPath: String? = nil,
        sessionID: String?,
        allowHomeFallback: Bool = true,
        existingHostID: String? = nil,
        fork: ForkSpawnOptions? = nil,
        taskID: String? = nil,
        model: String = "",
        effort: String = "",
        initialInfo: SessionInfo? = nil,
        draftSource: ComposerSession? = nil,
        comparisonID: String? = nil
    ) -> SessionPane? {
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
            let home = Paths.normalize(NSHomeDirectory())
            resolvedDir = home
            resolvedProject = home
        }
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
            draftSource: resolvedDir == directory ? draftSource : nil,
            comparisonID: comparisonID
        )
    }

    /// A session pane: no terminal; the host is spawned headless and the composer
    /// attaches to it over its socket (`ComposerSession`).
    private func makeNativePane(
        directory: String,
        projectPath: String,
        sessionID: String?,
        existingHostID: String? = nil,
        fork: ForkSpawnOptions? = nil,
        taskID: String? = nil,
        model: String = "",
        effort: String = "",
        initialInfo: SessionInfo? = nil,
        draftSource: ComposerSession? = nil,
        comparisonID: String? = nil
    ) -> SessionPane {
        let launchHostID = existingHostID ?? Self.newHostID()
        let savedInfo = initialInfo
            ?? sessionID.flatMap { resources.sessionHistory.historyByID[$0] }
            ?? fork.flatMap { resources.sessionHistory.historyByID[$0.sourceSessionID] }
        var seed = SessionSeed.load(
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
                seed.servedModel = ""
                seed.auto = model == AutoPickInfo.spec ? .undecided : nil
            }
            if model.hasPrefix("team:") {
                let teamName = String(model.dropFirst("team:".count))
                let resolvedTeam = ModelTeamInfo.loadTeamsFromDisk().first { $0.name == teamName }
                seed.team = resolvedTeam
                seed.model = resolvedTeam?.lead ?? model
            } else {
                if model != savedInfo?.model {
                    seed.team = nil
                }
                seed.model = model
            }
            seed.effort = SessionSeed.effort(forModel: seed.model, workspace: directory, projectPath: projectPath)
        }
        // A task's own effort: the host applies it to this session only.
        if !effort.isEmpty, SessionSeed.supportsEffort(model: seed.model) {
            seed.effort = effort
        }
        let session = ComposerSession(
            directory: directory, resumeSessionID: sessionID, launchHostID: launchHostID,
            existingHostID: existingHostID, fork: fork, taskID: taskID, projectPath: projectPath,
            seed: seed,
            // A fork leaves the comparison: it is where work on an answer starts.
            comparisonID: comparisonID ?? (fork == nil ? savedInfo?.comparison : nil))
        let pane = SessionPane(
            composer: session, directory: directory, projectPath: projectPath,
            sessionID: sessionID, restoringHost: existingHostID != nil,
            forkedFrom: fork?.sourceSessionID)
        pane.launchHostID = launchHostID
        session.onSessionReported = { [weak owner = serviceOwner, weak pane] sessionID, hostID in
            guard let owner, let pane else { return }
            owner.presentation(for: pane).sessionReported(pane, sessionID: sessionID, hostID: hostID)
        }
        session.onCompare = { [weak owner = serviceOwner, weak pane] prompt in
            guard let owner, let pane else { return false }
            return MainActor.assumeIsolated { owner.presentation(for: pane).startComparison(from: pane, prompt: prompt) }
        }
        session.onNewSession = { [weak owner = serviceOwner, weak pane] in
            guard let owner, let pane else { return nil }
            let workspace = owner.presentation(for: pane)
            return workspace.newSession(directory: workspace.projectPath(for: pane), reuseDraft: false)?.composer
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

    /// Every live Ghostty terminal surface owned by the workspace (shells and their overlays).
    private var allLiveSurfaces: [Ghostty.SurfaceView] {
        var result = terminals.allSurfaces
        for view in result {
            if let overlay = view.existingPCodePopup?.slot?.surface,
               !result.contains(where: { $0 === overlay }) {
                result.append(overlay)
            }
        }
        if let overlay = PCode.keyboardOverlay(in: window), !result.contains(where: { $0 === overlay }) {
            result.append(overlay)
        }
        return result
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
        Typography.shared.increaseSize()
    }

    func decreaseFontSize() {
        Typography.shared.decreaseSize()
    }

    func resetFontSize() {
        let wasDefault = Typography.shared.size == Typography.defaultSize
        Typography.shared.resetSize()
        if wasDefault {
            applyFontSizeDelta(0, reset: true)
        }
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

    /// Whether the app is quitting to restart (`Restart`): the saved
    /// open sessions and selection are kept as they were when it began,
    /// while pcode in each pane exits and the panes close.
    private(set) var restarting: Bool {
        get { resources.restarting }
        set { resources.restarting = newValue }
    }

    /// Save what is open and shown, then stop saving until the app quits.
    /// The sessions are marked as restarting, for the relaunched app to
    /// wait for their hosts (`SessionInfo.awaitRestarted`).
    func beginRestart() {
        MainActor.assumeIsolated {
            for workspace in presentations { workspace.saveSpacePresentation() }
        }
        saveOpen()
        saveSelected()
        let defaults = UserDefaults.standard
        defaults.set(panes.compactMap(\.sessionID), forKey: Self.restartIDsKey)
        defaults.set(Date(), forKey: Self.restartTimeKey)
        restarting = true
        terminals.retireAll()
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

extension Workspace: SidebarAutoHideHost {
    var sidebarHideBlocked: Bool { MainActor.assumeIsolated { sessionSearch.isActive || QuickKeys.shared.isJumping(in: self) } || peek.isShowing }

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
        if let responder = window.firstResponder as? NSView {
            if pane.ownsInput(responder) { return }
            if let shell = activeTerminalSurface,
               responder === shell || responder.isDescendant(of: shell) {
                return
            }
        }
        DispatchQueue.main.async { pane.focusInput() }
    }
}

extension Workspace {
    /// One instance per application, also injectable in tests. Only the first
    /// workspace starts the watchers, restores sessions and reconciles hosts.
    /// Presentations read and mutate these same collections, never copies.
    final class Resources: ObservableObject {
        let taskBoard = TaskBoardStore()
        let readState = ReadStateStore(sharedUnread: ReadStateStore.sharedUnreadURL())
        let attention = SessionAttentionStore()
        let sessionHistory = HistoryStore()
        let terminals = TerminalStore()
        private var storeSubscriptions: Set<AnyCancellable> = []

        /// The session list observes this, and other views the whole workspace, so a store's
        /// change reaches them through here.
        init() {
            readState.sessionRead = { [attention] id in
                attention.resolveAlerts(sessionID: id, kinds: ["failed", "completed"])
            }
            for change in [
                taskBoard.objectWillChange, readState.objectWillChange, attention.objectWillChange, sessionHistory.objectWillChange,
            ] {
                change.sink { [weak self] in self?.objectWillChange.send() }.store(in: &storeSubscriptions)
            }
        }

        /// Provided by the host, in focus order. The model doesn't own the windows.
        var activePresentations: () -> [Workspace] = { [] }
        @MainActor lazy var spaceStore = SpaceStore()
        let spacePresentations = SpacePresentations()
        weak var conductorPresenter: Workspace?
        @Published var conductorPane: SessionPane?
        @Published var conductorProfileID = Conductor.loadProfileID()
        var conductorCancellable: AnyCancellable?
        var conductorProfileSwitchGeneration: UInt64 = 0
        var conductorStoppingSessionIDs: Set<String> = []
        var conductorStopWaiters: [String: [() -> Void]] = [:]
        var conductorPendingStopSessionID: String?
        @Published var panes: [SessionPane] = []
        @Published var dormant: [SessionInfo] = []
        /// When the user last had each open session on screen: selected, or shown until it
        /// hibernated. With the session's own `updated`, it decides when a dormant row
        /// expires (`expiredOpenIDs`).
        var openTouched: [String: Date] =
            (UserDefaults.standard.dictionary(forKey: Workspace.openTouchedKey) as? [String: Date]) ?? [:]
        {
            didSet { UserDefaults.standard.set(openTouched, forKey: Workspace.openTouchedKey) }
        }
        @Published var detachedHostStatuses: [String: HostStatus] = [:]
        // Also reaches a detached service owner, absent from activePresentations.
        let groupInputsChanged = PassthroughSubject<Void, Never>()
        var allHostStatuses: [String: HostStatus] = [:]
        /// `allHostStatuses` is from a finished scan, not just empty at launch.
        var hostsKnown = false
        let workMonitor = WorkMonitor()
        @Published var reviewItems: [String: ReviewItem] = [:]
        let paneTitles = PaneTitleSignal()
        let usageStore = UsageStore(routing: { .shared })
        var actionableReviewIDs: Set<String> = []
        var restoring = false
        var hasRestored = false
        /// Sessions this app hibernated, by the pid of the host still letting go of each.
        var releasing: [String: Int32] = [:]
        var restarting = false
    }
}
