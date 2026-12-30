import Combine
import Foundation

/// Saved sessions and how the sidebar lists them, shared by every window: the index read
/// from disk, the slices of it the sidebar shows, and the folders and stars the user chose.
///
/// Main thread only, apart from the disk read in `load`.
final class HistoryStore: ObservableObject {
    /// What the slices depend on that lives outside this store, read afresh for each use.
    struct Inputs {
        /// Nothing is ordered until the saved sessions are back.
        var hasRestored = false
        var panes: [SessionPane] = []
        var dormant: [SessionInfo] = []
        var hosts: [String: HostStatus] = [:]
        var detachedHosts: [String: HostStatus] = [:]
        var unseenIDs: Set<String> = []
        var acknowledgedFailures: [String: String] = [:]
        var actionableReviewIDs: Set<String> = []
        /// One page of older sessions per window that shows them across projects.
        var pages: [Page] = []
        /// The same for each window in the To Do view, which reads `todoHistory`.
        var todoPages: [Page] = []

        var openIDs: Set<String> {
            Set(panes.compactMap(\.sessionID)).union(dormant.map(\.id))
        }
    }

    typealias Page = (limit: Int, scope: ProjectScope)

    private let defaults: UserDefaults
    private let sharedPinned: URL?
    private let mobilePinWatcher: MobileFileWatcher?
    /// Nil where pins aren't shared either.
    let doneShare: DoneShare?
    private var isSharingPinned = false
    private var batchingPinShare = false
    private var pinSharePending = false

    init(defaults: UserDefaults = .standard, sharedPinned: URL? = nil) {
        self.defaults = defaults
        self.sharedPinned = sharedPinned
        doneShare = sharedPinned.map { DoneShare(folder: $0.deletingLastPathComponent(), defaults: defaults) }
        doneMarks = defaults.data(forKey: Self.doneMarksKey)
            .flatMap { try? JSONDecoder().decode([String: DoneMark].self, from: $0) } ?? [:]
        doneAfterDays = Self.savedDoneAfterDays(in: defaults)
        asking = Set(defaults.stringArray(forKey: Self.askingKey) ?? [])
        unfinished = defaults.dictionary(forKey: Self.unfinishedKey) as? [String: String] ?? [:]
        boardWork = defaults.dictionary(forKey: Self.boardWorkKey) as? [String: String] ?? [:]
        starredSessionIDs = Set(defaults.stringArray(forKey: Self.starredKey) ?? [])
        mobilePinnedApplied = defaults.double(forKey: Self.mobilePinnedAppliedKey)
        mobilePinWatcher = sharedPinned.map {
            MobileFileWatcher(
                fileURL: $0.deletingLastPathComponent().appendingPathComponent("mobile-pinned.json"),
                label: "com.pcode.mobile-pinned-watch")
        }
    }

    /// Set once by the workspace that owns the shared services.
    var inputs: () -> Inputs = { Inputs() }
    /// Runs after the slices are published, before the folder order follows them.
    var didPublish: () -> Void = {}
    /// Reads history again, with everything else that follows a reload.
    var reload: () -> Void = {}

    // MARK: Saved sessions

