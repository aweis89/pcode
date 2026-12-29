import Combine
import Foundation

/// One window's session list: how it is grouped, sorted, filtered and paged, what is
/// folded, which row is held in place, and the project groups and rows that come of it.
/// The panel around the list (its width and auto-hiding) is `SidebarAutoHide`.
///
/// Its `objectWillChange` also fires when the window's selection or Space changes, which
/// the rows are built from too, so a view observing this and the shared resources sees
/// everything the list draws.
final class SidebarStore: ObservableObject {
    private let history: HistoryStore
    private let readState: ReadStateStore

    // What the list needs from its window, which sets these.
    var rowFacts: () -> SidebarRowFacts = { .init() }
    var dormant: () -> [SessionInfo] = { [] }
    var detachedHosts: () -> [String: HostStatus] = { [:] }
    /// Whether a finished scan has said which sessions have hosts.
    var hostsKnown: () -> Bool = { false }
    var selectedPane: () -> SessionPane? = { nil }
    /// The window's Space; nil shows every project.
    var currentSpace: () -> Space? = { nil }
    /// Unread responses in every project, for when no filter narrows them.
    var unreadCount: () -> Int = { 0 }
    /// The rows are about to move under the pointer, so SwiftUI may never send hover(false).
    var rowsWillMove: () -> Void = {}

    init(history: HistoryStore, readState: ReadStateStore) {
        self.history = history
        self.readState = readState
        projectGroupsCache.observe($groupMode.dropFirst())
        projectGroupsCache.observe($sortMode.dropFirst())
    }

    // MARK: Group and sort

    private static let sortModeKey = "PCodeWorkspaceSidebarSortMode"
    /// Named for the old Flat List / Project Folders setting; `SidebarGroupMode` keeps its values.
    private static let groupModeKey = "PCodeWorkspaceSidebarLayoutMode"

    /// How the sidebar groups sessions: status sections (default), what is left to do, project
    /// folders, or none.
    @Published var groupMode: SidebarGroupMode = {
        if let raw = UserDefaults.standard.string(forKey: SidebarStore.groupModeKey),
           let parsed = SidebarGroupMode(rawValue: raw) {
            return parsed
        }
        return .status
    }() {
        didSet {
            if groupMode != oldValue {
                UserDefaults.standard.set(groupMode.rawValue, forKey: Self.groupModeKey)
                statusGroupSticky = selectedPane().flatMap { statusPosition(for: $0) }
                orderWhenSelected = []
                startToDoIfNeeded()
                history.publish()
            }
        }
    }
    @Published var sortMode = SidebarSortMode.preference(
        UserDefaults.standard.string(forKey: SidebarStore.sortModeKey)
    ) {
        didSet {
            if sortMode != oldValue {
                UserDefaults.standard.set(sortMode.rawValue, forKey: Self.sortModeKey)
                if groupMode == .project {
                    statusGroupSticky = selectedPane().flatMap { statusPosition(for: $0) }
                    history.publish()
                }
            }
        }
    }

    /// Whether the selected row keeps its place in the status sections (Inbox, Running, ...),
    /// so reading it does not move it. To Do always lists it where its state puts it.
    private var holdsSelectedPosition: Bool {
        groupMode == .status || (groupMode == .project && sortMode == .byStatus)
    }
    /// Whether folders list their sessions in Stable order.
    var showsStableOrder: Bool {
        groupMode == .project && sortMode == .stable
    }

    /// Whether Status's Read tray is folded, as it is until the user opens it.
    static let readCollapsedKey = "PCodeSidebarReadCollapsed"
    static let pinnedCollapsedKey = "PCodeSidebarPinnedCollapsed"
    static let unreadCollapsedKey = "PCodeSidebarUnreadCollapsed"

    /// "pending" while the note about Status replacing To Do is due, "seen" once it is closed.
    static let statusNoteKey = "PCodeSidebarStatusNote"

