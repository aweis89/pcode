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
                    pane.browserStore.retireTabs(to: destination, activate: owner.globalBrowser.focusStore === pane.browserStore)
                    for workspace in presentations where workspace.globalBrowser.focusStore === pane.browserStore {
                        workspace.globalBrowser.focusStore = nil
                    }
                }
                browserRegistry.sync(workspace: self)
            }
            paneTitles.observe(panes: panes)
            syncDetachedHostStatuses()
            resources.sessionHistory.publish()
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
                pendingSplit = nil
                hideDrawerForTerminalSpace()
                sessionSplit.select(selected)
                todoHeldKey = selectedPane.flatMap { todoHold(for: $0) }
            }
        }
    }
    /// The sessions shown side by side. `selected` is the focused one.
    @Published var sessionSplit = PCodeSessionSplit() {
        didSet {
            guard oldValue.isSplit || sessionSplit.isSplit else { return }
            MainActor.assumeIsolated { fitInspectorsToSplit(from: oldValue) }
        }
    }
    @MainActor lazy var columnSpotlight = PCodeColumnSpotlight()
    /// The saved session a split is waiting on while its old host exits.
    var pendingSplit: String?

    /// Only the main pane hosts the overview. Promote an interactive secondary pane
    /// through normal selection, but never switch sessions for a background request.
    @MainActor
    func prepareForAgentOverview(_ pane: PCodeSessionPane) {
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
                if !spaceLayout.visible.contains(.browser), !globalBrowser.isPoppedOut {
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
    /// This window's shell tabs and pinned terminal.
    let terminals: PCodeTerminalStore
    private var terminalsSubscription: AnyCancellable?
    var terminalPane: PCodeSessionPane? {
        guard let pane = panes.first(where: { $0.id == terminals.pinnedID }) ?? selectedPane,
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

    var browserOwnsSidebar: Bool {
        spaceLayout.visible.contains(.browser) && !spaceLayout.visible.contains(.sessions)
    }
    @MainActor var browserRegistry: PCodeBrowserRegistry { resources.browserRegistry }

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
    /// File > New Browser Window windows, each with its own tabs (`PCodeBrowserWindows.swift`).
    @MainActor var browserWindowControllers: [PCodeBrowserWindowController] = []
    var browserWindowTerminateObserver: NSObjectProtocol?
    /// This window's global Browser presentation (docked or popped out, focus, split).
    let globalBrowser = PCodeGlobalBrowserPresentation()
    private var globalBrowserSubscription: AnyCancellable?
    /// This window's Conductor presentation (shown, docked or popped out, scope).
    let conductor = PCodeConductorPresentation()
    private var conductorSubscription: AnyCancellable?
    let navigator = PCodeNavigationStore()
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
    private(set) var detachedHostStatuses: [String: PCodeHostStatus] {
        get { resources.detachedHostStatuses }
        set {
            let oldValue = resources.detachedHostStatuses
            resources.detachedHostStatuses = newValue
            if Set(detachedHostStatuses.keys) != Set(oldValue.keys) { resources.sessionHistory.publish() }
        }
    }
    private var allHostStatuses: [String: PCodeHostStatus] {
        get { resources.allHostStatuses }
        set {
            resources.allHostStatuses = newValue
            resources.groupInputsChanged.send()
        }
    }
    /// `projectGroups`' last build (see `PCodeProjectGroupsCache` for what clears it).
    let projectGroupsCache = PCodeProjectGroupsCache()
    private var projectPaneSubscription: AnyCancellable?

    private var hostWatcherSubscription: AnyCancellable?
    private var hostScanSubscription: AnyCancellable?
    @Published var editingSchedule: PCodeScheduleEditTarget?
    @Published var collapsedScheduleFolders: Set<String> = []
    @Published var boardProjectPath: String?
    let boardFilter = PCodeBoardFilter()
    let boardKeyboard = MainActor.assumeIsolated { PCodeBoardKeyboard() }
    /// The session shown before the current one, for Quick Keys' last session.
    private(set) var previousSelection: (paneID: UUID, sessionID: String?)?
    var boardSearch: String {
        get { boardFilter.search }
        set { boardFilter.search = newValue }
    }
    var workMonitor: PCodeWorkMonitor { resources.workMonitor }
    var reviewItems: [String: PCodeReviewItem] {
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
                startToDoIfNeeded()
                todoHeldKey = selectedPane.flatMap { todoHold(for: $0) }
                resources.sessionHistory.publish()
            }
        }
    }
    /// Whether rows sit in status sections (Inbox, Running, ...), where the selected row is
    /// pinned in place so reading it does not move it.
    var showsStatusSections: Bool {
        sidebarGroupMode == .status || sidebarGroupMode == .todo || (sidebarGroupMode == .project && sidebarSortMode == .byStatus)
    }
    /// Whether folders list their sessions in Stable order.
    var showsStableOrder: Bool {
        sidebarGroupMode == .project && sidebarSortMode == .stable
    }
    @Published var sidebarSortMode = PCodeSidebarSortMode.preference(
        UserDefaults.standard.string(forKey: PCodeWorkspace.sidebarSortModeKey)
    ) {
        didSet {
            if sidebarSortMode != oldValue {
                UserDefaults.standard.set(sidebarSortMode.rawValue, forKey: Self.sidebarSortModeKey)
                if sidebarGroupMode == .project {
                    statusGroupSticky = selectedPane.flatMap { statusPosition(for: $0) }
                    resources.sessionHistory.publish()
                }
            }
        }
    }
    /// Preserve the selected queue position without changing live status or read state.
    @Published private(set) var statusGroupSticky: PCodeSidebarStickyRow?
    /// The selected row while it wasn't done when selected: a delivery that lands as the
    /// user reads doesn't move it out of To Do until they switch away.
    @Published private(set) var todoHeldKey: String?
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
        terminals = PCodeTerminalStore(ghostty: ghostty)
        self.peekTargetMirror = PCodePeekTargetMirror(peek: peek)
        resourceSubscription = resources.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        conductorSubscription = conductor.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        navigatorSubscription = navigator.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        terminalsSubscription = terminals.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        terminals.pinChanged = { [weak self] in self?.hideDrawerForTerminalSpace() }
        terminals.shownTabChanged = { [weak self] in self?.syncOcclusion() }
        terminals.lastTabClosed = { [weak self] pane, hadFocus in
            self?.lastShellTabClosed(in: pane, hadFocus: hadFocus)
        }
        globalBrowserSubscription = globalBrowser.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        globalBrowser.visibilityInputsChanged = { [weak self] in
            self?.notifyGlobalBrowserVisibilityChanged()
        }
        projectGroupsCache.observe(resources.objectWillChange)
        projectGroupsCache.observe(resources.groupInputsChanged)
        projectGroupsCache.observe(resources.sessionHistory.allHistoryChanged)
        projectGroupsCache.observe($sidebarGroupMode.dropFirst())
        projectGroupsCache.observe($sidebarSortMode.dropFirst())
        projectPaneSubscription = resources.$panes.sink { [weak self] panes in
            self?.projectGroupsCache.observe(panes: panes)
        }
        MainActor.assumeIsolated {
            // Only opening and closing: its query and results redraw the panel alone.
            sessionSearchSubscription = sessionSearch.$isActive.dropFirst().sink { [weak self] _ in
                self?.objectWillChange.send()
            }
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
        if sharedOwner == nil { connectHistory() }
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
            }
        }
        peek.windowProvider = { [weak self] in self?.window }
        peek.canOpenOnHover = { [weak self] in
            guard let self else { return false }
            return self.sidebar.menuTrackingDepth == 0 && !self.isConductorSplitOverlay
        }
        peek.handleEscape = { [weak self] in
            guard let self else { return .dismissPeek }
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
                if let pane = self.panes.first(where: { $0.shells.contains { $0 === view } }) {
                    self.terminals.surfaceClosed(view, in: pane, processAlive: processAlive)
                }
            }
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
        // Delivered like the statuses above, so after the first of them.
        hostScanSubscription = PCodeHostWatcher.shared.$hasScanned
            .filter { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.resources.hostsKnown = true
                self.presentations.first { $0.sidebarGroupMode == .todo }?.startToDoIfNeeded()
            }
        resources.taskBoard.start(
            isSettledRun: { [weak self] in self?.isSettledScheduleRun($0) ?? false },
            archiveRun: { [weak self] in self?.runSessionCommand(.archive, id: $0, quiet: true) })
        if PCodeTaskBoardStore.firesSchedules {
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
                guard !event.sessionID.isEmpty, let target = PCodeWorkspaceController.navigationWorkspace() else { return }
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
                guard !event.sessionID.isEmpty, let target = PCodeWorkspaceController.navigationWorkspace() else { return }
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
        let mounted = Set(presentations.flatMap { $0.sessionSplit.paneIDs + [$0.selected, $0.peek.target?.paneID, $0.terminals.pinnedID].compactMap { $0 } })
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
                && !self.sessionSplit.contains(pane.id) && self.otherOwner(of: pane) == nil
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
            PCodeParkedTranscripts.shared.remove(pane)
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

    private func handleHostStatusesUpdate(_ statuses: [String: PCodeHostStatus]) {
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
            if previous[id]?.isWorking == false { resources.attention.turnStarted(id, now: now) }
        }
        readState.pruneDismissedHosts(liveStatuses: statuses)
        if dormantIDs.contains(where: { previous[$0] != statuses[$0] })
            || newDetached.contains(where: { previous[$0.key]?.runningCommands != $0.value.runningCommands }) {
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
            DispatchQueue.main.async { self?.syncColorScheme() }
        }
    }

    func syncColorScheme() {
        for pane in panes { pane.surfaces.forEach(PCode.applyColorScheme) }
    }

    var selectedPane: PCodeSessionPane? { panes.first { $0.id == selected } }

    // MARK: Window navigation

    @MainActor var navigationBackTitle: String? { navigator.history.next(.back, valid: canRestore)?.title }
    @MainActor var navigationForwardTitle: String? { navigator.history.next(.forward, valid: canRestore)?.title }
    @MainActor var canNavigateBack: Bool { navigationBackTitle != nil }
    @MainActor var canNavigateForward: Bool { navigationForwardTitle != nil }
    @MainActor func navigateBack() { navigate(.back) }
    @MainActor func navigateForward() { navigate(.forward) }

    @MainActor private func navigationLocation() -> PCodeNavigationLocation? {
        let pane = selectedPane
        let board = showingBoard ? effectiveBoardProjectPath : nil
        let conductorLocation = conductor.isDockedVisible
            ? PCodeNavigationLocation.Conductor(profile: conductorProfileID, scope: conductor.scope,
                                                project: conductor.selectedProjectPath) : nil
        guard pane != nil || board != nil || conductorLocation != nil else { return nil }
        let inspector = pane.map { PCodeNavigationLocation.Inspector($0) }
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

    @MainActor private func navigationPane(_ location: PCodeNavigationLocation) -> PCodeSessionPane? {
        panes.first { $0.id == location.paneID || (location.sessionID != nil && $0.sessionID == location.sessionID) }
    }

    @MainActor private func canRestore(_ location: PCodeNavigationLocation) -> Bool {
        if let board = location.board { return !board.isEmpty && includesProject(board) && PCodeTaskBoardVisibility.shared.enabled }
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

    @MainActor private func navigate(_ direction: PCodeNavigationHistory.Direction) {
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

    @MainActor private func commitNavigation(_ direction: PCodeNavigationHistory.Direction) {
        navigator.move(direction, from: navigationLocation()) { canRestore($0) && restoreNavigation($0) }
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
            let norm = PCodePaths.normalize(workspacePath)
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
        if let info = resources.sessionHistory.historyByID[sessionID] ?? resources.sessionHistory.allHistory.first(where: { $0.id == sessionID }) { return info }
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
              let current = resources.attention.bySession[sessionID], current.isPersistentAttention,
              current.id == event.id,
              PCodeSessionAttention.load(sessionID: sessionID)?.id == current.id else { return false }
        let existing = panes.first { $0.sessionID == sessionID }
        guard let pane = existing ?? notificationInfo(sessionID: sessionID).flatMap({ open($0, select: false) }),
              pane.sessionID == sessionID else { return false }
        let composer = pane.composer
        // Never queue an answer behind a trust prompt or reconnect. A newly opened
        // pane can take a few seconds to attach, during which the question can change.
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while composer.connection == .starting && ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return false }
        }
        guard composer.connection == .attached,
              panes.contains(where: { $0 === pane }), pane.sessionID == sessionID,
              resources.attention.bySession[sessionID]?.id == event.id,
              PCodeSessionAttention.load(sessionID: sessionID)?.id == event.id else { return false }
        // Keep the composer's one-shot override for the user's next typed prompt.
        let accepted: Bool = await withCheckedContinuation { continuation in
            composer.request("submit", [answer, composer.sendMode]) { _, error in
                continuation.resume(returning: error == nil)
            }
        }
        guard accepted else { return false }
        composer.noteUserSubmit()
        if resources.attention.bySession[sessionID]?.id == current.id { resources.attention.dismiss(sessionID) }
        return true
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
        resources.sessionHistory.suspendFolderOrderSync()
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
                self.resources.sessionHistory.resumeFolderOrderSync()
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
            touched: resources.openTouched, unseen: resources.readState.unseenIDs, now: Date())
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

    private var historyInputs: PCodeHistoryStore.Inputs {
        .init(
            hasRestored: hasRestored,
            panes: panes,
            dormant: dormant,
            hosts: allHostStatuses,
            detachedHosts: detachedHostStatuses,
            unseenIDs: resources.readState.unseenIDs,
            acknowledgedFailures: resources.readState.acknowledgedFailures,
            actionableReviewIDs: resources.actionableReviewIDs,
            pages: presentations.filter { $0.sidebarHistoryLimit > 0 && $0.sidebarGroupMode != .todo }.map {
                (limit: $0.sidebarHistoryLimit, scope: $0.sidebarHistoryScope)
            },
            todoPages: presentations.filter { $0.sidebarGroupMode == .todo }.map {
                (limit: $0.sidebarHistoryLimit, scope: $0.sidebarHistoryScope)
            })
    }

    /// Reload the saved sessions off the main thread, and reconcile what depends on them.
    func reloadHistory(then done: (([PCodeSessionInfo]) -> Void)? = nil) {
        if let sharedOwner { return sharedOwner.reloadHistory(then: done) }
        let attentionGeneration = resources.attention.generation
        let tracked = resources.readState.trackedSessionIDs
            .union(resources.sessionHistory.starredSessionIDs).union(dormant.map(\.id))
        resources.sessionHistory.load(tracked: tracked, then: done) { [weak self] load in
            self?.historyLoaded(load, attentionGeneration: attentionGeneration)
        }
    }

    /// `attentionGeneration` is the attention store's as the load began.
    private func historyLoaded(_ load: PCodeHistoryStore.Load, attentionGeneration: UInt64) {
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
        presentations.first { $0.sidebarGroupMode == .todo }?.startToDoIfNeeded()
        resources.sessionHistory.publish()
        syncWatchedTaskProjects()
        resources.taskBoard.archiveSettledScheduleRuns()
        PCodeStartupTrace.mark("sidebar history set", once: true)
    }

    /// Reconcile per-row running/waiting entry timestamps so the conveyor-belt sections
    /// preserve start order across host heartbeats and history reloads.
    private func syncActivityTracker() {
        var entries: [(key: String, activity: PCodeSessionPane.Activity, fallbackDate: Date?)] = []
        entries.reserveCapacity(panes.count + dormant.count + detachedHostStatuses.count)
        let facts = rowFacts
        for pane in panes {
            let row = PCodeSidebarRow.pane(pane)
            entries.append((row.key, facts.activity(for: row), nil))
        }
        for info in dormant {
            let row = PCodeSidebarRow.dormant(info)
            entries.append((row.key, facts.activity(for: row), nil))
        }
        for (id, host) in detachedHostStatuses {
            let saved = resources.sessionHistory.historyByID[id]
            let res = PCodeSidebarStatus.resolve(
                host: host,
                info: saved,
                isLockHeld: resources.sessionHistory.lockedRunningIDs.contains(id),
                acknowledgedToken: resources.readState.acknowledgedFailures[id])
            let fallback = host.updated > 0 ? Date(timeIntervalSince1970: host.updated) : nil
            entries.append((PCodeUnread.key(sessionID: id, paneID: nil), res.activity, fallback))
        }
        for id in resources.sessionHistory.lockedRunningIDs where !openSessionIDs.contains(id) && detachedHostStatuses[id] == nil {
            entries.append((PCodeUnread.key(sessionID: id, paneID: nil), .running, nil))
        }
        resources.sessionHistory.activityTracker.sync(activities: entries)
        for workspace in presentations {
            workspace.captureSelectedPosition()
            workspace.pruneExpandedActiveForkParents()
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
                PCodeKeepAwake.shared.setWorkspaceWorking(working)
            }
        } else {
            DispatchQueue.main.async {
                PCodeKeepAwake.shared.setWorkspaceWorking(working)
            }
        }
    }

    @Published private var idleHistoryLimit = PCodeSidebarPreview.limit
    @Published private var recentHistoryLimit = PCodeHistoryStore.recentPageSize

    var sidebarHistoryLimit: Int {
        switch sidebarGroupMode {
        case .project: return 0
        case .status, .todo: return idleHistoryLimit
        case .none: return recentHistoryLimit
        }
    }

    /// Which projects fill this window's page of older sessions.
    var sidebarHistoryScope: PCodeProjectScope {
        let filter = activeProjectFilter
        return filter.isEmpty ? activeSpace.projectScope : .explicit(filter)
    }

    var olderSidebarCount: Int {
        let filter = activeProjectFilter
        let store = resources.sessionHistory
        let remaining = sidebarGroupMode == .todo ? store.todoRemaining : store.remainingRecentCounts
        return remaining.reduce(0) { total, entry in
            let shown = !resources.sessionHistory.hiddenFolders.contains(entry.key) && includesProject(entry.key)
                && (filter.isEmpty || filter.contains(entry.key))
            return total + (shown ? entry.value : 0)
        }
    }

    func showOlderSidebarSessions() {
        switch sidebarGroupMode {
        case .project: return
        case .status, .todo: idleHistoryLimit += PCodeHistoryStore.recentPageSize
        case .none: recentHistoryLimit += PCodeHistoryStore.recentPageSize
        }
        resources.sessionHistory.publish()
    }

    func resetSidebarHistory() {
        idleHistoryLimit = PCodeSidebarPreview.limit
        resources.sessionHistory.publish()
    }

    /// Collapsed project folders in the sidebar.
    @Published var collapsedFolders: Set<String> = Set(
        (UserDefaults.standard.stringArray(forKey: PCodeWorkspace.collapsedKey) ?? []).map(PCodePaths.normalize)
    ) {
        didSet { UserDefaults.standard.set(Array(collapsedFolders), forKey: Self.collapsedKey) }
    }
    /// Parent session IDs whose nested forks are currently collapsed in Idle / Classic mode.
    @Published var collapsedForkParents: Set<String> = []
    /// Parent session IDs whose quiet/idle forks have been explicitly expanded while the
    /// family is in an active status section (`Inbox` / `Running`).
    @Published var expandedActiveForkParents: Set<String> = []
    let folderHeights = PCodeFolderHeights()
    /// Whether the ⌘⇧N floating Command Center overlay is open (used when a session pane is active).
    @Published var showingDirectoryPicker = false
    /// Incremented to focus the inline project launcher when no session pane is open.
    @Published var launcherFocusTrigger = 0

    /// Saved sidebar width in points (clamped at layout time to the current window width).
    var sidebarWidth: CGFloat {
        get { sidebar.width }
        set { if sidebar.width != newValue { sidebar.width = newValue } }
    }

    /// The auto-hiding sidebar's state and hover timers, observed on its own (`PCodeSidebarAutoHide`).
    let sidebar = PCodeSidebarAutoHide()

    private static let collapsedKey = "PCodeWorkspaceCollapsedFolders"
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

    func toggleStar(_ sessionID: String) {
        setStarred(!resources.sessionHistory.isStarred(sessionID), sessionID: sessionID)
    }

    func setStarred(_ starred: Bool, sessionID: String) {
        guard !sessionID.isEmpty else { return }
        // The row moves between ForEach blocks, so SwiftUI may never send it hover(false).
        peek.clearHover(sessionID: sessionID)
        if selectedPane?.sessionID == sessionID { statusGroupSticky = nil }
        resources.sessionHistory.setStarred(starred, sessionID: sessionID)
    }

    /// Mark a session done, which also answers its unread reply or failure, or put it back in To Do.
    func setDone(_ done: Bool, row: PCodeSidebarRow) {
        guard let id = row.sessionID, !id.isEmpty else { return }
        // The row moves between sections, so SwiftUI may never send it hover(false).
        peek.clearHover(sessionID: id)
        if done {
            if isUnread(row) { setUnread(false, row: row) }
            let resolution = statusResolution(for: row)
            if resolution.hasUnderlyingFailure, !resolution.isFailureAcknowledged {
                setErrorAcknowledged(true, row: row)
            }
        }
        if selectedRowKey == row.key { statusGroupSticky = nil }
        for workspace in presentations {
            if done, workspace.todoHeldKey == row.key { workspace.todoHeldKey = nil }
            if !done { workspace.holdInToDo(row.key) }
        }
        resources.sessionHistory.setDone(
            done, sessionID: id, needsAction: reviewItems[id]?.snapshot.status.needsAction == true)
    }

    /// The first time To Do is shown, whatever has been read starts out done. Pins, unread
    /// replies and sessions that are running, failed or waiting on the user stay.
    private func startToDoIfNeeded() {
        let history = resources.sessionHistory
        guard sidebarGroupMode == .todo, resources.hostsKnown, history.needsToDoStart else { return }
        let facts = rowFacts
        let open = Dictionary(
            panes.compactMap { pane in pane.sessionID.map { ($0, pane) } }, uniquingKeysWith: { first, _ in first })
        history.startToDo(read: history.allHistory.filter { info in
            let row = open[info.id].map(PCodeSidebarRow.pane) ?? .recent(info)
            return !history.isStarred(info.id) && !facts.isUnread(row)
                && facts.activity(for: row) == .idle && facts.runningCommands(for: row) == 0
        }, needsAction: reviewItems.mapValues(\.snapshot.status.needsAction), open: Set(open.keys))
        for workspace in presentations {
            workspace.todoHeldKey = workspace.selectedPane.flatMap { workspace.todoHold(for: $0) }
        }
    }

    /// What `row` offers in the To Do view: nothing while its turn runs or waits on the user.
    func doneAction(for row: PCodeSidebarRow) -> PCodeDoneAction? {
        guard sidebarGroupMode == .todo, let id = row.sessionID, !id.isEmpty else { return nil }
        if case .pane(let pane) = row, pane.isBlank { return nil }
        let facts = rowFacts
        let activity = facts.activity(for: row)
        guard activity == .idle || activity == .failed else { return nil }
        let done = row.key != todoHeldKey
            && facts.isDone(row, activity: activity, isPinned: resources.sessionHistory.isStarred(id))
        return done ? .reopen : .markDone
    }

    /// Keep the selected row in To Do until another is selected.
    private func holdInToDo(_ key: String) {
        if sidebarGroupMode == .todo, selectedRowKey == key { todoHeldKey = key }
    }

    private func todoHold(for pane: PCodeSessionPane) -> String? {
        guard sidebarGroupMode == .todo else { return nil }
        let row = PCodeSidebarRow.pane(pane)
        let facts = rowFacts
        let done = facts.isDone(
            row, activity: facts.activity(for: row), isPinned: resources.sessionHistory.isStarred(pane.sessionID))
        return done ? nil : row.key
    }

    func setFolderHeight(_ height: CGFloat, maxHeight: CGFloat? = nil, for path: String) {
        let normalized = PCodePaths.normalize(path)
        let clamped = PCodeSidebarLayout.clampedFolderHeight(height, maxHeight: maxHeight)
        folderHeights.set(clamped, for: normalized)
    }

    func resetFolderHeight(for path: String) {
        folderHeights.set(nil, for: PCodePaths.normalize(path))
    }

    func effectiveSidebarWidth(in totalWidth: CGFloat) -> CGFloat {
        PCodeSidebarLayout.clampedWidth(sidebarWidth, totalWidth: totalWidth)
    }

    func resetSidebarWidth() {
        sidebarWidth = PCodeSidebarLayout.defaultWidth
    }

    /// Canonical project path for an open pane (uses `session.json`'s `project` once loaded).
    func projectPath(for pane: PCodeSessionPane) -> String {
        resources.sessionHistory.projectPath(for: pane)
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
        return projectGroupsCache.groups(paneInputs: {
            MainActor.assumeIsolated {
                panes.map { .init(pane: ObjectIdentifier($0), started: $0.sessionStartedAt,
                                  browserWaiting: $0.browserStore.hasAnyTabPaused) }
            }
        }) {
            buildProjectGroupsNow(stable: showsStableOrder, todo: sidebarGroupMode == .todo)
        }
    }

    private static func currentProfileNames() -> [UUID: String] {
        guard Thread.isMainThread else { return [:] }
        return MainActor.assumeIsolated {
            Dictionary(uniqueKeysWithValues: PCodeProfileStore.shared.profiles.map { ($0.id, $0.name) })
        }
    }

    private func buildProjectGroupsNow(stable: Bool = false, todo: Bool = false) -> [PCodeProjectGroup] {
        let profileNames = Self.currentProfileNames()
        let store = resources.sessionHistory
        let facts = rowFacts
        return PCodeProjectGroupBuilder.groups(
            panes: panes,
            projectPathForPane: { projectPath(for: $0) },
            history: todo ? store.todoHistory : stable ? store.stableHistory : store.history,
            detachedHostStatuses: detachedHostStatuses,
            pinnedFolders: store.pinnedFolders,
            hiddenFolders: store.hiddenFolders,
            starredSessionIDs: store.starredSessionIDs,
            remainingRecentCounts: todo ? store.todoRemaining : stable ? store.stableRemaining : store.remainingRecentCounts,
            sortDateForPane: { pane in pane.sortDate(saved: facts.info(for: pane)) },
            dormant: dormant.map { store.historyByID[$0.id] ?? $0 },
            activityForRow: facts.activity(for:),
            folderOrder: store.folderOrder,
            profileName: { profileNames[$0] })
    }

    /// The current project first, then known projects in this Space. The
    /// launcher still accepts any typed, dropped or browsed directory.
    var pickerCandidates: [PCodeDirectoryCandidate] {
        let currentProject = selectedPane.map { projectPath(for: $0) }
        let pinnedSet = Set(resources.sessionHistory.pinnedFolders).subtracting(resources.sessionHistory.hiddenFolders)
        let groups = projectGroups
        var seen: Set<String> = []
        var result: [PCodeDirectoryCandidate] = []
        // Saved sessions per project from the full index (the sidebar shows a slice).
        let openIDs = openSessionIDs
        var recentCounts: [String: Int] = [:]
        var recentOrder: [String] = []
        for info in resources.sessionHistory.allHistory where !openIDs.contains(info.id) && detachedHostStatuses[info.id] == nil {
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
                abbreviatedPath: PCodePaths.abbreviate(path),
                openCount: 0,
                recentCount: recentCounts[path] ?? 0,
                isCurrent: currentProject == path,
                isPinned: false,
                isRawPath: false))
        }
        let home = PCodePaths.normalize(NSHomeDirectory())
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
        resources.sessionHistory.info(for: pane)
    }

    /// Only the project launcher retargets a prompt. Sidebar + and ⌘N still open the
    /// destination's own draft, and a follow-up belongs to its existing conversation.
    var pickerDraft: PCodeComposerSession? {
        guard showingDirectoryPicker, let pane = selectedPane, pane.isBlank,
              case let composer = pane.composer, !composer.isConductor,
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
            dir = PCodePaths.normalize(directory)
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
        includeInProjectFilter(dir)
        return resources.sessionHistory.withDeferredFolderOrderSync {
            resources.sessionHistory.hiddenFolders.remove(dir)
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
            title: PCodeSidebarRowFacts.displayTitle(paneTitle: hostStatus(forSession: info.id)?.title ?? "", savedLabel: info.label),
            subtitle: info.worktreeName ?? PCodeTime.relative(info.updatedDate),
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
            subtitle: hosted.info.worktreeName ?? PCodeTime.relative(hosted.updatedDate),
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
    func displayTitle(for pane: PCodeSessionPane) -> String {
        PCodeSidebarRowFacts.displayTitle(paneTitle: pane.title, savedLabel: pane.savedLabel(saved: info(for: pane)))
    }

    func projectName(for pane: PCodeSessionPane) -> String {
        let path = projectPath(for: pane)
        let profileNames = Self.currentProfileNames()
        return PCodeProjectGroup.displayName(forPath: path, profileName: { profileNames[$0] })
    }

    func peekTarget(for pane: PCodeSessionPane) -> PCodePeekTarget {
        let saved = info(for: pane)
        if let saved, otherOwner(of: pane) != nil { return peekTarget(for: saved) }
        let title = PCodeSidebarRowFacts.displayTitle(paneTitle: pane.title, savedLabel: pane.savedLabel(saved: saved))
        let responseDate = pane.lastResponseDate(saved: saved)
        return PCodePeekTarget(
            sessionID: pane.sessionID,
            title: title,
            subtitle: PCodeSidebarRowList.sessionSubtitle(worktreeName: saved?.worktreeName ?? pane.worktreeName, updatedDate: responseDate),
            directory: pane.directory,
            turnsHint: saved?.turns,
            updatedDate: responseDate,
            isOpen: true,
            paneID: pane.id,
            info: saved)
    }

    @MainActor
    func openPeekTarget(_ target: PCodePeekTarget) {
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
            || (sessionSearch.isActive && sessionSearch.fieldFocused)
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
        let normalized = PCodePaths.normalize(path)
        if collapsedFolders.contains(normalized) {
            collapsedFolders.remove(normalized)
        } else {
            collapsedFolders.insert(normalized)
            resources.sessionHistory.resetRecentLimit(normalized)
        }
    }

    @discardableResult
    func addFolder(_ path: String) -> Bool {
        // A newly added folder may sit behind a symlink created since we last looked.
        PCodePathMemos.invalidateAll()
        let normalized = PCodePaths.normalize(path)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: normalized, isDirectory: &isDir), isDir.boolValue else { return false }
        includeInProjectFilter(normalized)
        resources.sessionHistory.withDeferredFolderOrderSync {
            if !includesProject(normalized) { addProject(normalized, toSpace: activeSpaceID) }
            resources.sessionHistory.hiddenFolders.remove(normalized)
            collapsedFolders.remove(normalized)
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
        let normalized = PCodePaths.normalize(path)
        // Or the filter would come back on its own with the folder's next session.
        setProjectFilter(projectFilter.subtracting([normalized]))
        // Matched as `PCodeProjectGroupBuilder` lists them.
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
            promoted = peek.promoteToActive(paneID: nil, sessionID: info.id)
            showingDirectoryPicker = false
        }
        guard PCode.valid(info.id, length: 1...64) else { return nil }
        let project = info.normalizedProjectPath
        var createdPane: PCodeSessionPane?
        resources.sessionHistory.withDeferredFolderOrderSync {
            // Startup reconnects sessions for every Space through the service
            // owner. Only an interactive open should expand its sidebar.
            if shouldSelect {
                resources.sessionHistory.hiddenFolders.remove(project)
                collapsedFolders.remove(project)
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
                    peekPromotion = PCodePeekPromotion(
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
        let normalizedDir = PCodePaths.normalize(directory)
        let resolvedProjectRaw: String
        if let projectPath, !projectPath.isEmpty {
            resolvedProjectRaw = projectPath
        } else {
            resolvedProjectRaw = PCodeTaskStore.resolveMainCheckout(for: normalizedDir)
        }
        let normalizedProject = PCodePaths.normalize(resolvedProjectRaw)
        let cleanTaskID = taskID.flatMap { $0.isEmpty ? nil : $0 }
        var createdPane: PCodeSessionPane?
        resources.sessionHistory.withDeferredFolderOrderSync {
            resources.sessionHistory.hiddenFolders.remove(normalizedProject)
            collapsedFolders.remove(normalizedProject)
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
    func openAlongside(_ row: PCodeSidebarRow) {
        guard selectedPane != nil else { choose(row); return }
        openAlongside(peekTarget(for: row))
    }

    func peekTarget(for row: PCodeSidebarRow) -> PCodePeekTarget {
        switch row {
        case .pane(let pane): peekTarget(for: pane)
        case .recent(let info), .dormant(let info): peekTarget(for: info)
        case .hosted(let hosted): peekTarget(for: hosted)
        }
    }

    @MainActor
    func openAlongside(_ target: PCodePeekTarget) {
        let project = target.paneID.flatMap { id in panes.first { $0.id == id } }.map { projectPath(for: $0) }
            ?? target.info?.normalizedProjectPath
        // A session from another Space can't join this one's split; opening it goes there.
        guard selectedPane != nil, project.map(includesProject) != false else { return openPeekTarget(target) }
        navigator.supersede()
        if sessionSearch.isActive { endSessionSearch(openedID: target.sessionID) }
        peek.dismiss(restoreFocus: false)
        spaceLayout.activate(.sessions)
        pendingSplit = target.sessionID
        if let paneID = target.paneID, let pane = panes.first(where: { $0.id == paneID }) {
            addSessionColumn(pane)
        } else {
            openForPeek(target, forSplit: true) { [weak self] pane in
                MainActor.assumeIsolated { self?.addSessionColumn(pane) }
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
        let freshInfo = target.sessionID.flatMap { resources.sessionHistory.historyByID[$0] } ?? target.info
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
    func wakePeekTarget(_ target: PCodePeekTarget, action: PCodePeekWakeAction) {
        openForPeek(target) { [weak self] pane in
            guard let self else { return }
            MainActor.assumeIsolated { _ = self.presentWokenPeek(pane) }
            let composer = pane.composer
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

    /// A session already in a column cannot also mount inside Peek. Use it in place.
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
            if !target.sessionSplit.contains(pane.id) {
                target.select(pane)
            } else if target.spaceLayout.focused != .sessions || !target.isShowingColumn(pane.id) {
                target.select(pane)
            }
            return target
        }
        guard sessionSplit.contains(pane.id) else {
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

    private var composerShortcutPeek: PCodePeekTarget? {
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
        guard !isGlobalBrowserFullWidth else { return }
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
        guard !isGlobalBrowserFullWidth else { return }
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
        guard !showingDirectoryPicker else { return }
        if (isConductorSplitOverlay || isConductorFocused), let composer = conductorPane?.composer {
            composer.togglePlan()
            return
        }
        guard !isGlobalBrowserFullWidth else { return }
        if let target = composerShortcutPeek, target.taskTarget == nil {
            if target.isOpen, let paneID = target.paneID,
               let composer = panes.first(where: { $0.id == paneID })?.composer,
               !composer.state.plan.isEmpty {
                peek.engage()
                composer.togglePlan()
            }
            return
        }
        selectedPane?.composer.togglePlan()
    }

    // MARK: Session Forking

    /// Build a fork target for a saved session info (dormant, hosted, or recent).
    func forkTarget(for info: PCodeSessionInfo) -> PCodeForkTarget {
        let host = hostStatus(forSession: info.id)
        let title = PCodeSidebarRowFacts.displayTitle(paneTitle: host?.title ?? "", savedLabel: info.label)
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
        guard let info = target.info ?? target.sessionID.flatMap({ resources.sessionHistory.historyByID[$0] }) else {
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
            pane.composer.showToast("Nothing to fork yet: send a message first.")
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
        let project = PCodePaths.normalize(target.projectPath)
        var createdPane: PCodeSessionPane?
        resources.sessionHistory.withDeferredFolderOrderSync {
            resources.sessionHistory.hiddenFolders.remove(project)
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
            } else {
                selectedPane?.composer.showToast("Forked in background — check the sidebar.")
            }
            createdPane = pane
        }
        return createdPane
    }

    // MARK: Tasks & Board

    var effectiveBoardProjectPath: String {
        if let explicit = boardProjectPath, !explicit.isEmpty, includesProject(explicit) {
            return PCodePaths.normalize(explicit)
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
        resources.taskBoard.watch(projects: projects, boards: explicit)
    }

    /// Tasks with a session pane open in `projectPath`, even before the host binds the session.
    /// Terminal panes have no composer, so `launchedTaskID` covers them.
    func startingTaskIDs(in projectPath: String) -> Set<String> {
        let normalized = PCodePaths.normalize(projectPath)
        var ids = Set<String>()
        for pane in panes where self.projectPath(for: pane) == normalized {
            if let id = pane.launchedTaskID { ids.insert(id) }
            if let id = pane.composer.pendingTaskID { ids.insert(id) }
        }
        return ids
    }

    // MARK: Scheduled prompts

    func isScheduleGroupCollapsed(_ projectPath: String) -> Bool {
        collapsedScheduleFolders.contains(PCodePaths.normalize(projectPath))
    }

    func toggleScheduleGroupCollapsed(_ projectPath: String) {
        let normalized = PCodePaths.normalize(projectPath)
        if collapsedScheduleFolders.remove(normalized) == nil {
            collapsedScheduleFolders.insert(normalized)
        }
    }

    /// Open the sheet for a new schedule in `projectPath`; `session` makes it one that
    /// sends its prompt to that existing session.
    func presentNewSchedule(projectPath: String, session: (id: String, title: String)? = nil) {
        let normalized = PCodePaths.normalize(projectPath)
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
                selectedPane?.composer.showToast("Check-in session not found.")
            }
            return
        }
        let title = schedule.sessionID.isEmpty ? "" : (savedSession(schedule.sessionID)?.label ?? "")
        editingSchedule = PCodeScheduleEditTarget(
            projectPath: PCodePaths.normalize(projectPath), schedule: schedule,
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
        presentNewSchedule(projectPath: project, session: (id, rowFacts.displayTitle(for: row)))
    }

    /// A saved (not archived) session by ID.
    func savedSession(_ sessionID: String) -> PCodeSessionInfo? {
        sessionID.isEmpty ? nil : resources.sessionHistory.historyByID[sessionID]
    }

    /// A one-word schedule command from a row's menu: `pause`, `resume`, `delete`, or `run` (now).
    func scheduleAction(_ verb: String, schedule: PCodeSchedule, projectPath: String) {
        let project = PCodePaths.normalize(projectPath)
        var arguments = ["schedules", verb, schedule.id]
        if verb == "run" { arguments.append("--detach") }
        resources.taskBoard.runScheduleCommand(arguments + ["-C", project], projectPath: project) { [weak self] status, output in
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
        !expandedBacklogFolders.contains(PCodePaths.normalize(projectPath))
    }

    func toggleBacklogCollapsed(_ projectPath: String) {
        let normalized = PCodePaths.normalize(projectPath)
        if expandedBacklogFolders.remove(normalized) != nil {
            return
        }
        expandedBacklogFolders.insert(normalized)
    }

    func toggleBoard(for projectPath: String? = nil) {
        if showingBoard {
            if let projectPath, PCodePaths.normalize(projectPath) != effectiveBoardProjectPath {
                openBoard(for: projectPath)
            } else {
                closeBoard()
            }
        } else {
            openBoard(for: projectPath ?? effectiveBoardProjectPath)
        }
    }

    func openBoard(for projectPath: String) {
        let normalized = PCodePaths.normalize(projectPath)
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
        if showingBoard && MainActor.assumeIsolated({ PCodeTaskBoardVisibility.shared.enabled }) {
            leaveNavigationLocation()
        }
        spaceLayout.remove(.board)
    }

    func openQuickAddTask(for projectPath: String? = nil) {
        let target = projectPath.map(PCodePaths.normalize) ?? effectiveBoardProjectPath
        let resolved = target.isEmpty ? PCodePaths.normalize(NSHomeDirectory()) : target
        quickAddProjectPath = resolved
        showingQuickAddTask = true
    }

    func setTaskDone(_ done: Bool, id: String, projectPath: String) {
        let normalized = PCodePaths.normalize(projectPath)
        guard let saved = try? PCodeTaskStore.setDone(done, id: id, projectPath: normalized) else { return }
        var decisions = PCodeBoardDecision.load(normalized)
        forgetWork(saved.sessionID)
        decisions["task:\(id)"] = done || saved.sessionID.isEmpty ? nil : PCodeBoardDecision(sessionID: saved.sessionID, date: Date(), reason: "")
        saveBoardDecisions(decisions, project: normalized)
        if done {
            closeUnboundLaunchPanes(forTaskID: id, projectPath: normalized)
        }
        resources.taskBoard.reloadTasks(projectPath: normalized)
    }

    func deleteTask(id: String, projectPath: String) {
        let normalized = PCodePaths.normalize(projectPath)
        PCodeTaskStore.delete(id: id, projectPath: normalized)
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

    func moveTask(id: String, projectPath: String, to column: PCodeTaskColumn) {
        let normalized = PCodePaths.normalize(projectPath)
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
        _ task: PCodeTask,
        projectPath: String,
        switchToSession: Bool = true,
        addingPrompt: String = ""
    ) -> PCodeSessionPane? {
        let normalized = PCodePaths.normalize(projectPath)
        // Re-read from disk so we never double-start a card that was already claimed or started.
        var latest = PCodeTaskStore.get(id: task.id, projectPath: normalized) ?? task
        let blockers = PCodeTaskBoard.activeBlockers(for: latest, in: resources.taskBoard.taskPrerequisites(for: normalized))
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
        if PCodeTaskStore.isClaimed(id: latest.id, projectPath: normalized) {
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
        collapsedFolders.remove(normalized)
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
        withAnimation(PCodeSidebarMotion.taskLaunchAnimation) {
            panes.insert(pane, at: 0)
        }
        // Drop the shared id once the glide has landed. No redraw needed: the next render
        // (e.g. a section move) reads the cleared value.
        DispatchQueue.main.asyncAfter(deadline: .now() + PCodeMotion.scaled(0.5)) { [weak pane] in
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

    func takeTask(_ task: PCodeTask, in pane: PCodeSessionPane) {
        let project = projectPath(for: pane)
        let latest = PCodeTaskStore.get(id: task.id, projectPath: project) ?? task
        let blockers = PCodeTaskBoard.activeBlockers(for: latest, in: resources.taskBoard.taskPrerequisites(for: project))
        guard blockers.isEmpty else {
            pane.composer.showToast("Blocked by: \(blockers.map(\.title).joined(separator: ", "))")
            return
        }
        guard latest.sessionID.isEmpty, !latest.done else {
            pane.composer.showToast("Task \(latest.id) is already started or done.")
            return
        }
        if PCodeTaskStore.isClaimed(id: latest.id, projectPath: project) {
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
    func openSessionByID(_ sessionID: String) -> PCodeSessionPane? {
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

    func canRetryBoardCard(_ card: PCodeBoardCard) -> Bool {
        guard let pane = pane(forBoardCard: card) else { return false }
        return PCodeTaskBoard.canRetry(card, connection: pane.composer.connection)
    }

    func retryBoardCard(_ card: PCodeBoardCard) {
        guard canRetryBoardCard(card),
              let pane = pane(forBoardCard: card) else { return }
        pane.composer.triggerManualReopen()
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
        for (project, tasks) in resources.taskBoard.tasksByProject {
            let linked = tasks.filter { $0.sessionID == sessionID && !$0.archived && $0.done }
            guard !linked.isEmpty else { continue }
            var decisions = PCodeBoardDecision.load(project)
            for task in linked {
                let key = "task:\(task.id)"
                guard let decision = decisions[key], decision.sessionID == sessionID, !decision.reason.isEmpty,
                      resources.taskBoard.updateBoardTask(task, done: false, project: project) else { continue }
                decisions.removeValue(forKey: key)
                saveBoardDecisions(decisions, project: project)
            }
        }
    }

    func saveBoardDecisions(_ decisions: [String: PCodeBoardDecision], project: String) {
        guard PCodeBoardDecision.save(decisions, project: project) else { return }
        // Through the store, so a board open in another window redraws too.
        resources.taskBoard.objectWillChange.send()
    }

    func setSessionDone(_ done: Bool, card: PCodeBoardCard, project: String) {
        guard let sid = card.sessionID, card.task == nil else { return }
        var decisions = PCodeBoardDecision.load(project)
        forgetWork(sid)
        decisions[card.id] = PCodeBoardDecision(sessionID: sid, date: Date(), reason: done ? "Marked done" : "")
        saveBoardDecisions(decisions, project: project)
    }

    private func boardSessionSnapshot(
        for pane: PCodeSessionPane,
        sessionID: String,
        activity: PCodeSessionPane.Activity,
        resolution: PCodeSidebarStatus.Resolution
    ) -> PCodeBoardSessionSnapshot {
        let saved = info(for: pane)
        let plan = pane.composer.state.plan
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
            attention: sessionID.isEmpty ? nil : resources.attention.event(for: sessionID),
            runningCommands: resolution.runningCommands
        )
    }

    func boardColumns(for projectPath: String) -> [PCodeTaskColumn: [PCodeBoardCard]] {
        let normalized = PCodePaths.normalize(projectPath)
        guard !normalized.isEmpty else {
            return Dictionary(uniqueKeysWithValues: PCodeTaskColumn.allCases.map { ($0, []) })
        }
        let projectTasks = resources.taskBoard.tasks(for: normalized)
        var snapshots: [PCodeBoardSessionSnapshot] = []
        var launchingSessions: [String: PCodeBoardSessionSnapshot] = [:]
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
                let activity = PCodeTaskBoard.launchingActivity(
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
                    attention: resources.attention.event(for: hosted.info.id),
                    runningCommands: resolution.runningCommands
                ))
            }
            // To Do lists more sessions than the other views; the Board keeps to theirs.
            let shared = sidebarGroupMode == .todo ? Set(resources.sessionHistory.history.map(\.id)) : nil
            for saved in group.recentSessions where shared?.contains(saved.id) != false
                && seenSessionIDs.insert(saved.id).inserted {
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
                    attention: resources.attention.event(for: saved.id),
                    runningCommands: resolution.runningCommands
                ))
            }
        }

        let decisions = PCodeBoardDecision.load(normalized)
        let tracked = resources.taskBoard.trackedWorkIndex.board[normalized] ?? [:]
        let referencedIDs = Set(projectTasks.map(\.sessionID).filter { !$0.isEmpty })
            .union(decisions.values.map(\.sessionID)).union(tracked.keys)
        for sid in referencedIDs where seenSessionIDs.insert(sid).inserted {
            if let saved = resources.sessionHistory.historyByID[sid] ?? resources.sessionHistory.allHistory.first(where: { $0.id == sid }) {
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
                    attention: resources.attention.event(for: saved.id),
                    runningCommands: resolution.runningCommands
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

    // MARK: Sidebar actions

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
            open(resources.sessionHistory.historyByID[sessionID] ?? info)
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
               Date().timeIntervalSince(resources.sessionHistory.lastHistoryReload) >= Self.historyReconcileInterval {
                reloadHistory()
            }
        }
        // Occlusion is a property of the live surface, not the window which
        // delivered this notification. Include the other visible windows too.
        let visibleWindows = presentations.filter { $0.windowVisibility.onScreen }
        let visibleIDs = Set(visibleWindows.flatMap { workspace -> [UUID] in
            var ids = [workspace.peek.target?.paneID]
            if workspace.spaceLayout.visible.contains(.sessions) {
                ids += [workspace.selected] + workspace.visibleSessionColumns.map(\.paneID)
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

    /// The session area's size, measured by the view.
    var detailSize: CGSize = .zero

    private func adopt(_ pane: PCodeSessionPane) {
        // The creating presentation may disappear before the first turn. Bind
        // callbacks to the long-lived owner and resolve UI targets at delivery.
        if let sharedOwner { return sharedOwner.adopt(pane) }
        MainActor.assumeIsolated {
            pane.filesStore.willNavigate = { [weak self, weak pane] destination in
                guard let pane, let self = self?.presentation(for: pane), !self.showingBoard else { return }
                if self.selectedPane !== pane, self.sessionSplit.contains(pane.id) {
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
        let initialKey = PCodeUnread.key(sessionID: pane.sessionID, paneID: pane.id)
        let initialActivity = rowFacts.activity(for: .pane(pane))
        resources.sessionHistory.activityTracker.record(key: initialKey, activity: initialActivity)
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
                let key = PCodeUnread.key(sessionID: pane.sessionID, paneID: pane.id)
                let resolved = self.rowFacts.activity(for: .pane(pane))
                self.resources.sessionHistory.activityTracker.record(key: key, activity: resolved)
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
        pane.composer.onUserSubmit = { [weak self, weak pane] isPrompt in
            guard let pane, let self = self?.presentation(for: pane) else { return }
            let key = PCodeUnread.key(sessionID: pane.sessionID, paneID: pane.id)
            if self.statusGroupSticky?.key == key {
                self.statusGroupSticky = nil
            }
            // Work resumes here, even if this turn is stopped before it counts. Commands such
            // as `/rename` aren't work. Peek may be what sent it, so leave Peek open.
            if isPrompt {
                self.holdInToDo(key)
                if let id = pane.sessionID, self.resources.sessionHistory.doneMarks[id]?.done == true {
                    self.resources.sessionHistory.setDone(false, sessionID: id)
                }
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

    private func markUnseen(_ pane: PCodeSessionPane) {
        if !pane.unseen {
            pane.unseen = true
            objectWillChange.send()  // collapsed folder headers
        }
        if let id = pane.sessionID { resources.readState.responseUnseen(id) }
        if pane.id == selected { captureSelectedPosition() }
    }

    private func markSeen(_ pane: PCodeSessionPane) {
        let notificationWatcher = resources.attention.notificationWatcher
        if let id = pane.sessionID, notificationWatcher.isViewingSession?(id) == true {
            MainActor.assumeIsolated { notificationWatcher.acknowledge(sessionID: id) }
        }
        if pane.unseen {
            pane.unseen = false
            objectWillChange.send()
        }
        if let id = pane.sessionID {
            resources.readState.markRead(
                id, savedTurns: resources.sessionHistory.historyByID[id]?.turns, liveHost: allHostStatuses[id] ?? pane.hostStatus)
        }
    }

    /// pcode switched the pane to another session (`/resume`, `/new`, or its
    /// first report): carry an unseen response over to the new ID.
    private func sessionIDChanged(_ pane: PCodeSessionPane, from old: String?) {
        guard old != pane.sessionID else { return }
        let readState = resources.readState
        if let id = pane.sessionID { readState.startCounting(id, from: resources.sessionHistory.historyByID[id]?.turns ?? 0) }
        let oldKey = PCodeUnread.key(sessionID: old, paneID: pane.id)
        let newKey = PCodeUnread.key(sessionID: pane.sessionID, paneID: pane.id)
        if old == nil {
            // First session ID binding for a newly created pane (`p:<uuid> -> s:<id>`).
            if let id = pane.sessionID, !pane.resuming,
               resources.sessionHistory.historyByID[id] == nil || (resources.sessionHistory.historyByID[id]?.createdDate ?? .distantPast) >= pane.sessionStartedAt {
                resources.sessionHistory.stableSessionOrder.bindDraft(pane.sessionStartedAt, to: id)
            }
            resources.sessionHistory.activityTracker.remap(from: oldKey, to: newKey)
            if let sticky = unreadFilterSticky, sticky == oldKey {
                unreadFilterSticky = newKey
            }
            if statusGroupSticky?.key == oldKey { statusGroupSticky?.key = newKey }
            if todoHeldKey == oldKey { todoHeldKey = newKey }
        } else {
            // Switching sessions in-place (`/resume`, `/new`): do not carry over old session pins.
            if unreadFilterSticky == oldKey { unreadFilterSticky = nil }
            if statusGroupSticky?.key == oldKey { statusGroupSticky = nil }
            if todoHeldKey == oldKey { todoHeldKey = nil }
        }
        resources.sessionHistory.publish()  // The open set changed without `panes` changing.
        // Recompute sidebar grouping/sorting even when `history` itself didn't change.
        objectWillChange.send()
        // A response that ended before the new ID arrived belongs to it, not the old one.
        let carried = pane.unseen && (old.map { readState.unseenIDs.contains($0) } ?? true)
        if let old, carried { readState.forgetUnread(old) }
        if carried || pane.sessionID.map(readState.unseenIDs.contains) == true {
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
        let facts = rowFacts
        return PCodeSidebarGrouping.sticky(
            forSelectedKey: row.key, isDraft: pane.isBlank, activity: facts.activity(for: row),
            runningCommands: facts.runningCommands(for: row),
            waitingSince: facts.activityTracker.waitingSince[row.key], finishedAt: facts.responseDate(for: row),
            runningSince: facts.activityTracker.runningSince[row.key], recencyDate: facts.recencyDate(for: row),
            workStatus: row.sessionID.flatMap { reviewItems[$0]?.snapshot.status },
            isUnread: facts.isUnread(row), inProject: sidebarGroupMode == .project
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
           let position = pane.sessionID.flatMap(resources.readState.lastSeenPosition) {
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
        let notificationWatcher = resources.attention.notificationWatcher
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
                  PCodeUnread.dwellElapsed(viewedSince: self.viewedSince, now: Date()) else { return }
            self.viewedSince = nil
            if pane.unseen {
                self.markSeen(pane)
            } else if let id = pane.sessionID, notificationWatcher.isViewingSession?(id) == true {
                MainActor.assumeIsolated { notificationWatcher.acknowledge(sessionID: id) }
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
        resources.readState.recordLastSeen(PCodeNewDivider.Position(
            prompts: prompts, complete: pane.activity != .running && pane.activity != .waiting), for: id)
    }

    /// Context menu or shortcut: mark a session unread or read, whatever kind of row shows it.
    func setUnread(_ unread: Bool, row: PCodeSidebarRow) {
        if let sid = row.sessionID {
            peek.clearHover(sessionID: sid)
        }
        if !unread, let id = row.sessionID {
            MainActor.assumeIsolated { resources.attention.notificationWatcher.acknowledge(sessionID: id) }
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
            resources.readState.markUnread(id)
        } else {
            let liveHost: PCodeHostStatus?
            if case .hosted(let hosted) = row {
                liveHost = allHostStatuses[id] ?? hosted.host
            } else {
                liveHost = allHostStatuses[id]
            }
            resources.readState.markRead(
                id, savedTurns: resources.sessionHistory.historyByID[id]?.turns, liveHost: liveHost, rowTurns: row.sessionTurns ?? 0)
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

    /// What every sidebar row is resolved from, as it stands now.
    var rowFacts: PCodeSidebarRowFacts {
        let history = resources.sessionHistory
        return PCodeSidebarRowFacts(
            panes: panes,
            historyByID: history.historyByID,
            hosts: allHostStatuses,
            lockedRunningIDs: history.lockedRunningIDs,
            acknowledgedFailures: resources.readState.acknowledgedFailures,
            attention: resources.attention.bySession,
            unseenIDs: resources.readState.unseenIDs,
            reviewItems: reviewItems,
            activityTracker: history.activityTracker,
            doneMarks: history.doneMarks,
            doneAfterDays: history.doneAfterDays)
    }

    /// Clear or restore a session's error state (context menu or inline Dismiss button).
    func setErrorAcknowledged(_ acknowledged: Bool, row: PCodeSidebarRow) {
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
                    if let token = PCodeSidebarStatus.currentFailureToken(host: host, info: resources.sessionHistory.historyByID[id]) {
                        resources.readState.acknowledgeFailure(id, token: token)
                    }
                } else {
                    resources.readState.clearAcknowledgedFailure(id)
                }
            }
            if acknowledged { pruneExpandedActiveForkParents() }
            objectWillChange.send()
            return
        }
        guard let id = row.sessionID else { return }
        if acknowledged {
            let host = allHostStatuses[id]
            if let token = PCodeSidebarStatus.currentFailureToken(host: host, info: resources.sessionHistory.historyByID[id]) {
                resources.readState.acknowledgeFailure(id, token: token)
            }
            pruneExpandedActiveForkParents()
        } else {
            resources.readState.clearAcknowledgedFailure(id)
        }
        objectWillChange.send()
    }

    /// Forget any persisted error acknowledgment for `pane`'s session when a new turn starts or the user submits.
    private func clearAcknowledgedFailure(for pane: PCodeSessionPane) {
        pane.paneErrorDismissed = false
        if let id = pane.sessionID, resources.readState.acknowledgedFailures[id] != nil {
            resources.readState.clearAcknowledgedFailure(id)
        }
    }

    /// A temporary view filter, never applied to discovery, counts or other sidebar modes.
    @Published var hideInactiveProjects = false

    /// The projects the sidebar is limited to, in every view; empty shows them all.
    /// Not kept across launches. Change it with `setProjectFilter`.
    @Published var projectFilter: Set<String> = []

    /// `projectFilter` without projects no longer listed (hidden, or moved to another
    /// Space), so a filter can't leave the sidebar empty with nothing to untick.
    var activeProjectFilter: Set<String> {
        projectFilter.isEmpty ? [] : projectFilter.intersection(projectGroups.map(\.path))
    }

    func setProjectFilter(_ paths: Set<String>) {
        guard projectFilter != paths else { return }
        peek.clearHoverAndUnpinned()
        projectFilter = paths
        // Older sessions page across the projects shown.
        if sidebarHistoryLimit > 0 { resources.sessionHistory.publishPages() }
    }

    /// Widen an active filter to a project the user just added or started a session in,
    /// so what they asked for shows up.
    private func includeInProjectFilter(_ path: String) {
        if !activeProjectFilter.isEmpty { setProjectFilter(projectFilter.union([path])) }
    }

    /// The projects every sidebar view draws its rows from.
    var filteredProjectGroups: [PCodeProjectGroup] {
        let filter = activeProjectFilter
        return filter.isEmpty ? projectGroups : projectGroups.filter { filter.contains($0.path) }
    }

    /// How many sessions Unread Only would list.
    var sidebarUnreadCount: Int {
        guard !activeProjectFilter.isEmpty else { return unreadCount }
        return filteredProjectGroups.reduce(0) { $0 + $1.unreadCount(resources.readState.unseenIDs) }
    }

    var sidebarProjectGroups: [PCodeProjectGroup] {
        let groups = filteredProjectGroups
        guard hideInactiveProjects else { return groups }
        let pinned = Set(resources.sessionHistory.pinnedFolders)
        return groups.filter { group in
            pinned.contains(group.path) || group.hasWorkspaceContent(unseen: resources.readState.unseenIDs) { id in
                reviewItems[id]?.snapshot.status.needsAction == true
            }
        }
    }

    /// Every session row, in sidebar order (as the current Group By lays them out).
    var sidebarRows: [PCodeSidebarRow] {
        switch sidebarGroupMode {
        case .status, .todo:
            return flatSidebarSections().flatMap { $0.entries.map(\.row) }
        case .none:
            return ungroupedSidebarRows.map(\.row)
        case .project:
            return sidebarProjectGroups.flatMap { group in
                folderDisplayItems(for: group, collapsedParents: []).compactMap { $0.rowEntry?.row }
            }
        }
    }

    /// Group By None: every session across all folders, drafts first, then most recent first.
    var ungroupedSidebarRows: [PCodeSidebarRowList.FolderRow] {
        PCodeSidebarRowList.ungrouped(filteredProjectGroups, facts: rowFacts)
    }

    /// The Status or To Do sections across all projects, before disclosure and history limits.
    func flatSidebarSections() -> [PCodeSidebarRowList.FlatSection] {
        if sidebarGroupMode == .todo {
            return PCodeSidebarRowList.todoSections(
                filteredProjectGroups, facts: rowFacts, sticky: statusGroupSticky, heldKey: todoHeldKey)
        }
        return PCodeSidebarRowList.flatSections(filteredProjectGroups, facts: rowFacts, sticky: statusGroupSticky)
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
        let facts = rowFacts
        var current: String? = sessionID
        var seen: Set<String> = []
        while let sid = current, !sid.isEmpty, seen.insert(sid).inserted {
            expandedActiveForkParents.insert(sid)
            current = facts.forkedFrom(sessionID: sid)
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
        let facts = rowFacts
        var activeSectionSessionIDs: Set<String> = []
        for group in projectGroups {
            let rows = group.visualRows
            let sections = PCodeSidebarRowList.familySections(
                for: group, rows: rows, facts: facts, sticky: statusGroupSticky)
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

    /// Expand any collapsed ancestor fork parents so `sessionID` is visible in the sidebar.
    func revealFork(sessionID: String?) {
        guard !collapsedForkParents.isEmpty, var current = sessionID, !current.isEmpty else { return }
        let facts = rowFacts
        var seen: Set<String> = []
        while seen.insert(current).inserted {
            guard let parent = facts.forkedFrom(sessionID: current), !parent.isEmpty else { break }
            collapsedForkParents.remove(parent)
            current = parent
        }
    }

    /// Visual display items for `group` as this window lays it out. `collapsedParents`
    /// overrides the forks collapsed here, and then lists quiet forks in full.
    func folderDisplayItems(
        for group: PCodeProjectGroup,
        collapsedParents: Set<String>? = nil
    ) -> [PCodeSidebarFolderItem] {
        PCodeSidebarRowList.folderItems(
            for: group, facts: rowFacts, order: resources.sessionHistory.stableSessionOrder,
            layout: .init(
                sortMode: sidebarSortMode,
                collapsedParents: collapsedParents ?? collapsedForkParents,
                expandedActiveParents: expandedActiveForkParents,
                foldsQuietForks: collapsedParents == nil,
                selectedKey: selectedRowKey,
                sticky: statusGroupSticky))
    }

    /// How many sessions have an unread response.
    var unreadCount: Int {
        let store = resources.sessionHistory
        return PCodeSidebarRowList.countUnread(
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

    /// The unread filter's flat list: unread rows from every folder, newest finished
    /// response first, with the folder each belongs to.
    var unreadFilterRows: [PCodeSidebarRowList.FolderRow] {
        PCodeSidebarRowList.unread(filteredProjectGroups, facts: rowFacts, sticky: unreadFilterSticky)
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
        navigator.supersede()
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
        guard !sessionSearch.isActive else { return sessionSearch.focus() }
        peek.dismiss(restoreFocus: false)
        let origin = PCodeSessionSearchModel.Origin(
            responder: window?.firstResponder as? NSView, surface: spaceLayout.focused)
        let roots: Set<String>? = activeSpace.projectScope == .all ? nil
            : Set(resources.sessionHistory.allHistory.map(\.normalizedProjectPath)).filter(includesProject).union(projectGroups.map(\.path))
        sessionSearch.begin(projectPath: (projectPath ?? selectedPane.map { self.projectPath(for: $0) }).map(PCodePaths.normalize),
                            spaceID: activeSpaceID, projects: roots, explicitProject: projectPath != nil,
                            origin: origin)
    }

    /// Close session search. It remembers its query and selected row (`openedID` when a
    /// result was clicked open), so reopening it returns to the same match.
    @MainActor
    func endSessionSearch(openedID: String? = nil) {
        guard sessionSearch.isActive else { return }
        // A matching result will promote the Peek in `select`; Done, a browser
        // result or a different session must not leave a preview behind.
        if openedID == nil || peek.target?.sessionID != openedID { peek.dismiss(restoreFocus: false) }
        let shown = sessionSearch.rows(sessions: resources.sessionHistory.allHistory, tabs: browserRegistry.entries).targets
        let origin = sessionSearch.end(targetIDs: shown.map(\.id), openedID: openedID)
        sidebar.scheduleHideIfPointerOutside()
        // The opened result or an editor the user moved into owns focus now.
        guard openedID == nil, spaceLayout.focused == origin?.surface,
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
    func peekSearchResult(sessionID: String, match: PCodeSearchMatch? = nil) -> Bool {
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
    func searchPeekTarget(sessionID: String, match: PCodeSearchMatch?) -> PCodePeekTarget? {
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
        let panel = PCodeSidebarLayout.searchWidth(effectiveSidebarWidth(in: width), totalWidth: width)
        return PCodePeekOverlay.searchLayout(totalWidth: width, panelWidth: panel).leading > 0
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
    func peekSession(_ pane: PCodeSessionPane) -> Bool {
        guard let target = peekTarget(preferringLive: pane) else {
            peek.dismiss()
            return false
        }
        peek.peekFromMenu(target)
        return true
    }

    @MainActor
    private func peekTarget(preferringLive pane: PCodeSessionPane) -> PCodePeekTarget? {
        if !sessionSplit.contains(pane.id), otherOwner(of: pane) == nil { return peekTarget(for: pane) }
        return info(for: pane).map { peekTarget(for: $0) }
    }

    /// Open a search result, at `match` when given, and close the search.
    @MainActor
    func openSearchResult(sessionID: String, match: PCodeSearchMatch?) {
        let reveal: @MainActor (PCodeSessionInfo) -> Void = { [weak self] info in
            guard let source = self else { return }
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
    private func presentSearchResult(_ info: PCodeSessionInfo, match: PCodeSearchMatch?) {
        if let match, let current = self.selectedPane, current.sessionID == info.id, !self.showingBoard,
           current.navigationPosition?() != .turn(match.turnID, offset: -12) {
            self.leaveNavigationLocation()
        }
        guard let pane = self.open(info), let match else { return }
        // By now `select` has activated Sessions, but SwiftUI may still be reporting
        // the *previous* space's bounds.
        var width = self.proposedSessionsWidth(in: self.spaceLayout)
        if self.conductor.isDockedVisible,
           PCodeConductorLayout.shouldUseOverlay(totalWidth: width) {
            self.dismissConductor(recordHistory: false)
        }
        width = self.sessionColumnWidth(of: pane.id, in: width)
        pane.uncoverSearchResult(width: width)
        // After the selection settles, so a pane already loaded scrolls now.
        let generation = self.navigator.generation
        DispatchQueue.main.async { [weak self, weak pane] in
            guard let self, self.navigator.generation == generation, self.selectedPane === pane else { return }
            pane?.revealMatch(match)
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
            leaving.newDividerPosition = nil
        }
        if changing {
            // Unread as it is opened: the transcript marks where the new part starts.
            pane.newDividerPosition = pane.unseen
                ? pane.sessionID.flatMap(resources.readState.lastSeenPosition)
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
           PCodeBlankPane.shouldDiscardOnDeselect(
               isBlank: previous.isBlank,
               hasDraft: previous.hasDraft,
               hasShell: previous.shell != nil,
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
    func requestClose(_ pane: PCodeSessionPane) {
        close(pane)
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
        // In a split, closing the focused session moves on to the column beside it.
        let neighbourID = sessionSplit.remove(pane.id)
        peek.clearHover(paneID: pane.id)
        resources.taskBoard.forgetTakenTasks(paneID: pane.id)
        if statusGroupSticky?.key == PCodeUnread.key(sessionID: pane.sessionID, paneID: pane.id) {
            statusGroupSticky = nil
        }
        guard let index = panes.firstIndex(where: { $0 === pane }) else { return }
        if selected == pane.id {
            recordLastSeen(pane)
            cancelDwell()
        }
        panes.remove(at: index)
        if terminals.pinnedID == pane.id { terminals.pinnedID = nil }
        PCodeParkedTranscripts.shared.remove(pane)
        let shouldStopHost = stopHost && !restarting
        let hostID = pane.hostID ?? pane.lastHostID ?? pane.hostStatus?.hostID ?? pane.launchHostID
        let sessionID = pane.sessionID
        for shell in pane.shells { PCode.retire(shell) }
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
                    statusGroupSticky = statusPosition(for: fallback)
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

    /// The pane whose bottom shell `surface` is.
    func pane(for surface: Ghostty.SurfaceView) -> PCodeSessionPane? {
        panes.first { $0.surfaces.contains { $0 === surface } }
    }

    func toggleInspector() {
        guard !showingDirectoryPicker else { return }
        if showingGlobalBrowser && !globalBrowser.isPoppedOut {
            MainActor.assumeIsolated { dismissGlobalBrowser() }
            return
        }
        guard let pane = selectedPane else { return }
        MainActor.assumeIsolated {
            if conductor.isDockedVisible {
                dismissConductor()
                // If Inspector was already open (just suppressed by docked Conductor),
                // dismissing Conductor reveals it without toggling it back off.
                if !pane.inspectorState.isOpen {
                    pane.inspectorState.toggle()
                }
                return
            }
            // Likewise an open inspector hidden behind `/btw`: ⌘I brings it back.
            if pane.inspectorState.isOpen, pane.composer.btwDrawer.isOpen == true {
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
        if showingGlobalBrowser && !globalBrowser.isPoppedOut {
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
        if showingGlobalBrowser && !globalBrowser.isPoppedOut {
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
        terminals.ensureShell(for: pane)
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
        terminals.pinnedID = nil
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
        terminals.ensureShell(for: pane)
        terminals.pinnedID = (pane === selectedPane ? nil : pane.id)
        spaceLayout.undockTerminal()
        syncOcclusion()
    }

    private func finishClosingTerminalSpace() {
        terminals.pinnedID = nil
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

    private func makePane(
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
            let home = PCodePaths.normalize(NSHomeDirectory())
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
            draftSource: resolvedDir == directory ? draftSource : nil
        )
    }

    /// A session pane: no terminal; the host is spawned headless and the composer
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
            ?? sessionID.flatMap { resources.sessionHistory.historyByID[$0] }
            ?? fork.flatMap { resources.sessionHistory.historyByID[$0.sourceSessionID] }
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
                seed.servedModel = ""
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

    /// Every live Ghostty terminal surface owned by the workspace (shells and their overlays).
    private var allLiveSurfaces: [Ghostty.SurfaceView] {
        var result = panes.flatMap(\.surfaces)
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

    private func lastShellTabClosed(in pane: PCodeSessionPane, hadFocus: Bool) {
        if terminalPane === pane {
            spaceLayout.remove(.terminal)
            terminals.pinnedID = nil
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

extension PCodeWorkspace: PCodeSidebarAutoHideHost {
    var sidebarHideBlocked: Bool { MainActor.assumeIsolated { sessionSearch.isActive || PCodeQuickKeys.shared.isJumping(in: self) } || peek.isShowing }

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
        let taskBoard = PCodeTaskBoardStore()
        let readState = PCodeReadStateStore()
        let attention = PCodeSessionAttentionStore()
        let sessionHistory = PCodeHistoryStore()
        private var storeSubscriptions: Set<AnyCancellable> = []

        /// Views still observe the whole workspace, so a store's change reaches them through here.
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
        @Published var detachedHostStatuses: [String: PCodeHostStatus] = [:]
        // Also reaches a detached service owner, absent from activePresentations.
        let groupInputsChanged = PassthroughSubject<Void, Never>()
        var allHostStatuses: [String: PCodeHostStatus] = [:]
        /// `allHostStatuses` is from a finished scan, not just empty at launch.
        var hostsKnown = false
        let workMonitor = PCodeWorkMonitor()
        @Published var reviewItems: [String: PCodeReviewItem] = [:]
        let paneTitles = PCodePaneTitleSignal()
        let usageStore = PCodeUsageStore(routing: { .shared })
        var actionableReviewIDs: Set<String> = []
        var restoring = false
        var hasRestored = false
        /// Sessions this app hibernated, by the pid of the host still letting go of each.
        var releasing: [String: Int32] = [:]
        var restarting = false
    }
}