    /// Shared discovery and recent page of `allHistory`, newest first: every starred,
    /// unseen, open, and hosted session, plus each project's newest `initialRecentLimit`
    /// others (`remainingRecentCounts` counts the rest).
    @Published private(set) var history: [SessionInfo] = []
    /// Per project, how many recent sessions `history` leaves out.
    @Published private(set) var remainingRecentCounts: [String: Int] = [:]
    @Published private(set) var stableHistory: [SessionInfo] = []
    @Published private(set) var stableRemaining: [String: Int] = [:]
    /// The To Do view's slice, kept apart so it doesn't lengthen the other views: `history`'s
    /// required sessions, all recent work, and a page of done ones. Empty when no window shows it.
    @Published private(set) var todoHistory: [SessionInfo] = []
    @Published private(set) var todoRemaining: [String: Int] = [:]
    /// Sent once `allHistory` and `historyByID` have changed. Also a grouping input
    /// (`ProjectGroupsCache`), since neither of them publishes.
    let allHistoryChanged = PassthroughSubject<Void, Never>()
    /// Every saved session with a turn (or a live host), newest first. Not
    /// published: the sidebar redraws from its slice, `history`.
    var allHistory: [SessionInfo] = [] {
        didSet {
            stableSessionOrder.invalidateHistory()
            historyByID = Dictionary(allHistory.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            savedForks = SavedForks(listed: allHistory, archived: archivedHistory)
            activeDiskGeneration &+= 1
            allHistoryChanged.send()
        }
    }
    private(set) var historyByID: [String: SessionInfo] = [:]
    /// Archived sessions (`archived_at` in `session.json`), newest first: the
    /// Archived Sessions sheet lists them, and a fork family's tree its own.
    @Published private(set) var archivedHistory: [SessionInfo] = [] {
        didSet { savedForks = SavedForks(listed: allHistory, archived: archivedHistory) }
    }
    private(set) var savedForks = SavedForks()
    /// Sessions a live host held at the last history load.
    private(set) var hostedAtLastLoad: Set<String> = []
    /// Sessions whose `session.json` says `"running"` without a live host, where `.lock`
    /// is still held (e.g. a plain CLI `pcode` session mid-turn). Probed off-main in `load`.
    @Published private(set) var lockedRunningIDs: Set<String> = [] {
        didSet { invalidateActiveDisk() }
    }

    /// The saved session `pane` shows, if the history list has it.
    func info(for pane: SessionPane) -> SessionInfo? {
        guard let id = pane.sessionID else { return nil }
        return historyByID[id]
    }

    /// Canonical project path for an open pane (uses `session.json`'s `project` once loaded).
    func projectPath(for pane: SessionPane) -> String {
        info(for: pane)?.normalizedProjectPath ?? pane.projectPath
    }

    // MARK: Loading

    /// One read of the saved sessions from disk.
    struct Load {
        let listed: [SessionInfo]
        let archived: [SessionInfo]
        let hosted: Set<String>
        let lockedRunning: Set<String>
        let stoppedEntries: [String: HostStatus.StoppedUnseenEntry]
        let attention: [String: SessionAttention]
        /// Tracked sessions deleted outside the app (no directory left at all).
        let gone: Set<String>
    }

    private(set) var lastHistoryReload = Date.distantPast
    private var historyReloadWork: DispatchWorkItem?
    private var historyGeneration = 0
    private var pendingHistoryCallbacks: [([SessionInfo]) -> Void] = []
    private static let historyReloadCoalesce: TimeInterval = 0.25

    /// Read the saved sessions off the main thread; only the newest load reaches `apply`,
    /// and any callbacks queued by superseded loads still run once it completes.
    /// `tracked` are the sessions to check for deletion.
    func load(
        tracked: Set<String>, then done: (([SessionInfo]) -> Void)?, apply: @escaping (Load) -> Void
    ) {
        if let done { pendingHistoryCallbacks.append(done) }
        lastHistoryReload = Date()
        historyGeneration += 1
        let generation = historyGeneration
        DispatchQueue.global(qos: .userInitiated).async {
            let load = Self.read(tracked: tracked)
            DispatchQueue.main.async { [weak self] in
                guard let self, generation == self.historyGeneration else { return }
                apply(load)
                let callbacks = self.pendingHistoryCallbacks
                self.pendingHistoryCallbacks.removeAll()
                callbacks.forEach { $0(load.listed) }
            }
        }
    }

    private static func read(tracked: Set<String>) -> Load {
        let hosted = SessionInfo.hosted()
        let split = SessionInfo.loadSplit(hosted: hosted)
        let all = split.listed.filter { !Conductor.isConductorSession($0) }
        let archived = split.archived.filter { !Conductor.isConductorSession($0) }
        // Probe `.lock` only for the handful of sessions whose `session.json` says "running"
        // without a live host (e.g. a plain CLI `pcode` in a terminal vs. a crashed process).
        let lockedRunning = Set(
            all.lazy
                .filter { $0.status == "running" && !hosted.contains($0.id) }
                .filter { SessionInfo.isOpen($0.id) }
                .map(\.id)
        )
        let stoppedEntries = HostStatus.stoppedUnseenEntries()
        let attention = SessionAttention.loadBatch(sessionIDs: all.map(\.id))
        // String paths: `URL.appendingPathComponent` stats each one to guess a directory hint.
        let rootPath = SessionInfo.root.path
        let base = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        let gone = tracked.filter { !FileManager.default.fileExists(atPath: base + $0) }
        return Load(
            listed: all, archived: archived, hosted: hosted, lockedRunning: lockedRunning,
            stoppedEntries: stoppedEntries, attention: attention, gone: gone)
    }

    /// The saved sessions have been read at least once.
    @Published private(set) var hasLoaded = false

    /// Take a load's index, assigning only what changed. `publish` re-slices it, once
    /// the caller has reconciled what else the load affects.
    func accept(_ load: Load) {
        if !hasLoaded { hasLoaded = true }
        if load.listed != allHistory { allHistory = load.listed }
        if load.archived != archivedHistory { archivedHistory = load.archived }
        hostedAtLastLoad = load.hosted
        if load.lockedRunning != lockedRunningIDs { lockedRunningIDs = load.lockedRunning }
    }

    /// Reload history shortly, folding in every request until then: at launch
    /// each restored pane reports its session and host, one reload apiece.
    func scheduleReload() {
        guard historyReloadWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.historyReloadWork = nil
            self.reload()
        }
        historyReloadWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.historyReloadCoalesce, execute: work)
    }

    // MARK: Slices

    /// Recent sessions a folder shows before "Show more…".
    static let initialRecentLimit = 5
    /// How many more each "Show more…" click reveals.
    static let recentPageSize = 50

    /// Per folder, how many recent sessions to show once the user clicked
    /// "Show more…" (`initialRecentLimit` otherwise); collapsing resets it.
    @Published private(set) var recentLimits: [String: Int] = [:] {
        didSet { if recentLimits != oldValue { publish() } }
    }
    var stableSessionOrder = ProjectSessionOrder()
    /// Tracks when each row entered `.running` or `.waiting` for stable start-order sorting.
    var activityTracker = SidebarActivityTracker()
    /// Bumped whenever an input of `activeDiskSessionIDs` changes.
    private var activeDiskGeneration = 0
    private var activeDiskMemo: (generation: Int, ids: Set<String>)?

    /// Call when the failures the user acknowledged change: `activeDiskSessionIDs` reads them.
    func invalidateActiveDisk() {
        activeDiskGeneration &+= 1
    }

    /// Unseen, running, and unacknowledged-failed sessions always show, so their
    /// folder's indicators always have a row to point at.
    private func requiredHistoryIDs(_ inputs: Inputs) -> Set<String> {
        // A hosted session with no turn is listed only because it is hosted;
        // others are open, detached (`detachedHosts`), or plain recents.
        let open = inputs.openIDs
        let hostedOnly = allHistory.lazy.filter { $0.turns == 0 && self.hostedAtLastLoad.contains($0.id) }.map(\.id)
        let activeDisk = activeDiskSessionIDs(inputs, open: open)
        return starredSessionIDs
            .union(inputs.unseenIDs)
            .union(open)
            .union(inputs.detachedHosts.keys)
            .union(hostedOnly)
            .union(activeDisk)
            .union(inputs.actionableReviewIDs)
    }

    /// Re-slice `allHistory` into `history` (in memory, no disk), publishing
    /// only what changed: the usual periodic reload doesn't redraw the sidebar.
    func publish() {
        let inputs = self.inputs()
        let keep = requiredHistoryIDs(inputs)
        // A Stable project window and a Recent window can coexist. Derive both
        // pages from the same global snapshot, regardless of who refreshed it.
        let stableIDs = stableSessionOrder.page(
            history: historyByID, keep: keep, pinned: starredSessionIDs,
            limits: recentLimits, defaultLimit: Self.initialRecentLimit)
        let stable = Self.slice(allHistory, keep: stableIDs, recentLimits: [:], defaultLimit: 0)
        if stable.sessions != stableHistory { stableHistory = stable.sessions }
        if stable.remaining != stableRemaining { stableRemaining = stable.remaining }
        publishRecent(keep: keep, inputs: inputs)
        didPublish()
        syncFolderOrder()
    }

    /// Changing Space membership only affects cross-project pages, not Stable
    /// ordering, activity, or folder discovery.
    func publishPages() {
        guard !allHistory.isEmpty else { return }
        let inputs = self.inputs()
        publishRecent(keep: requiredHistoryIDs(inputs), inputs: inputs)
    }

    private func publishRecent(keep: Set<String>, inputs: Inputs) {
        let slice = Self.slice(
            allHistory, keep: keep, recentLimits: recentLimits, defaultLimit: Self.initialRecentLimit,
            pages: inputs.pages, hidden: hiddenFolders)
        if slice.sessions != history { history = slice.sessions }
        if slice.remaining != remainingRecentCounts { remainingRecentCounts = slice.remaining }
        let todo: (sessions: [SessionInfo], remaining: [String: Int]) = inputs.todoPages.isEmpty ? ([], [:]) : Self.slice(
            allHistory, keep: keep.union(recentWorkIDs()), recentLimits: [:],
            defaultLimit: Self.initialRecentLimit, pages: inputs.todoPages, hidden: hiddenFolders)
        if todo.sessions != todoHistory { todoHistory = todo.sessions }
        if todo.remaining != todoRemaining { todoRemaining = todo.remaining }
    }

    /// Every session that may still be to do, and those only just done, so the sessions
    /// `todoHistory` leaves out are all done ones.
    private func recentWorkIDs(now: Date = Date()) -> Set<String> {
        Set(allHistory.lazy.filter { info in
            let mark = self.doneMarks[info.id]
            let isMarked = mark.map { $0.done && info.turns <= $0.turns } ?? false
            // Not done however quiet (`SidebarRowFacts.hold`). Unread ones are listed anyway.
            if !isMarked, self.asking.contains(info.id) || self.unfinished[info.id] != nil
                || self.boardWork[info.id] != nil { return true }
            return SessionDone.isRecent(
                mark: mark, lastActivity: info.updatedDate, now: now,
                quietDays: isMarked && self.doneAfterDays == 0 ? Self.quietDaysBefore : self.doneAfterDays)
        }.map(\.id))
    }

    /// Saved sessions whose `session.json` (with held locks and acknowledgments) reads as
    /// failed, running or waiting, which `publish` keeps listed. Hosts are left out:
    /// every hosted session is kept anyway, open or detached, so the result depends only on
    /// what bumps `activeDiskGeneration`, and is reused until that changes.
    /// Sessions saved as failed, or running in a plain CLI, as of the last `publish`.
    var savedActiveIDs: Set<String> { activeDiskMemo?.ids ?? [] }

    private func activeDiskSessionIDs(_ inputs: Inputs, open: Set<String>) -> Set<String> {
        let base: Set<String>
        if let memo = activeDiskMemo, memo.generation == activeDiskGeneration {
            base = memo.ids
        } else {
            var ids = Set<String>()
            for info in allHistory {
                let res = SidebarStatus.resolve(
                    host: nil,
                    info: info,
                    isLockHeld: lockedRunningIDs.contains(info.id),
                    acknowledgedToken: inputs.acknowledgedFailures[info.id])
                if res.activity == .failed || res.activity == .running || res.activity == .waiting {
                    ids.insert(info.id)
                }
            }
            activeDiskMemo = (activeDiskGeneration, ids)
            base = ids
        }
        var result = base
        // Hosted sessions neither open nor yet in `detachedHosts` (a pane that just
        // switched sessions, before the detached set is synced): host status overrides disk
        // status in both directions (active inserts, settled removes).
        for (id, host) in inputs.hosts where !open.contains(id) && inputs.detachedHosts[id] == nil {
            guard let info = historyByID[id] else { continue }
            let res = SidebarStatus.resolve(
                host: host,
                info: info,
                isLockHeld: lockedRunningIDs.contains(id),
                acknowledgedToken: inputs.acknowledgedFailures[id])
            if res.activity == .failed || res.activity == .running || res.activity == .waiting {
                result.insert(id)
            } else {
                result.remove(id)
            }
        }
        return result
    }

    /// Of `all` (newest first), every session in `keep` plus each project's
    /// newest `recentLimits[project]` (else `defaultLimit`) others, in order,
    /// plus the union of each window's page of visible non-kept rows.
    /// Return the exact count of the others left out per project.
    static func slice(
        _ all: [SessionInfo], keep: Set<String>, recentLimits: [String: Int], defaultLimit: Int,
        pages: [Page] = [], hidden: Set<String> = []
    ) -> (sessions: [SessionInfo], remaining: [String: Int]) {
        var budgets = pages.map(\.limit)
        var eligible: [String: [Int]] = [:]
        func takePageSlot(_ project: String) -> Bool {
            guard budgets.contains(where: { $0 > 0 }), !hidden.contains(project) else { return false }
            if eligible[project] == nil {
                // Resolve profile rules at most once per project, even across windows.
                lazy var profile = MainActor.assumeIsolated { ProfileStore.shared.profile(forProject: project).id }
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
        var sessions: [SessionInfo] = []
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

    /// "Show more…": reveal the next page of a folder's recent sessions. `stable` when the
    /// window asking lists them in Stable order.
    func showMoreRecent(_ path: String, stable: Bool) {
        let limit = recentLimits[path] ?? Self.initialRecentLimit
        if stable {
            let next = stableSessionOrder.nextLimit(
                in: path, history: historyByID, visible: Set(stableHistory.map(\.id)),
                pinned: starredSessionIDs, pageSize: Self.recentPageSize)
            recentLimits[path] = max(next, limit + Self.recentPageSize)
        } else {
            recentLimits[path] = limit + Self.recentPageSize
        }
    }

    /// Back to the first page of a folder's recent sessions.
    func resetRecentLimit(_ path: String) {
        recentLimits[path] = nil
    }

    // MARK: Folders

    private static let pinnedKey = "PCodeWorkspacePinnedFolders"
    static let hiddenKey = "PCodeWorkspaceHiddenFolders"

    /// Folders explicitly added to the sidebar (may have no sessions yet).
    @Published var pinnedFolders: [String] = (UserDefaults.standard.stringArray(forKey: pinnedKey) ?? [])
        .map(Paths.normalize)
    {
        didSet {
            UserDefaults.standard.set(pinnedFolders, forKey: Self.pinnedKey)
            syncFolderOrder()
        }
    }
    /// Folders the user hid from the sidebar (never deletes sessions on disk).
    @Published var hiddenFolders: Set<String> = Set(
        (UserDefaults.standard.stringArray(forKey: hiddenKey) ?? []).map(Paths.normalize)
    ) {
        didSet {
            guard hiddenFolders != oldValue else { return }
            UserDefaults.standard.set(Array(hiddenFolders), forKey: Self.hiddenKey)
            publish() // Refill the global page and sync folder order.
        }
    }
    @Published private(set) var folderOrder =
        UserDefaults.standard.stringArray(forKey: FolderOrdering.orderKey) ?? []
    /// Defer order reconciliation until a compound transition has finished.
    private var folderOrderSyncSuppressionDepth = 0

    private func setFolderOrder(_ order: [String]) {
        guard order != folderOrder else { return }
        folderOrder = order
        UserDefaults.standard.set(order, forKey: FolderOrdering.orderKey)
    }

    /// Leave the folder order alone until the matching `resumeFolderOrderSync`.
    func suspendFolderOrderSync() {
        folderOrderSyncSuppressionDepth += 1
    }

    func resumeFolderOrderSync() {
        folderOrderSyncSuppressionDepth = max(0, folderOrderSyncSuppressionDepth - 1)
        syncFolderOrder()
    }

    func withDeferredFolderOrderSync<T>(_ body: () -> T) -> T {
        suspendFolderOrderSync()
        defer { resumeFolderOrderSync() }
        return body()
    }

    /// Keep remembered slots even while a folder is absent during a history refresh.
    private func syncFolderOrder() {
        guard folderOrderSyncSuppressionDepth == 0 else { return }
        let inputs = self.inputs()
        guard inputs.hasRestored else { return }
        let dormant = inputs.dormant.map { historyByID[$0.id] ?? $0 }
        if UserDefaults.standard.object(forKey: FolderOrdering.orderKey) == nil {
            let groups = ProjectGroupBuilder.groups(
                panes: inputs.panes,
                projectPathForPane: projectPath(for:),
                history: history,
                detachedHostStatuses: inputs.detachedHosts,
                pinnedFolders: pinnedFolders,
                hiddenFolders: hiddenFolders,
                starredSessionIDs: starredSessionIDs,
                dormant: dormant)
            setFolderOrder(FolderOrdering.load(activePaths: Set(groups.filter(\.isActive).map(\.path))))
        }
        let candidates = ProjectGroupBuilder.folderCandidates(
            panes: inputs.panes,
            projectPathForPane: projectPath(for:),
            history: history,
            detachedHostStatuses: inputs.detachedHosts,
            pinnedFolders: pinnedFolders,
            hiddenFolders: hiddenFolders,
            starredSessionIDs: starredSessionIDs,
            dormant: dormant)
        setFolderOrder(FolderOrdering.normalize(folderOrder + candidates))
    }

    /// Move a folder next to another one, given the folders on screen in their order.
    /// False when that changes nothing.
    @discardableResult
    func moveFolder(
        _ path: String, relativeTo targetPath: String, edge: FolderDropEdge, visiblePaths: [String]
    ) -> Bool {
        let order = FolderOrdering.move(
            path, relativeTo: targetPath, edge: edge, in: folderOrder, visiblePaths: visiblePaths)
        guard order != folderOrder else { return false }
        setFolderOrder(order)
        return true
    }

    // MARK: Stars

    private static let starredKey = "PCodeWorkspaceStarredSessions"
    private static let mobilePinnedAppliedKey = "PCodeWorkspaceMobilePinnedApplied"

    /// Starred session IDs (always float to the top of their folder).
    @Published private(set) var starredSessionIDs: Set<String> {
        didSet {
            if starredSessionIDs != oldValue {
                defaults.set(Array(starredSessionIDs), forKey: Self.starredKey)
                sharePinned()
                publish()
            }
        }
    }
    /// Highest `updated` timestamp from `mobile-pinned.json` already applied here.
    private(set) var mobilePinnedApplied: Double {
        didSet {
            if mobilePinnedApplied != oldValue {
                defaults.set(mobilePinnedApplied, forKey: Self.mobilePinnedAppliedKey)
            }
        }
    }

    func isStarred(_ sessionID: String?) -> Bool {
        guard let sessionID, !sessionID.isEmpty else { return false }
        return starredSessionIDs.contains(sessionID)
    }

    func setStarred(_ starred: Bool, sessionID: String) {
        if starred {
            starredSessionIDs.insert(sessionID)
        } else {
            starredSessionIDs.remove(sessionID)
        }
    }

    func pruneStarred(gone: Set<String>) {
        if let kept = Unread.pruning(starredSessionIDs, gone: gone) { starredSessionIDs = kept }
    }

    // MARK: Sharing pins with the phone

    /// `src/pcode/mobile_sessions.py` reads it for the phone's Pinned section.
    struct SharedPinned: Codable, Equatable {
        let updated: Double
        let sessions: [String]
        var mobileApplied: Double?

        enum CodingKeys: String, CodingKey {
            case updated, sessions
            case mobileApplied = "mobile_applied"
        }

        static func read(_ url: URL) -> Self? {
            (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
        }
    }

    /// Written by `pcode mobile` (`src/pcode/mobile_sessions.py`) when a phone pins or unpins.
    struct MobilePinned: Codable, Equatable {
        struct Entry: Codable, Equatable {
            let pinned: Bool
            let updated: Double
        }

        let sessions: [String: Entry]

        static func read(_ url: URL) -> Self? {
            guard let data = try? Data(contentsOf: url),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rawSessions = root["sessions"] as? [String: Any]
            else { return nil }
            var decoded: [String: Entry] = [:]
            for (id, value) in rawSessions {
                guard let dict = value as? [String: Any],
                      let pinned = dict["pinned"] as? Bool,
                      let updated = (dict["updated"] as? NSNumber)?.doubleValue
                else { continue }
                decoded[id] = Entry(pinned: pinned, updated: updated)
            }
            return Self(sessions: decoded)
        }
    }

    /// Nil in tests and in any other build of the app, whose pins are its own.
    static func sharedPinnedURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> URL? {
        guard environment["XCTestConfigurationFilePath"] == nil,
              AppIdentity.sanitizedBundleSuffix(bundleIdentifier) == nil else { return nil }
        return SessionInfo.root.deletingLastPathComponent().appendingPathComponent("app-pinned.json")
    }

    var mobilePinnedURL: URL? {
        sharedPinned?.deletingLastPathComponent().appendingPathComponent("mobile-pinned.json")
    }

    func startSharingPinned() {
        guard !isSharingPinned, let sharedPinned else { return }
        isSharingPinned = true
        let existing = SharedPinned.read(sharedPinned)
        if existing.map({ Set($0.sessions) }) != starredSessionIDs
            || (existing?.mobileApplied ?? 0) < mobilePinnedApplied {
            sharePinned()
        }
    }

    /// Phone pin/unpin changes newer than `mobilePinnedApplied`, oldest first.
    func pendingMobilePins() -> [(id: String, entry: MobilePinned.Entry)] {
        guard let url = mobilePinnedURL, let saved = MobilePinned.read(url) else { return [] }
        return saved.sessions
            .filter { $0.value.updated > mobilePinnedApplied }
            .sorted { $0.value.updated < $1.value.updated }
            .map { (id: $0.key, entry: $0.value) }
    }

    /// Batch a set of phone pin changes into one `app-pinned.json` write that advances `mobilePinnedApplied`.
    func batchMobilePinApply(_ maxUpdated: Double, apply: () -> Void) {
        let wasBatching = batchingPinShare
        batchingPinShare = true
        defer {
            batchingPinShare = wasBatching
            if !wasBatching {
                let advanced = maxUpdated > mobilePinnedApplied
                if advanced { mobilePinnedApplied = maxUpdated }
                if pinSharePending || advanced {
                    pinSharePending = false
                    sharePinned()
                }
            }
        }
        apply()
    }

    func startWatchingMobilePinned(onChange: @escaping () -> Void) {
        mobilePinWatcher?.start(onChange: onChange)
    }

    func pollMobilePinned() {
        mobilePinWatcher?.poll()
    }

    private func sharePinned() {
        guard isSharingPinned, let sharedPinned else { return }
        if batchingPinShare {
            pinSharePending = true
            return
        }
        do {
            try FileManager.default.createDirectory(
                at: sharedPinned.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(SharedPinned(
                updated: Date().timeIntervalSince1970,
                sessions: starredSessionIDs.sorted(),
                mobileApplied: mobilePinnedApplied > 0 ? mobilePinnedApplied : nil
            )).write(to: sharedPinned, options: .atomic)
        } catch {
            NSLog("pcode: could not share pinned sessions: %@", error.localizedDescription)
        }
    }

    // MARK: Done

    private static let doneMarksKey = "PCodeWorkspaceDoneMarks"
    private static let doneAfterDaysKey = "PCodeWorkspaceDoneAfterDays"
    private static let quietToKeepKey = "PCodeWorkspaceDoneQuietToKeep"
    /// The rule everyone had until sessions stayed in To Do until marked.
    private static let quietDaysBefore = 3

    /// The quiet rule was turned off: mark what it had put away, once, so that the whole
    /// history doesn't come back to do. Waits for the saved sessions.
    func keepQuietDone(now: Date = Date()) {
        guard hasLoaded, doneAfterDays == 0 else { return }
        let saved = defaults.object(forKey: Self.quietToKeepKey) as? Int
        let days = saved ?? Self.quietDaysBefore
        guard days > 0 else { return }
        // The rule everyone had held nothing back.
        let held = saved == nil ? [] : asking.union(unfinished.keys).union(boardWork.keys).union(inputs().unseenIDs)
        defaults.set(0, forKey: Self.quietToKeepKey)
        doneMarks = SessionDone.keepingQuiet(doneMarks, sessions: allHistory, held: held, quietDays: days, now: now)
    }

    // MARK: Held back

    private static let askingKey = "PCodeWorkspaceAskingSessions"

    /// Sessions whose last message asks the user something in plain text (`ClosingQuestion`).
    /// Saved, so that they aren't done for a moment at each launch.
    @Published private(set) var asking: Set<String> {
        didSet {
            guard asking != oldValue else { return }
            defaults.set(asking.sorted(), forKey: Self.askingKey)
            publish()
        }
    }
    private static let unfinishedKey = "PCodeWorkspaceUnfinishedChanges"
    /// Sessions whose own changes aren't committed or merged, and why. Saved too.
    @Published private(set) var unfinished: [String: String] {
        didSet {
            guard unfinished != oldValue else { return }
            defaults.set(unfinished, forKey: Self.unfinishedKey)
            publish()
        }
    }
    private static let boardWorkKey = "PCodeWorkspaceBoardWork"
    /// Sessions whose work the Board knows to be open, and why (`SidebarRowFacts.boardWork`).
    /// Saved too: checking them again takes a while after launch.
    var boardWork: [String: String] {
        didSet {
            guard boardWork != oldValue else { return }
            defaults.set(boardWork, forKey: Self.boardWorkKey)
            publish()
        }
    }

    private struct Hold: Sendable {
        /// When the session was last saved, and whether its last message asks something.
        var updated: Date?
        var asks = false
        /// When its record of changes was saved, when Git was asked, and what isn't finished.
        var changed: Date?
        var asked = Date.distantPast
        var unfinished: String?

        /// How long Git's answer about unmerged changes is good for.
        static let seconds: TimeInterval = 60
        /// One that hangs must not keep the rest from being looked at.
        static let gitSeconds: TimeInterval = 20

        static func find(_ id: String, updated: Date?, known: Hold?, fresh: Bool, root: URL) async -> Hold {
            var hold = known ?? Hold()
            if known == nil || hold.updated != updated {
                hold.updated = updated
                hold.asks = ClosingQuestion.ends(sessionID: id, root: root)
            }
            let file = root.appendingPathComponent(id, isDirectory: true).appendingPathComponent("changes.json").path
            let changed = (try? FileManager.default.attributesOfItem(atPath: file))?[.modificationDate] as? Date
            // Once finished it stays so, until the session changes more.
            let isStale = hold.unfinished != nil && (fresh || Date().timeIntervalSince(hold.asked) > seconds)
            guard hold.changed != changed || isStale else { return hold }
            (hold.changed, hold.asked, hold.unfinished) = (changed, Date(), nil)
            if changed != nil, let recorded = RecordedChanges.load(sessionID: id, sessions: root) {
                let answer = Task { await GitDiffProvider().unfinished(recorded) }
                // Stopped, Git counts as having failed.
                let limit = Task {
                    try await Task.sleep(for: .seconds(gitSeconds))
                    answer.cancel()
                }
                hold.unfinished = await answer.value
                limit.cancel()
            }
            return hold
        }
    }

    private var holds: [String: Hold] = [:]
    private var isFindingHolds = false
    private var nextFinds: [(fresh: Bool, then: () -> Void)] = []

    /// Look for what may still need the user in the sessions to do: a question, or changes that
    /// aren't finished. Reads files and asks Git, so it happens off the main thread. `fresh` asks
    /// Git again about what was unfinished a moment ago.
    func findHolds(root: URL = SessionInfo.root, fresh: Bool = false, then: @escaping () -> Void = {}) {
        guard hasLoaded else { return then() }
        guard !isFindingHolds else { return nextFinds.append((fresh, then)) }
        isFindingHolds = true
        let open = allHistory.filter { info in
            info.turns > 0 && !(doneMarks[info.id].map { $0.done && info.turns <= $0.turns } ?? false)
        }.map { (id: $0.id, updated: $0.updatedDate) }
        let known = holds
        Task.detached(priority: .userInitiated) {
            var found: [String: Hold] = [:]
            for (id, updated) in open {
                found[id] = await Hold.find(id, updated: updated, known: known[id], fresh: fresh, root: root)
            }
            let holds = found
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.holds = holds
                self.asking = Set(holds.filter(\.value.asks).keys)
                self.unfinished = holds.compactMapValues(\.unfinished)
                self.isFindingHolds = false
                then()
                let waiting = self.nextFinds
                self.nextFinds = []
                guard !waiting.isEmpty else { return }
                self.findHolds(root: root, fresh: waiting.contains(where: \.fresh)) { waiting.forEach { $0.then() } }
            }
        }
    }

    /// Off while sessions are marked done, which reads them as well.
    var notesReads = true

    /// Replies were read: that is use too, so an old session isn't done as soon as it is looked at.
    func noteRead(_ ids: Set<String>, now: Date = Date()) {
        guard notesReads else { return }
        var marks = doneMarks
        for id in ids {
            guard let info = historyByID[id] else { continue }
            let current = marks[id]
            if let current, current.done, info.turns <= current.turns { continue }
            // Fresh enough by itself: no need for a mark on every session read.
            guard !SessionDone.isRecent(mark: current, lastActivity: info.updatedDate, now: now, quietDays: 1)
            else { continue }
            marks[id] = DoneMark(
                done: false, at: now, turns: info.turns, automatic: true, needsAction: current?.needsAction ?? false,
                delivery: current?.delivery)
        }
        doneMarks = marks
    }

    /// Sessions marked done or reopened, for the To Do view (`SessionDone`).
    @Published private(set) var doneMarks: [String: DoneMark] {
        didSet {
            guard doneMarks != oldValue else { return }
            if let data = try? JSONEncoder().encode(doneMarks) {
                defaults.set(data, forKey: Self.doneMarksKey)
            }
            doneShare?.write(doneMarks, afterDays: doneAfterDays)
            publish()
        }
    }

    func startSharingDone() { doneShare?.start(doneMarks, afterDays: doneAfterDays) }

    static var savedDoneAfterDays: Int { savedDoneAfterDays(in: .standard) }

    static func savedDoneAfterDays(in defaults: UserDefaults) -> Int {
        SessionDone.quietDays(defaults.integer(forKey: doneAfterDaysKey))
    }

    /// Settings' choice: `open` is the running app's store, nil before it has one.
    static func saveDoneAfterDays(_ days: Int, open: HistoryStore?) {
        if let open {
            open.doneAfterDays = days
        } else {
            save(doneAfterDays: days, was: savedDoneAfterDays, in: .standard)
        }
    }

    private static func save(doneAfterDays days: Int, was before: Int, in defaults: UserDefaults) {
        defaults.set(days, forKey: doneAfterDaysKey)
        if days == 0, before > 0 { defaults.set(before, forKey: quietToKeepKey) }
    }

    /// Days without activity before the To Do view counts a session as done, 0 for never.
    @Published var doneAfterDays: Int {
        didSet {
            guard doneAfterDays != oldValue else { return }
            Self.save(doneAfterDays: doneAfterDays, was: oldValue, in: defaults)
            keepQuietDone()
            doneShare?.write(doneMarks, afterDays: doneAfterDays)
            publish()
        }
    }

    /// Settings' choice, off unless turned on: a verified delivery marks its session done.
    /// Landed work isn't the same as an answer the user has finished with.
    static let doneWhenDeliveredKey = "PCodeWorkspaceDoneWhenDelivered"
    /// Settings' choice, off unless turned on: leaving a reply that was just read marks its
    /// session done (`Workspace.settleReadSessions`).
    static let doneAfterReadingKey = "PCodeWorkspaceDoneAfterReading"

    /// The user's own decision, or `automatic` when a setting made it. It keeps what was delivered, so that can't undo a reopening.
    func setDone(
        _ done: Bool, sessionID: String, needsAction: Bool = false, automatic: Bool = false, now: Date = Date()
    ) {
        doneMarks[sessionID] = DoneMark(
            done: done, at: now, turns: savedTurns(sessionID), automatic: automatic, needsAction: needsAction,
            delivery: doneMarks[sessionID]?.delivery)
    }

    /// Decide many sessions by hand at once: every change to `doneMarks` saves and publishes.
    /// `needingAction` holds those that already need the user, `dates` when those not decided
    /// just now were.
    func setDone(
        _ decided: [String: Bool], needingAction: Set<String> = [], dates: [String: Date] = [:], now: Date = Date()
    ) {
        var marks = doneMarks
        for (id, done) in decided {
            marks[id] = DoneMark(
                done: done, at: dates[id] ?? now, turns: savedTurns(id), automatic: false,
                needsAction: needingAction.contains(id), delivery: marks[id]?.delivery)
        }
        doneMarks = marks
        // Written even when nothing changed: phones wait to hear that their choices arrived.
        doneShare?.write(marks, afterDays: doneAfterDays)
    }

    /// Read from disk too: a turn that just ended may not be in the loaded index yet, and
    /// would then look like one that came after the mark.
    private func savedTurns(_ id: String) -> Int {
        max(historyByID[id]?.turns ?? 0, SessionInfo.diskTurnCount(sessionID: id) ?? 0)
    }

    /// Follow what a check of each session's change found: whether a mark's session already
    /// needed the user, and changes verified as delivered. Those mark their session done if
    /// the user chose so, and are otherwise only noted, so that turning the setting on later
    /// doesn't act on an old delivery in a session that has moved on.
    func reviewed(_ items: some Sequence<ReviewItem>) {
        var marks = doneMarks
        for item in items {
            if let mark = marks[item.id], mark.needsAction == nil {
                marks[item.id]?.needsAction = item.snapshot.status.needsAction
            }
        }
        let marksDelivered = UserDefaults.standard.bool(forKey: Self.doneWhenDeliveredKey)
        for item in items where item.snapshot.isDeliveredChange {
            // Not loaded yet: the next check tries again.
            guard historyByID[item.id] != nil, marks[item.id]?.delivery != item.changeKey else { continue }
            guard marksDelivered else {
                // Not done, and dated so that it does not count as recent use.
                marks[item.id, default: DoneMark(done: false, at: .distantPast, turns: 0, automatic: true)]
                    .delivery = item.changeKey
                continue
            }
            let date = item.snapshot.changedAt.map(Date.init(timeIntervalSince1970:)) ?? item.checkedAt
            if let mark = SessionDone.delivered(
                item.changeKey, at: date, turns: savedTurns(item.id), current: marks[item.id]) {
                marks[item.id] = mark
            }
        }
        if marks != doneMarks { doneMarks = marks }
    }

    func forgetDone(_ ids: Set<String>) {
        if let kept = Unread.pruning(doneMarks, gone: ids) { doneMarks = kept }
    }
}

extension Workspace {
    /// Fold pin/unpin changes recorded by `pcode mobile` (`mobile-pinned.json`) into the Mac app.
    func applyMobilePinned() {
        if serviceOwner !== self { return serviceOwner.applyMobilePinned() }
        let history = resources.sessionHistory
        let pending = history.pendingMobilePins()
        guard !pending.isEmpty else { return }
        let maxUpdated = pending.map(\.entry.updated).max() ?? history.mobilePinnedApplied
        var needsReload = false
        history.batchMobilePinApply(maxUpdated) {
            for (id, mark) in pending {
                let diskState = SessionInfo.diskReadState(sessionID: id)
                if diskState?.archived
                    ?? history.archivedHistory.contains(where: { $0.id == id }) {
                    continue
                }
                let pane = panes.first(where: { $0.sessionID == id })
                let liveHost = HostStatus.liveStatus(forSessionID: id)
                let known = history.historyByID[id] != nil
                guard diskState != nil || pane != nil || liveHost != nil || known else { continue }
                guard history.isStarred(id) != mark.pinned else { continue }
                for workspace in presentations {
                    workspace.peek.clearHover(sessionID: id)
                    if workspace.selectedPane?.sessionID == id {
                        workspace.sidebarList.releasePosition()
                    }
                }
                history.setStarred(mark.pinned, sessionID: id)
                if !known, pane == nil { needsReload = true }
            }
        }
        if needsReload { history.scheduleReload() }
    }
}