    /// The view a saved Space comes back in. Spaces recorded To Do while it was only the
    /// default; with no view ever picked, those take Status, and the sidebar says so once.
    static func restoredGroupMode(_ saved: String?, defaults: UserDefaults = .standard) -> SidebarGroupMode? {
        guard let mode = saved.flatMap(SidebarGroupMode.init(rawValue:)) else { return nil }
        guard mode == .todo, defaults.object(forKey: groupModeKey) == nil else { return mode }
        if defaults.object(forKey: statusNoteKey) == nil { defaults.set("pending", forKey: statusNoteKey) }
        return .status
    }

    func setGroupMode(_ mode: SidebarGroupMode) {
        guard groupMode != mode else { return }
        rowsWillMove()
        groupMode = mode
    }

    func setSortMode(_ mode: SidebarSortMode) {
        guard sortMode != mode else { return }
        rowsWillMove()
        if mode != .byStatus {
            expandedActiveForkParents.removeAll()
        }
        sortMode = mode
    }

    // MARK: The selected row's place

    /// The selected session's row key.
    var selectedRowKey: String? {
        selectedPane().map { Unread.key(sessionID: $0.sessionID, paneID: $0.id) }
    }

    /// The sidebar lists only unread sessions, flat. Not kept across launches.
    @Published var unreadFilterOn = false {
        didSet { if unreadFilterOn != oldValue { unreadFilterSticky = nil } }
    }
    /// The row opened from the filtered list, kept there until another is selected.
    @Published private(set) var unreadFilterSticky: String?
    /// Preserve the selected queue position without changing live status or read state.
    @Published private(set) var statusGroupSticky: SidebarStickyRow?
    let readMove = SidebarReadMove()
    /// Bumped when Next/Previous Unread finds nothing, so the sidebar menu can nudge.
    @Published private(set) var nothingUnreadSignal = 0

    /// Bumped once a fork link's session is selected: its row may be scrolled out of view,
    /// or not be drawn until then (folded, or behind Show more).
    @Published private(set) var revealSelectionSignal = 0
    private var sessionToReveal: String?

    func revealWhenSelected(_ sessionID: String) {
        sessionToReveal = sessionID
    }

    func didSelect(_ sessionID: String?) {
        if let sessionToReveal, sessionToReveal == sessionID { revealSelectionSignal += 1 }
        sessionToReveal = nil
    }

    func signalNothingUnread() {
        nothingUnreadSignal += 1
    }

    /// The rows in Status as the open one was selected, since reading it moves it away.
    private var orderWhenSelected: [String] = []

    /// `keys`, the rows to step through, going on from where the open row was before it went to
    /// Read. Nil when it hasn't, so its place in the list is its own.
    func orderAroundReadSelection(_ keys: [String]) -> [String]? {
        guard groupMode == .status, let selected = selectedRowKey,
              flatSections().first(where: { $0.kind == .read })?.entries.contains(where: { $0.row.key == selected }) == true
        else { return nil }
        return Unread.order(keys, placing: selected, asIn: orderWhenSelected)
    }

    /// `pane` is about to be selected: keep its row where it was clicked.
    func willSelect(_ pane: SessionPane) {
        if let leaving = selectedRowKey { readMove.note(leaving) }
        if unreadFilterOn {
            unreadFilterSticky = Unread.sticky(
                afterSelecting: Unread.key(sessionID: pane.sessionID, paneID: pane.id),
                shown: unreadFilterRows.map(\.row.key))
        }
        orderWhenSelected = groupMode == .status ? rows.map(\.key) : []
        holdPosition(of: pane)
        pruneExpandedActiveForkParents()
    }

    func holdPosition(of pane: SessionPane) {
        statusGroupSticky = statusPosition(for: pane)
    }

    /// Let the held row go to the section its status puts it in.
    func releasePosition() {
        statusGroupSticky = nil
    }

    /// The same, if `key` is the row held.
    func releasePosition(of key: String) {
        if statusGroupSticky?.key == key { statusGroupSticky = nil }
    }

    /// A pane's session changed, and its row's key with it. A nil `newKey` is another
    /// session taking its place, which doesn't inherit the old one's position.
    func rowKeyChanged(from oldKey: String, to newKey: String?) {
        if unreadFilterSticky == oldKey { unreadFilterSticky = newKey }
        if let index = orderWhenSelected.firstIndex(of: oldKey) {
            if let newKey { orderWhenSelected[index] = newKey } else { orderWhenSelected = [] }
        }
        if statusGroupSticky?.key == oldKey {
            if let newKey { statusGroupSticky?.key = newKey } else { statusGroupSticky = nil }
        }
    }

    private func statusPosition(for pane: SessionPane) -> SidebarStickyRow? {
        guard holdsSelectedPosition else { return nil }
        let row = SidebarRow.pane(pane)
        let facts = rowFacts()
        return SidebarGrouping.sticky(
            forSelectedKey: row.key, isDraft: pane.isBlank, activity: facts.activity(for: row),
            runningCommands: facts.runningCommands(for: row),
            waitingSince: facts.activityTracker.waitingSince[row.key], finishedAt: facts.responseDate(for: row),
            runningSince: facts.activityTracker.runningSince[row.key], recencyDate: facts.recencyDate(for: row),
            workStatus: facts.workStatus(for: row),
            isUnread: facts.isUnread(row), inProject: groupMode == .project
        )
    }

    /// A turn or new request can arrive while already selected. Remember promotions
    /// so resolving that request doesn't send the selection back to its prior queue.
    func captureSelectedPosition() {
        guard let pane = selectedPane(), let position = statusPosition(for: pane) else { return }
        let next = statusGroupSticky?.promoting(to: position) ?? position
        if next != statusGroupSticky { statusGroupSticky = next }
    }

    // MARK: To Do

    /// The first time To Do is shown, whatever has been read starts out done. Pins, unread
    /// replies and sessions that are running, failed or waiting on the user stay.
    func startToDoIfNeeded() {
        guard groupMode == .todo, hostsKnown(), history.needsToDoStart else { return }
        let facts = rowFacts()
        let open = Dictionary(
            facts.panes.compactMap { pane in pane.sessionID.map { ($0, pane) } }, uniquingKeysWith: { first, _ in first })
        history.startToDo(read: history.allHistory.filter { info in
            let row = open[info.id].map(SidebarRow.pane) ?? .recent(info)
            return !history.isStarred(info.id) && !facts.isUnread(row)
                && facts.activity(for: row) == .idle && facts.runningCommands(for: row) == 0
        }, needsAction: facts.reviewItems.mapValues(\.snapshot.status.needsAction), open: Set(open.keys))
    }

    /// What `row` offers in the To Do view: nothing while its turn runs or waits on
    /// the user. A question left after the turn ended doesn't count: marking it done answers that.
    func doneAction(for row: SidebarRow) -> DoneAction? {
        guard groupMode == .todo, let id = row.sessionID, !id.isEmpty else { return nil }
        if case .pane(let pane) = row, pane.isBlank { return nil }
        let facts = rowFacts()
        let resolution = facts.statusResolution(for: row), activity = resolution.activity
        guard activity == .idle || activity == .failed || resolution.waitsOnFlagOnly else { return nil }
        return facts.isDone(row, activity: activity, isPinned: history.isStarred(id)) ? .reopen : .markDone
    }

    /// Whether Mark All Done takes `row`. It leaves pins, unsent messages and what waits on the
    /// user (a question, failure or review): marking those done answers them, which has to be a
    /// choice about each one.
    func marksDoneWithAll(_ row: SidebarRow) -> Bool {
        if case .pane(let pane) = row, pane.hasDraft { return false }
        guard doneAction(for: row) == .markDone, row.sessionID.map(history.isStarred) == false else { return false }
        let facts = rowFacts()
        return facts.activity(for: row) == .idle && facts.runningCommands(for: row) == 0
            && facts.workStatus(for: row)?.needsAction != true
    }

    /// The sessions Mark All Done would take now.
    var rowsToMarkDone: [SidebarRow] {
        guard groupMode == .todo else { return [] }
        return flatSections().first { $0.kind == .todo }?.entries.map(\.row).filter(marksDoneWithAll) ?? []
    }

    /// The button a row in a flat list always shows: what puts the session away in this view.
    func rowButton(for row: SidebarRow) -> DoneAction? {
        guard groupMode == .status else { return doneAction(for: row) }
        let facts = rowFacts()
        return SidebarRowLayout.showsUnreadDot(
            activity: facts.statusResolution(for: row).activity, unread: facts.isUnread(row),
            runningCommands: facts.runningCommands(for: row)) ? .markRead : nil
    }

    // MARK: Older sessions

    @Published private var idleHistoryLimit = SidebarPreview.limit
    @Published private var recentHistoryLimit = HistoryStore.recentPageSize

    var historyLimit: Int {
        switch groupMode {
        case .project: return 0
        case .status, .todo: return idleHistoryLimit
        case .none: return recentHistoryLimit
        }
    }

    /// Which projects fill this window's page of older sessions.
    var historyScope: ProjectScope {
        let filter = activeProjectFilter
        return filter.isEmpty ? currentSpace()?.projectScope ?? .all : .explicit(filter)
    }

    var olderCount: Int {
        let filter = activeProjectFilter
        let remaining = groupMode == .todo ? history.todoRemaining : history.remainingRecentCounts
        return remaining.reduce(0) { total, entry in
            let shown = !history.hiddenFolders.contains(entry.key) && includesProject(entry.key)
                && (filter.isEmpty || filter.contains(entry.key))
            return total + (shown ? entry.value : 0)
        }
    }

    func showOlder() {
        switch groupMode {
        case .project: return
        case .status, .todo: idleHistoryLimit += HistoryStore.recentPageSize
        case .none: recentHistoryLimit += HistoryStore.recentPageSize
        }
        history.publish()
    }

    func resetHistory() {
        idleHistoryLimit = SidebarPreview.limit
        history.publish()
    }

    // MARK: Folders and forks

    private static let collapsedKey = "PCodeWorkspaceCollapsedFolders"

    /// Collapsed project folders in the sidebar.
    @Published var collapsedFolders: Set<String> = Set(
        (UserDefaults.standard.stringArray(forKey: SidebarStore.collapsedKey) ?? []).map(Paths.normalize)
    ) {
        didSet { UserDefaults.standard.set(Array(collapsedFolders), forKey: Self.collapsedKey) }
    }
    /// Parent session IDs whose nested forks are currently collapsed in Idle / Classic mode.
    @Published var collapsedForkParents: Set<String> = []
    /// Parent session IDs whose quiet/idle forks have been explicitly expanded while the
    /// family is in an active status section (`Inbox` / `Running`).
    @Published var expandedActiveForkParents: Set<String> = []
    let folderHeights = FolderHeights()

    func toggleCollapsed(_ path: String) {
        rowsWillMove()
        let normalized = Paths.normalize(path)
        if collapsedFolders.contains(normalized) {
            collapsedFolders.remove(normalized)
        } else {
            collapsedFolders.insert(normalized)
            history.resetRecentLimit(normalized)
        }
    }

    func setFolderHeight(_ height: CGFloat, maxHeight: CGFloat? = nil, for path: String) {
        let normalized = Paths.normalize(path)
        let clamped = SidebarLayout.clampedFolderHeight(height, maxHeight: maxHeight)
        folderHeights.set(clamped, for: normalized)
    }

    func resetFolderHeight(for path: String) {
        folderHeights.set(nil, for: Paths.normalize(path))
    }

    /// Toggle whether `sessionID`'s nested forks are collapsed in Idle / Classic mode.
    func toggleForkCollapsed(_ sessionID: String) {
        rowsWillMove()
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
        rowsWillMove()
        if expandedActiveForkParents.contains(sessionID) {
            expandedActiveForkParents.remove(sessionID)
        } else {
            expandedActiveForkParents.insert(sessionID)
        }
    }

    /// Expand `sessionID` and its fork ancestors inside active status sections (used when
    /// creating an idle background fork under a parent in `Inbox` / `Running`).
    func revealActiveFork(sessionID: String) {
        let facts = rowFacts()
        var current: String? = sessionID
        var seen: Set<String> = []
        while let sid = current, !sid.isEmpty, seen.insert(sid).inserted {
            expandedActiveForkParents.insert(sid)
            current = facts.forkedFrom(sessionID: sid)
        }
    }

    /// Drop stale `expandedActiveForkParents` entries once their family leaves `Inbox`/`Running`,
    /// so quiet forks start neatly folded again the next time the family becomes active.
    func pruneExpandedActiveForkParents() {
        guard !expandedActiveForkParents.isEmpty else { return }
        guard sortMode == .byStatus else {
            expandedActiveForkParents.removeAll()
            return
        }
        let facts = rowFacts()
        var activeSectionSessionIDs: Set<String> = []
        for group in projectGroups {
            let rows = group.visualRows
            let sections = SidebarRowList.familySections(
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
        let facts = rowFacts()
        var seen: Set<String> = []
        while seen.insert(current).inserted {
            guard let parent = facts.forkedFrom(sessionID: current), !parent.isEmpty else { break }
            collapsedForkParents.remove(parent)
            current = parent
        }
    }

    // MARK: Project filter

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
        rowsWillMove()
        projectFilter = paths
        // Older sessions page across the projects shown.
        publishPages()
    }

    /// Clears every active sidebar view filter in one step.
    func clearActiveFilters() {
        let clearingProjects = !projectFilter.isEmpty
        let clearingUnread = unreadFilterOn
        let clearingHideInactive = groupMode == .project && hideInactiveProjects
        guard clearingProjects || clearingUnread || clearingHideInactive else { return }
        rowsWillMove()
        if clearingUnread { unreadFilterOn = false }
        if clearingHideInactive { hideInactiveProjects = false }
        if clearingProjects {
            projectFilter = []
            publishPages()
        }
    }

    /// Widen an active filter to a project the user just added or started a session in,
    /// so what they asked for shows up.
    func includeInProjectFilter(_ path: String) {
        if !activeProjectFilter.isEmpty { setProjectFilter(projectFilter.union([path])) }
    }

    /// Refill this window's page of older sessions, in the views that have one.
    func publishPages() {
        if historyLimit > 0 { history.publishPages() }
    }

    // MARK: Project groups

    /// `projectGroups`' last build (see `ProjectGroupsCache` for what clears it).
    /// The window subscribes it to the shared inputs.
    let projectGroupsCache = ProjectGroupsCache()

    private func includesProject(_ path: String) -> Bool {
        MainActor.assumeIsolated { currentSpace()?.includesProject(path) ?? true }
    }

    /// The Space's projects in the user's saved order, listing the sessions this window's
    /// view pages in (To Do and Stable each have their own). Surfaces beside the sidebar
    /// show these too.
    /// Built once and reused until an input changes (`ProjectGroupsCache`).
    var projectGroups: [ProjectGroup] {
        guard Thread.isMainThread else { return buildProjectGroupsNow() }
        guard let space = currentSpace(), space.projectScope != .all else { return allProjectGroups }
        return MainActor.assumeIsolated { allProjectGroups.filter { space.includesProject($0.path) } }
    }

    /// Discovery, Inbox and process-wide watchers must not inherit a window's filter.
    var allProjectGroups: [ProjectGroup] {
        guard Thread.isMainThread else { return buildProjectGroupsNow() }
        return projectGroupsCache.groups(paneInputs: {
            MainActor.assumeIsolated {
                rowFacts().panes.map { .init(pane: ObjectIdentifier($0), started: $0.sessionStartedAt) }
            }
        }) {
            buildProjectGroupsNow(stable: showsStableOrder, todo: groupMode == .todo)
        }
    }

    private func buildProjectGroupsNow(stable: Bool = false, todo: Bool = false) -> [ProjectGroup] {
        let profileNames = ProjectGroup.currentProfileNames()
        let facts = rowFacts()
        return ProjectGroupBuilder.groups(
            panes: facts.panes,
            projectPathForPane: { history.projectPath(for: $0) },
            history: todo ? history.todoHistory : stable ? history.stableHistory : history.history,
            detachedHostStatuses: detachedHosts(),
            pinnedFolders: history.pinnedFolders,
            hiddenFolders: history.hiddenFolders,
            starredSessionIDs: history.starredSessionIDs,
            remainingRecentCounts: todo ? history.todoRemaining : stable ? history.stableRemaining : history.remainingRecentCounts,
            sortDateForPane: { pane in pane.sortDate(saved: facts.info(for: pane)) },
            dormant: dormant().map { history.historyByID[$0.id] ?? $0 },
            activityForRow: facts.activity(for:),
            folderOrder: history.folderOrder,
            profileName: { profileNames[$0] })
    }

    /// The projects every sidebar view draws its rows from.
    var filteredProjectGroups: [ProjectGroup] {
        let filter = activeProjectFilter
        return filter.isEmpty ? projectGroups : projectGroups.filter { filter.contains($0.path) }
    }

    /// How many sessions Unread Only would list.
    var filteredUnreadCount: Int {
        guard !activeProjectFilter.isEmpty else { return unreadCount() }
        return filteredProjectGroups.reduce(0) { $0 + $1.unreadCount(readState.unseenIDs) }
    }

    /// The folders Group By Project lists.
    var folderGroups: [ProjectGroup] {
        let groups = filteredProjectGroups
        guard hideInactiveProjects else { return groups }
        let pinned = Set(history.pinnedFolders)
        let facts = rowFacts()
        return groups.filter { group in
            pinned.contains(group.path) || group.hasWorkspaceContent(unseen: readState.unseenIDs) { id in
                facts.workNeedsAction(id)
            }
        }
    }

    // MARK: Rows

    /// Every session row, in sidebar order (as the current Group By lays them out).
    var rows: [SidebarRow] {
        switch groupMode {
        case .status, .todo:
            return flatSections().flatMap { $0.entries.map(\.row) }
        case .none:
            return ungroupedRows.map(\.row)
        case .project:
            return folderGroups.flatMap { group in
                folderDisplayItems(for: group, collapsedParents: []).compactMap { $0.rowEntry?.row }
            }
        }
    }

    /// Group By None: every session across all folders, drafts first, then most recent first.
    var ungroupedRows: [SidebarRowList.FolderRow] {
        SidebarRowList.ungrouped(filteredProjectGroups, facts: rowFacts())
    }

    /// The Status or To Do sections across all projects, before disclosure and history limits.
    func flatSections() -> [SidebarRowList.FlatSection] {
        if groupMode == .todo {
            return SidebarRowList.todoSections(filteredProjectGroups, facts: rowFacts())
        }
        return SidebarRowList.flatSections(filteredProjectGroups, facts: rowFacts(), sticky: statusGroupSticky)
    }

    /// Every session with a turn running, first started first: the Running section, whatever
    /// the sidebar is grouped by.
    var runningRows: [SidebarRow] {
        SidebarRowList.flatSections(filteredProjectGroups, facts: rowFacts(), sticky: nil)
            .first { $0.kind == .running }?.entries.map(\.row) ?? []
    }

    /// Visual display items for `group` as this window lays it out. `collapsedParents`
    /// overrides the forks collapsed here, and then lists quiet forks in full.
    func folderDisplayItems(
        for group: ProjectGroup,
        collapsedParents: Set<String>? = nil
    ) -> [SidebarFolderItem] {
        SidebarRowList.folderItems(
            for: group, facts: rowFacts(), order: history.stableSessionOrder,
            layout: .init(
                sortMode: sortMode,
                collapsedParents: collapsedParents ?? collapsedForkParents,
                expandedActiveParents: expandedActiveForkParents,
                foldsQuietForks: collapsedParents == nil,
                selectedKey: selectedRowKey,
                sticky: statusGroupSticky))
    }

    /// The unread filter's flat list: unread rows from every folder, newest finished
    /// response first, with the folder each belongs to.
    var unreadFilterRows: [SidebarRowList.FolderRow] {
        SidebarRowList.unread(filteredProjectGroups, facts: rowFacts(), sticky: unreadFilterSticky)
    }
}
