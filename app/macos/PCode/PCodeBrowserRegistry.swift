import Combine
import Foundation

struct PCodeBrowserEntry: Identifiable {
    let id: UUID
    let tab: PCodeBrowserTab
    let store: PCodeInspectorBrowserStore
    /// The user's name for the tab if they gave one, else the page's.
    let title: String
    let url: String
    let profileName: String
    let projectPath: String?
    let sessionID: UUID?
    let sessionName: String?
    let pinned: Bool
    /// A user-made folder in the Tabs view. Folders never pick a profile.
    var folder: String? = nil
    /// Stable opening order for the Tabs view; recency only orders `entries`.
    var order = 0
    /// The space whose sidebar lists this tab. Connected tabs instead follow project membership.
    var spaceID: UUID? = nil
    /// Set when the user renamed the tab; clearing it shows the page title again.
    var customTitle: String? = nil
    /// The favourite this tab was opened from; such tabs live in the Favourites grid.
    var favoriteID: UUID? = nil

    @MainActor var canAutomaticallySelect: Bool {
        store.activeTabID == id || store.canAutomaticallySwitchTabs
    }

    /// Whether the sidebar shows this tab while `space` is active.
    func belongs(to space: UUID?) -> Bool {
        sessionID != nil || spaceID == nil || spaceID == space
    }

    @MainActor
    func belongs(to space: PCodeSpace) -> Bool {
        if sessionID != nil, let projectPath { return space.includesProject(projectPath) }
        return belongs(to: space.id)
    }

    func matches(_ query: String) -> Bool {
        let fields = [title, url, profileName, projectPath ?? "", sessionName ?? "", folder ?? ""]
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { term in
            fields.contains { $0.localizedCaseInsensitiveContains(String(term)) }
        }
    }
}

/// Only live object references link tabs to sessions; those links never reach disk.
/// A tab's `projectPath` comes solely from its connected session store.
@MainActor
final class PCodeBrowserRegistry: ObservableObject {
    @Published private(set) var entries: [PCodeBrowserEntry] = []
    /// Pinned tabs whose pages are closed; they reopen when clicked.
    @Published private(set) var dormant: [PCodeBrowserDormantTab] = []
    @Published private(set) var state = PCodeBrowserSpacesState()

    var spaces: [PCodeSpace] { state.spaces }
    /// The favourites the active space shows: its own plus the shared ones.
    var favorites: [PCodeBrowserFavorite] { favorites(in: activeSpaceID) }
    func favorites(in space: UUID) -> [PCodeBrowserFavorite] {
        state.favorites.filter { $0.isVisible(in: space) }
    }
    /// Every space's favourites.
    var allFavorites: [PCodeBrowserFavorite] { state.favorites }
    var libraryBookmarks: [PCodeBrowserLibraryBookmark] { state.libraryBookmarks }
    var archive: [PCodeBrowserArchivedTab] { state.archive }
    var activeSpaceID: UUID { state.activeSpaceID ?? state.spaces[0].id }
    var activeSpace: PCodeSpace { state.spaces.first { $0.id == activeSpaceID } ?? state.spaces[0] }

    private struct Metadata {
        var pinned = false
        var recency: Int
        var folder: String?
        var order: Int
        var spaceID: UUID?
        var customTitle: String?
        var favoriteID: UUID?
        var lastActive: Date
        /// What a pinned tab reopens to after its page closes, refreshed while it's open.
        var lastURL: String?
        var lastTitle: String?
        var profileID: UUID = PCodeBrowserProfile.defaultID
    }

    /// Everything but `profileID` and `pinned` is optional so older tab files still load.
    private struct SavedTab: Codable, Equatable {
        let profileID: UUID
        let url: String?
        let pinned: Bool
        var folder: String? = nil
        var order: Int? = nil
        var spaceID: UUID? = nil
        var customTitle: String? = nil
        var favoriteID: UUID? = nil
        var lastActive: Date? = nil
        /// Recency also includes connected tabs; it doesn't identify a Space's selected page.
        var selected: Bool? = nil
        /// A pinned tab saved without a live page.
        var dormant: Bool? = nil
    }

    private nonisolated static var defaultFile: URL? {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return nil }
        return PCodeBrowserHistory.defaultDirectory.deletingLastPathComponent()
            .appendingPathComponent("browser-tabs.json")
    }

    /// `browser-tabs.json` keeps its old shape; spaces live beside it.
    nonisolated static func spacesFile(for file: URL) -> URL {
        file.deletingLastPathComponent()
            .appendingPathComponent(file.deletingPathExtension().lastPathComponent + "-spaces.json")
    }

    private let file: URL?
    private let hasSavedTabs: Bool
    private let spacesFile: URL?
    /// Injectable for auto-archive tests.
    var now: () -> Date = Date.init
    /// Whether the global Browser space/window is currently visible on screen.
    /// Defaults to `true` so standalone unit tests treat `global.activeTab` as visible
    /// unless configured otherwise.
    var isGlobalBrowserVisible: () -> Bool = { true }
    /// Active tab IDs currently mounted in the global Browser's split view (empty when unsplit).
    var globalBrowserSplitTabIDs: () -> Set<UUID> = { [] }
    /// Warms WebKit content blocking when the global Browser is visible and blocking is enabled.
    /// Overridable in tests to assert launch deferral without touching the shared blocker.
    var prepareContentBlocker: () -> Void = { PCodeBrowserContentBlocker.shared.prepareIfNeeded() }
    private var lastGlobalBrowserVisible: Bool?
    private var lastDisplayedTabIDs = Set<UUID>()
    private var restored = false
    // A window borrows its Space's store. Hiding the Space never retires its pages.
    // Direct sync(global:sessions:) callers may instead supply one store for every Space.
    private let settings: PCodeBrowserSettingsStore?
    private var pooled: [UUID: PCodeInspectorBrowserStore] = [:]
    private var injected: PCodeInspectorBrowserStore?
    var globalStores: [PCodeInspectorBrowserStore] { injected.map { [$0] } ?? Array(pooled.values) }
    private var global: PCodeInspectorBrowserStore? { injected ?? pooled[activeSpaceID] ?? pooled.values.first }

    // Detached browser windows can outlive their originating Space. Keep these
    // redirects only until shutdown, when all detached pages have returned.
    private var deletedHomes: [UUID: UUID] = [:]

    func resolvedSpaceID(_ id: UUID) -> UUID {
        spaces.contains { $0.id == id } ? id : deletedHomes[id] ?? activeSpaceID
    }

    func globalStore(for requestedID: UUID) -> PCodeInspectorBrowserStore {
        let id = resolvedSpaceID(requestedID)
        if let store = injected ?? pooled[id] { return store }
        let store = PCodeInspectorBrowserStore(projectPath: nil, supportsAgent: false, settings: settings)
        pooled[id] = store
        observe(store)
        return store
    }

    func spaceID(for store: PCodeInspectorBrowserStore) -> UUID? {
        pooled.first { $0.value === store }?.key
    }

    private var sessions: [(id: UUID, name: () -> String, store: PCodeInspectorBrowserStore)] = []
    private var subscriptions: [AnyCancellable] = []
    private var tabSubscriptions: [UUID: AnyCancellable] = [:]
    private var metadata: [UUID: Metadata] = [:]
    private var clock = 0
    private var opened = 0
    private var activations: [UUID: Int] = [:]
    private var refreshPending = false
    private var pendingSave: DispatchWorkItem?
    private var snapshot: [SavedTab] = []
    /// Closed tabs for ⇧⌘T, newest last.
    private(set) var closedTabs: [PCodeBrowserClosedTab] = []
    /// The sidebar's visible rows, top to bottom, as the navigator last drew them (for ⌘1–9).
    /// Before a navigator has drawn, pinned tabs then the Tabs view's opening order for the active space.
    var sidebarRows: [UUID] {
        get { sidebarRows(in: activeSpace) }
        set { drawnSidebarRows[activeSpaceID] = newValue }
    }
    private var drawnSidebarRows: [UUID: [UUID]] = [:]

    func setSidebarRows(_ rows: [UUID], in space: UUID) { drawnSidebarRows[space] = rows }

    func sidebarRows(in space: PCodeSpace) -> [UUID] {
        let visible = entries.filter { $0.favoriteID == nil && $0.belongs(to: space) }
        if let rows = drawnSidebarRows[space.id] {
            let live = Set(visible.map(\.id))
            return rows.filter(live.contains)
        }
        return visible.sorted { ($0.pinned ? 1 : 0, $0.order) > ($1.pinned ? 1 : 0, $1.order) }.map(\.id)
    }
    /// Tabs being closed into the Archive; excluded from the ⇧⌘T closed-tab stack.
    private var archivingTabIDs: Set<UUID> = []

    func popClosedTab(id: UUID? = nil, in space: UUID? = nil) -> PCodeBrowserClosedTab? {
        if refreshPending { refresh() }
        // An explicit palette choice may cross Spaces. The keyboard shortcut must not.
        guard let index = closedTabs.lastIndex(where: { tab in
            if let id { return tab.id == id }
            return space == nil || tab.spaceID == nil || tab.spaceID == space
        }) else { return nil }
        return closedTabs.remove(at: index)
    }
    private var savedState: PCodeBrowserSpacesState?
    private var archiveTimer: Timer?

    init(file: URL? = PCodeBrowserRegistry.defaultFile, spacesFile: URL? = nil,
         settings: PCodeBrowserSettingsStore? = nil,
         isGlobalBrowserVisible: @escaping () -> Bool = { true },
         globalBrowserSplitTabIDs: @escaping () -> Set<UUID> = { [] }) {
        self.isGlobalBrowserVisible = isGlobalBrowserVisible
        self.globalBrowserSplitTabIDs = globalBrowserSplitTabIDs
        self.settings = settings
        self.file = file
        self.hasSavedTabs = file.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        self.spacesFile = spacesFile ?? file.map(Self.spacesFile(for:))
        // Workspace selection (and therefore the first store) must see the persisted IDs.
        if let url = self.spacesFile, let data = try? Data(contentsOf: url),
           let loaded = try? JSONDecoder().decode(PCodeBrowserSpacesState.self, from: data) {
            state = loaded
            savedState = loaded.saved
        }
    }

    private var draining: [PCodeInspectorBrowserStore] = []
    private(set) var started = false

    private func prepareContentBlockerIfEnabled(for global: PCodeInspectorBrowserStore) {
        if global.settings.contentBlocking.enabled {
            prepareContentBlocker()
        }
    }

    /// Whether `tabID` in `global` is currently displayed on screen (either as the unsplit active
    /// tab or mounted in an active Browser split).
    private func isGlobalTabDisplayed(_ tabID: UUID, global: PCodeInspectorBrowserStore) -> Bool {
        guard isGlobalBrowserVisible() else { return false }
        let splitIDs = globalBrowserSplitTabIDs()
        if !splitIDs.isEmpty {
            return splitIDs.contains(tabID)
        }
        return global === self.global && global.activeTabID == tabID
    }

    func start(workspace: PCodeWorkspace) {
        guard !started else { return }
        started = true
        // The active Space is a command target, not a visibility predicate:
        // a second display may still be showing a page in another Space.
        isGlobalBrowserVisible = { [weak workspace] in
            workspace?.presentations.contains { $0.isGlobalBrowserVisible } == true
        }
        globalBrowserSplitTabIDs = { [weak workspace] in
            var ids = Set<UUID>()
            for scene in workspace?.presentations ?? [] where scene.isGlobalBrowserVisible {
                if scene.globalBrowserSplitTabIDs.isEmpty {
                    ids.insert(scene.globalBrowserStore.activeTabID)
                } else {
                    ids.formUnion(scene.globalBrowserSplitTabIDs)
                }
            }
            return ids
        }
        if isGlobalBrowserVisible() { prepareContentBlockerIfEnabled(for: workspace.globalBrowserStore) }
        sync(workspace: workspace)
        restore()
        archiveInactiveTabs()
        archiveTimer = Timer.scheduledTimer(withTimeInterval: 10 * 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                _ = self?.archiveInactiveTabs()
                _ = self?.unloadInactiveTabs()
            }
        }
        watchMemoryPressure()
    }

    private var displayedTabIDs: Set<UUID> {
        guard isGlobalBrowserVisible() else { return [] }
        let ids = globalBrowserSplitTabIDs()
        if !ids.isEmpty { return ids }
        // With no window provider, only the selected Space is showing.
        return global.map { [$0.activeTabID] } ?? []
    }

    /// Record both edges of visibility. A hidden Space's selected tab may be
    /// unloaded; a tab still visible in a different window must not be.
    func globalBrowserVisibilityDidChange() {
        let visible = isGlobalBrowserVisible()
        let shown = displayedTabIDs
        let changed = shown.symmetricDifference(lastDisplayedTabIDs)
        let becameVisible = visible && lastGlobalBrowserVisible != true
        lastGlobalBrowserVisible = visible
        lastDisplayedTabIDs = shown
        if refreshPending { refresh() }
        if becameVisible, let global { prepareContentBlockerIfEnabled(for: global) }
        for id in changed { metadata[id]?.lastActive = now() }
        // A split may publish its pair before selection lands. Only eagerly load a
        // displayed selection; mounting the other pane loads its page on demand.
        // Recheck even for the same pair when the focused store changes.
        for store in globalStores where shown.contains(store.activeTabID) {
            store.activeTab.hydrate()
        }
    }

    func sync(workspace: PCodeWorkspace) {
        guard started else { return }
        sync(global: workspace.globalBrowserStore, sessions: workspace.panes.map { pane in
            // The window that triggered a sync may close before the next refresh.
            (pane.id, { [weak owner = workspace.serviceOwner, weak pane] in
                guard let owner, let pane else { return "" }
                return owner.displayTitle(for: pane)
            }, pane.browserStore)
        })
        for pane in workspace.panes {
            pane.$title.dropFirst().sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &subscriptions)
        }
    }

    func sync(
        global: PCodeInspectorBrowserStore,
        sessions: [(id: UUID, name: () -> String, store: PCodeInspectorBrowserStore)]
    ) {
        if pooled.isEmpty { injected = global }
        if lastGlobalBrowserVisible == nil {
            lastGlobalBrowserVisible = isGlobalBrowserVisible()
            lastDisplayedTabIDs = displayedTabIDs
        }
        // An agent action may still hold the tab lock after the pane disappears.
        // Keep those pages indexed without a connection until the transfer completes.
        for old in self.sessions where !sessions.contains(where: { $0.store === old.store }) {
            if old.store.tabs.contains(where: \.agentActionLockHeld) { draining.append(old.store) }
        }
        self.sessions = sessions
        subscriptions.removeAll()
        for store in globalStores + sessions.map(\.store) { observe(store) }
        global.settings.$settings.dropFirst().sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &subscriptions)
        refresh()
    }

    private func observe(_ store: PCodeInspectorBrowserStore) {
        store.openedChildTab.sink { [weak self] pair in
            guard let self, let opener = self.metadata[pair.opener] else { return }
            self.move(pair.child, toFolder: opener.folder)
            self.metadata[pair.child]?.spaceID = opener.spaceID
            self.refresh()
        }.store(in: &subscriptions)
        store.$tabs.dropFirst().sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &subscriptions)
        store.$activeTabID.dropFirst().sink { [weak self, weak store] id in
            // Published fires before the change: the tab being left was in use until now.
            if let self, let store,
               !self.isGlobal(store) || self.isGlobalTabDisplayed(store.activeTabID, global: store) {
                self.metadata[store.activeTabID]?.lastActive = self.now()
            }
            self?.markRecent(id)
            self?.scheduleRefresh()
        }.store(in: &subscriptions)
    }

    /// Selection and moves can arrive in the same run loop as a session switch.
    func mostRecentTab(sessionID: UUID) -> PCodeBrowserEntry? {
        if refreshPending { refresh() }
        return entries.first { $0.sessionID == sessionID }
    }

    func togglePin(_ id: UUID) {
        if refreshPending { refresh() }
        metadata[id]?.pinned.toggle()
        refresh()
    }

    func setPinned(_ ids: [UUID], _ pinned: Bool) {
        if refreshPending { refresh() }
        for id in ids { metadata[id]?.pinned = pinned }
        refresh()
    }

    /// Blank or whitespace names clear the folder.
    func move(_ id: UUID, toFolder folder: String?) {
        move([id], toFolder: folder)
    }

    func move(_ ids: [UUID], toFolder folder: String?) {
        if refreshPending { refresh() }
        let name = Self.folderName(folder)
        for id in ids { metadata[id]?.folder = name }
        refresh()
    }

    /// Put `ids` directly above `target` in the Tabs view (or at the bottom for nil),
    /// in the given top-to-bottom order. Folders and pins are left to the caller.
    /// Closed pinned tabs keep their slot in the numbering.
    func reorder(_ ids: [UUID], before target: UUID?) {
        if refreshPending { refresh() }
        var seen = Set<UUID>()
        let moving = ids.filter { $0 != target && metadata[$0] != nil && seen.insert($0).inserted }
        guard !moving.isEmpty else { return }
        let orders = metadata.mapValues(\.order).merging(dormant.map { ($0.id, $0.order) }) { live, _ in live }
        var ordered = orders.filter { !seen.contains($0.key) }.sorted { $0.value > $1.value }.map(\.key)
        let index = target.flatMap { ordered.firstIndex(of: $0) } ?? ordered.count
        ordered.insert(contentsOf: moving, at: index)
        // The Tabs view sorts by descending order, so the top row gets the highest number.
        var renumbered = [UUID: Int]()
        for (position, id) in ordered.enumerated() { renumbered[id] = ordered.count - position }
        for id in metadata.keys { metadata[id]?.order = renumbered[id] ?? 0 }
        dormant = dormant.map { $0.with(order: renumbered[$0.id] ?? $0.order) }
        opened = max(opened, ordered.count)
        refresh()
    }

    /// Arc-style tidy: file tabs that share a site into a folder named after it.
    /// A lone tab from a site stays where it is.
    func groupBySite(_ ids: [UUID]) {
        if refreshPending { refresh() }
        let wanted = Set(ids)
        let bySite = Dictionary(grouping: entries.filter { wanted.contains($0.id) }) { Self.siteFolder($0.url) }
        for (site, members) in bySite where members.count > 1 {
            guard let site else { continue }
            for entry in members { metadata[entry.id]?.folder = site }
        }
        refresh()
    }

    nonisolated static func siteFolder(_ url: String) -> String? {
        guard var host = URL(string: url)?.host?.lowercased(), !host.isEmpty else { return nil }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host
    }

    /// Folders exist only while they hold tabs, so renaming moves every member.
    func renameFolder(_ old: String, to new: String?, in space: PCodeSpace? = nil) {
        if refreshPending { refresh() }
        let name = Self.folderName(new)
        for entry in entries where entry.folder == old {
            if let space, !entry.belongs(to: space) { continue }
            metadata[entry.id]?.folder = name
        }
        refresh()
    }

    private static func folderName(_ name: String?) -> String? {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Blank clears the custom title so the page's own shows again. Works on closed pinned tabs too.
    func rename(_ id: UUID, to title: String?) {
        if refreshPending { refresh() }
        let name = Self.folderName(title)
        if metadata[id] != nil {
            metadata[id]?.customTitle = name
        } else if let index = dormant.firstIndex(where: { $0.id == id }) {
            dormant[index] = dormant[index].with(customTitle: name)
        }
        refresh()
    }

    /// Switch the page now, but coalesce recency updates with the store's other notifications.
    func selectTab(_ id: UUID, in store: PCodeInspectorBrowserStore) {
        // The activeTabID subscription handles ordinary switches. It won't fire when
        // focusing an already active page, or after a draining store lost its subscriptions.
        let needsRecency = store.activeTabID == id || draining.contains { $0 === store }
        store.selectTab(id)
        if needsRecency, store.activeTabID == id {
            markRecent(id)
            scheduleRefresh()
        }
    }

    func touch(_ id: UUID) {
        if refreshPending { refresh() }
        markRecent(id)
        refresh()
    }

    private func markRecent(_ id: UUID) {
        clock += 1
        // Selection can arrive before the deferred refresh discovers the new tab.
        activations[id] = clock
    }

    /// Combine publishes before mutation. Wait for both sides of a transfer to settle
    /// before dropping metadata for closed tabs, including the last tab in a store.
    private func scheduleRefresh() {
        guard !refreshPending else { return }
        refreshPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.refreshPending else { return }
            self.refresh()
        }
    }

    func refresh() {
        guard let global else { return }
        refreshPending = false
        let time = now()
        var live = Set<UUID>()
        var result: [PCodeBrowserEntry] = []
        func collect(_ store: PCodeInspectorBrowserStore, sessionID: UUID?, sessionName: String?) {
            let owner = spaceID(for: store)
            for tab in store.tabs where !tab.isClosed && live.insert(tab.id).inserted {
                if tabSubscriptions[tab.id] == nil {
                    tabSubscriptions[tab.id] = tab.objectWillChange.sink { [weak self] in self?.scheduleRefresh() }
                }
                guard !tab.isPlaceholder else { continue }
                if metadata[tab.id] == nil {
                    clock += 1
                    let rank = store.activeTabID == tab.id ? clock : -clock
                    if let revived = dormant.firstIndex(where: { $0.id == tab.id }) {
                        // A tab counted as closed came back (a slow transfer): it keeps its pin.
                        let old = dormant.remove(at: revived)
                        metadata[tab.id] = Metadata(
                            pinned: true, recency: rank, folder: old.folder,
                            order: old.order, spaceID: old.spaceID, customTitle: old.customTitle, lastActive: time)
                    } else {
                        opened += 1
                        let initialSpaceID: UUID
                        if sessionID != nil, let path = store.projectPath, injected == nil {
                            // A connected tab's Space is only a fallback for reopening it
                            // standalone. Membership, not the login, decides visibility.
                            initialSpaceID = activeSpace.includesProject(path) ? activeSpaceID
                                : state.spaces.first { $0.includesProject(path) }?.id ?? activeSpaceID
                        } else if sessionID != nil {
                            initialSpaceID = matchingSpaceID(forProfileID: tab.historyProfileID) ?? activeSpaceID
                        } else {
                            initialSpaceID = owner ?? activeSpaceID
                        }
                        metadata[tab.id] = Metadata(recency: rank, order: opened,
                                                    spaceID: initialSpaceID, lastActive: time)
                    }
                }
                // Transfers (including a retiring session) keep the page and its identity,
                // but a standalone tab must be filed where its store can display it.
                if let owner { metadata[tab.id]?.spaceID = owner }
                // The tab on screen is in use, however long it sits there.
                // Throttle passive bumps while active so noisy tab updates don't rewrite disk every tick.
                if let rank = activations[tab.id] { metadata[tab.id]?.recency = rank }
                if activations[tab.id] != nil {
                    metadata[tab.id]?.lastActive = time
                } else if isGlobal(store) ? isGlobalTabDisplayed(tab.id, global: store) : store.activeTabID == tab.id,
                          metadata[tab.id].map({ abs(time.timeIntervalSince($0.lastActive)) >= 60 }) ?? true {
                    metadata[tab.id]?.lastActive = time
                }
                metadata[tab.id]?.profileID = tab.historyProfileID
                if let url = Self.safeURL(tab.currentURLString) { metadata[tab.id]?.lastURL = url }
                if !tab.pageTitle.isEmpty { metadata[tab.id]?.lastTitle = tab.pageTitle }
                guard let info = metadata[tab.id] else { continue }
                result.append(PCodeBrowserEntry(
                    id: tab.id, tab: tab, store: store, title: info.customTitle ?? tab.displayTitle,
                    url: tab.displayedURLString, profileName: store.profile(for: tab).name,
                    projectPath: sessionID != nil ? store.projectPath : nil,
                    sessionID: sessionID, sessionName: sessionName, pinned: info.pinned,
                    folder: info.folder, order: info.order, spaceID: info.spaceID, customTitle: info.customTitle,
                    favoriteID: info.favoriteID))
            }
        }
        for store in globalStores { collect(store, sessionID: nil, sessionName: nil) }
        for session in sessions { collect(session.store, sessionID: session.id, sessionName: session.name()) }
        draining.removeAll { !$0.tabs.contains(where: \.agentActionLockHeld) }
        for store in draining { collect(store, sessionID: nil, sessionName: nil) }
        activations.removeAll()
        // Only a closed tab can come back with ⇧⌘T; one moving between stores stays live,
        // tabs torn down with a closed session's store weren't closed by the user,
        // and pinned/archived/deleted-profile tabs have their own lifecycle.
        let tracked = globalStores + sessions.map(\.store)
        for entry in entries where !live.contains(entry.id) && entry.tab.isClosed
            && tracked.contains(where: { $0 === entry.store }) {
            if archivingTabIDs.contains(entry.id) { continue }
            if let info = metadata[entry.id], info.pinned, info.favoriteID == nil, info.lastURL != nil { continue }
            guard global.settings.profile(id: entry.tab.historyProfileID) != nil else { continue }
            guard let closed = PCodeBrowserClosedTab(entry: entry, profileID: entry.tab.historyProfileID) else { continue }
            closedTabs.append(closed)
            if closedTabs.count > PCodeBrowserClosedTab.limit { closedTabs.removeFirst() }
        }
        archivingTabIDs.removeAll()
        closedTabs.removeAll { global.settings.profile(id: $0.profileID) == nil }
        tabSubscriptions = tabSubscriptions.filter { live.contains($0.key) }
        // Closing a pinned tab only unloads it: it stays in the pinned section.
        var nextDormant = dormant
        for (id, info) in metadata where !live.contains(id) && info.pinned && info.favoriteID == nil {
            guard let url = info.lastURL else { continue }
            nextDormant.append(PCodeBrowserDormantTab(
                id: id, url: url, profileID: info.profileID, spaceID: info.spaceID, customTitle: info.customTitle,
                pageTitle: info.lastTitle, folder: info.folder, order: info.order))
        }
        let spaceIDs = Set(state.spaces.map(\.id))
        nextDormant.removeAll { global.settings.profile(id: $0.profileID) == nil }
        nextDormant = nextDormant.map { spaceIDs.contains($0.spaceID ?? UUID()) ? $0 : $0.with(spaceID: activeSpaceID) }
        if nextDormant != dormant { dormant = nextDormant }
        if state.favorites.contains(where: { global.settings.profile(id: $0.profileID) == nil })
            || state.libraryBookmarks.contains(where: { global.settings.profile(id: $0.profileID) == nil })
            || state.archive.contains(where: { global.settings.profile(id: $0.profileID) == nil }) {
            var pruned = state
            pruned.favorites.removeAll { global.settings.profile(id: $0.profileID) == nil }
            pruned.libraryBookmarks.removeAll { global.settings.profile(id: $0.profileID) == nil }
            pruned.archive.removeAll { global.settings.profile(id: $0.profileID) == nil }
            state = pruned
        }
        metadata = metadata.filter { live.contains($0.key) }
        result.sort { (metadata[$0.id]?.recency ?? 0) > (metadata[$1.id]?.recency ?? 0) }
        // Tab publishers also fire for console output and other unrelated state.
        if !entries.elementsEqual(result, by: { old, new in
            old.tab === new.tab && old.store === new.store && old.title == new.title && old.url == new.url
                && old.profileName == new.profileName && old.projectPath == new.projectPath
                && old.sessionID == new.sessionID && old.sessionName == new.sessionName && old.pinned == new.pinned
                && old.folder == new.folder && old.order == new.order && old.spaceID == new.spaceID
                && old.customTitle == new.customTitle && old.favoriteID == new.favoriteID
        }) {
            entries = result
        }
        // Ordinary tab switches change the displayed selection without changing
        // the layout. Remember the actual page to stamp when Browser is hidden.
        if lastGlobalBrowserVisible == true, isGlobalBrowserVisible() {
            lastDisplayedTabIDs = displayedTabIDs
        }
        scheduleSave(result)
    }

    private func scheduleSave(_ result: [PCodeBrowserEntry]) {
        guard file != nil else { return }
        let liveTabs = result.map { entry in
            SavedTab(profileID: entry.tab.historyProfileID, url: Self.safeURL(entry.url),
                     pinned: entry.pinned, folder: entry.folder, order: entry.order,
                     spaceID: entry.spaceID, customTitle: entry.customTitle, favoriteID: entry.favoriteID,
                     lastActive: metadata[entry.id]?.lastActive,
                     selected: isGlobal(entry.store) && entry.store.activeTabID == entry.id ? true : nil)
        }
        let closedPins = dormant.map {
            SavedTab(profileID: $0.profileID, url: $0.url, pinned: true,
                     folder: $0.folder, order: $0.order, spaceID: $0.spaceID, customTitle: $0.customTitle,
                     dormant: true)
        }
        let saved = liveTabs + closedPins
        guard saved != snapshot || state.saved != savedState else { return }
        snapshot = saved
        savedState = state.saved
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.save() }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    /// Never persist the editable address field or page title: either can contain
    /// secrets even after the navigation URL itself has been scrubbed.
    nonisolated static func safeURL(_ string: String) -> String? {
        guard let url = URL(string: string), let host = url.host, !host.isEmpty else { return nil }
        return PCodeBrowserHistory.key(for: url)
    }

    func restore() {
        guard !restored, let global, let file else { return }
        restored = true
        guard let data = try? Data(contentsOf: file),
              let saved = try? JSONDecoder().decode([SavedTab].self, from: data) else { return }
        var placeholders: [UUID: PCodeInspectorBrowserStore] = [:]
        var selections: [UUID: (store: PCodeInspectorBrowserStore, tab: UUID, explicit: Bool)] = [:]
        // The file lists tabs by recency; `order` restores the Tabs view's opening order.
        // Files from before `order` existed fall back to oldest-used first.
        var restoredOrder = [Int: Int]()
        for index in saved.indices.sorted(by: { saved[$0].order ?? -$0 < saved[$1].order ?? -$1 }) {
            opened += 1
            restoredOrder[index] = opened
        }
        let spaceIDs = Set(state.spaces.map(\.id))
        let favorites = Dictionary(state.favorites.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // Files from before spaces put every tab in the first space.
        func space(_ id: UUID?) -> UUID { id.flatMap { spaceIDs.contains($0) ? $0 : nil } ?? state.spaces[0].id }
        let time = now()
        var closedPins: [PCodeBrowserDormantTab] = []
        for (index, record) in saved.enumerated().reversed() where global.settings.profile(id: record.profileID) != nil {
            let url = record.url.flatMap(Self.safeURL)
            let order = restoredOrder[index] ?? 0
            let customTitle = Self.folderName(record.customTitle)
            if record.dormant == true {
                guard record.pinned, let url else { continue }
                closedPins.append(PCodeBrowserDormantTab(
                    id: UUID(), url: url, profileID: record.profileID, spaceID: space(record.spaceID),
                    customTitle: customTitle, pageTitle: nil, folder: Self.folderName(record.folder), order: order))
                continue
            }
            // Before per-Space stores, unsharing a favourite changed its home but
            // left the live tab's old Space in the tab file.
            let favorite = record.favoriteID.flatMap { favorites[$0] }
            let home = space(favorite?.spaceID ?? record.spaceID)
            let destination = globalStore(for: home)
            if destination.isPristineBlank { placeholders[destination.activeTabID] = destination }
            let tab = destination.newTab(profileID: record.profileID, activate: false)
            // The oldest page is inserted first. Keep replacing the fallback
            // until we reach the saved selection (or the newest legacy page).
            let key = destination.storeID
            if selections[key]?.explicit != true || record.selected == true {
                selections[key] = (destination, tab.id, record.selected == true)
            }
            clock += 1
            metadata[tab.id] = Metadata(
                pinned: record.pinned, recency: clock,
                folder: Self.folderName(record.folder), order: order, spaceID: home,
                customTitle: customTitle, favoriteID: favorite?.id,
                // A file from before auto-archive must not archive everything at once.
                lastActive: record.lastActive ?? time, lastURL: url, profileID: record.profileID)
            // Built on first look (or agent use), so many saved tabs don't start a WebKit process each.
            if let url, let parsed = URL(string: url) { tab.openDeferred(parsed) }
        }
        dormant = closedPins.reversed()
        if isGlobalBrowserVisible() { prepareContentBlockerIfEnabled(for: global) }
        for (store, tab, _) in selections.values {
            store.selectTab(tab)
            // Restoring a background selection isn't a new visit.
            activations[tab] = nil
        }
        for (placeholder, store) in placeholders { store.closeTab(placeholder) }
        lastDisplayedTabIDs = displayedTabIDs
        for store in globalStores where lastDisplayedTabIDs.contains(store.activeTabID) {
            store.activeTab.hydrate()
        }
        refresh()
    }

    /// Stop observing before stores replace their live pages with teardown blanks.
    func stop() {
        flush()
        // A later start() restores from the file; stale ids here would duplicate closed pins.
        metadata.removeAll()
        dormant.removeAll()
        activations.removeAll()
        snapshot.removeAll()
        archiveTimer?.invalidate()
        archiveTimer = nil
        subscriptions.removeAll()
        tabSubscriptions.removeAll()
        refreshPending = false
        for store in pooled.values { store.teardown() }
        pooled.removeAll()
        lastGlobalBrowserVisible = nil
        lastDisplayedTabIDs.removeAll()
        deletedHomes.removeAll()
        drawnSidebarRows.removeAll()
        injected = nil
        sessions.removeAll()
        draining.removeAll()
        started = false
        entries.removeAll()
        restored = false
    }

    func flush() {
        guard global != nil, file != nil else { return }
        refresh()
        pendingSave?.cancel()
        save()
    }

    private func save() {
        pendingSave = nil
        guard let file else { return }
        // Workspace construction can resolve a store before start() restores the
        // shared snapshot. An early flush must not overwrite tabs from last launch.
        guard restored || injected != nil || !hasSavedTabs else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
            if let spacesFile, let savedState {
                try JSONEncoder().encode(savedState).write(to: spacesFile, options: .atomic)
            }
        } catch {
            NSLog("Could not save browser tabs: %@", error.localizedDescription)
        }
    }

    // MARK: - Spaces

    private func updateState(_ change: (inout PCodeBrowserSpacesState) -> Void) {
        var next = state
        change(&next)
        next.normalize()
        guard next != state else { return }
        state = next
        refresh()
    }

    func selectSpace(_ id: UUID) {
        updateState { $0.activeSpaceID = id }
    }

    /// Returns the new space, which becomes active.
    @discardableResult
    func addSpace(name: String, icon: String? = nil, color: PCodeSpaceColor? = nil,
                  profileID: UUID? = nil) -> PCodeSpace {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let used = Set(state.spaces.compactMap(\.color))
        let space = PCodeSpace(
            name: trimmed.isEmpty ? "Space \(state.spaces.count + 1)" : trimmed, icon: icon,
            color: color ?? PCodeSpaceColor.allCases.first { !used.contains($0) } ?? .gray,
            profileID: profileID)
        updateState {
            $0.spaces.append(space)
            $0.activeSpaceID = space.id
        }
        return space
    }

    func updateSpace(_ id: UUID, _ change: (inout PCodeSpace) -> Void) {
        updateState { state in
            guard let index = state.spaces.firstIndex(where: { $0.id == id }) else { return }
            var space = state.spaces[index]
            change(&space)
            space.id = id
            let trimmed = space.name.trimmingCharacters(in: .whitespacesAndNewlines)
            space.name = trimmed.isEmpty ? state.spaces[index].name : trimmed
            state.spaces[index] = space
        }
    }

    /// The last space can't go. Its tabs, closed pins, favourites and Archive move to the
    /// neighbouring space.
    func deleteSpace(_ id: UUID) {
        guard state.spaces.count > 1, let index = state.spaces.firstIndex(where: { $0.id == id }) else { return }
        if refreshPending { refresh() }
        let heir = state.spaces[index == 0 ? 1 : index - 1].id
        if let source = pooled[id] {
            let pages = source.tabs.filter { !$0.isPlaceholder }
            guard source.pendingTabTransfers == 0, pages.allSatisfy({ source.canTransferTab($0.id) }) else { return }
            let destination = globalStore(for: heir)
            for page in pages {
                guard transfer(page.id, from: source, to: destination) else { return }
            }
            pooled[id] = nil
            source.teardown()
        }
        drawnSidebarRows[id] = nil
        for old in deletedHomes.keys where deletedHomes[old] == id { deletedHomes[old] = heir }
        deletedHomes[id] = heir
        for index in closedTabs.indices where closedTabs[index].spaceID == id { closedTabs[index].spaceID = heir }
        for key in metadata.keys where metadata[key]?.spaceID == id { metadata[key]?.spaceID = heir }
        dormant = dormant.map { $0.spaceID == id ? $0.with(spaceID: heir) : $0 }
        updateState { state in
            state.spaces.remove(at: index)
            for item in state.archive.indices where state.archive[item].spaceID == id {
                state.archive[item].spaceID = heir
            }
            for item in state.favorites.indices where state.favorites[item].spaceID == id {
                state.favorites[item].spaceID = heir
            }
            if state.activeSpaceID == id { state.activeSpaceID = heir }
        }
        refresh()
    }

    /// The neighbouring space for a swipe, wrapping at the ends.
    func adjacentSpace(_ step: Int, from id: UUID? = nil) -> PCodeSpace? {
        guard state.spaces.count > 1, let index = state.spaces.firstIndex(where: { $0.id == (id ?? activeSpaceID) }) else {
            return nil
        }
        return state.spaces[(index + step + state.spaces.count) % state.spaces.count]
    }

    // A move should not navigate a second window away from its current page.
    private func transfer(_ id: UUID, from source: PCodeInspectorBrowserStore,
                          to destination: PCodeInspectorBrowserStore) -> Bool {
        source.transferTab(id, to: destination, activate: false) != nil
    }

    func move(_ ids: [UUID], toSpace space: UUID) {
        guard state.spaces.contains(where: { $0.id == space }) else { return }
        if refreshPending { refresh() }
        for id in ids {
            if let source = entries.first(where: { $0.id == id })?.store,
               let origin = spaceID(for: source), origin != space,
               !transfer(id, from: source, to: globalStore(for: space)) { continue }
            metadata[id]?.spaceID = space
            if let index = dormant.firstIndex(where: { $0.id == id }) { dormant[index] = dormant[index].with(spaceID: space) }
        }
        refresh()
    }

    /// The Browser window's own store, whose tabs spaces organise.
    func isGlobal(_ store: PCodeInspectorBrowserStore) -> Bool { store === injected || spaceID(for: store) != nil }

    /// The profile a new tab in the active space should use, if the space picks one.
    var activeSpaceProfileID: UUID? { profileID(in: activeSpaceID) }

    func profileID(in space: UUID) -> UUID? {
        guard let id = state.spaces.first(where: { $0.id == space })?.profileID,
              global?.settings.profile(id: id) != nil else { return nil }
        return id
    }

    /// The space associated with a profile, if any:
    /// 1. A space whose `profileID` matches `profileID` (preferring `activeSpace` on ties).
    /// 2. Else, when `profileID` is set and `activeSpace` is explicitly bound to a *different*
    ///    profile, the first unscoped space (`profileID == nil`) so tabs don't land in the wrong
    ///    profile's space.
    /// 3. Else `nil` (caller falls back to `activeSpaceID`).
    func matchingSpaceID(forProfileID profileID: UUID?) -> UUID? {
        guard let profileID else { return nil }
        if activeSpace.profileID == profileID {
            return activeSpaceID
        }
        if let byProfile = state.spaces.first(where: { $0.profileID == profileID }) {
            return byProfile.id
        }
        if let activeProfile = activeSpace.profileID, activeProfile != profileID,
           let unscoped = state.spaces.first(where: { $0.profileID == nil }) {
            return unscoped.id
        }
        return nil
    }

    /// Most recently used tab the user would expect to land on in `space`.
    func mostRecentTab(inSpace space: UUID) -> PCodeBrowserEntry? {
        if refreshPending { refresh() }
        return entries.first { $0.spaceID == space && $0.sessionID == nil && $0.favoriteID == nil }
    }

    // MARK: - Pinned tabs that are closed

    /// Reopens a closed pinned tab where it was: same slot, folder, space and name.
    @discardableResult
    func reopen(_ id: UUID, activate: Bool = true) -> PCodeBrowserTab? {
        if refreshPending { refresh() }
        guard global != nil, let index = dormant.firstIndex(where: { $0.id == id }) else { return nil }
        let old = dormant.remove(at: index)
        prepareContentBlockerIfEnabled(for: globalStore(for: old.spaceID ?? activeSpaceID))
        let tab = globalStore(for: old.spaceID ?? activeSpaceID).newTab(url: URL(string: old.url), profileID: old.profileID, activate: activate)
        tab.currentURLString = old.url
        clock += 1
        metadata[tab.id] = Metadata(
            pinned: true, recency: clock, folder: old.folder, order: old.order,
            spaceID: old.spaceID, customTitle: old.customTitle, lastActive: now(), lastURL: old.url,
            profileID: old.profileID)
        refresh()
        return tab
    }

    /// Unpinning a closed pinned tab forgets it.
    func forgetDormant(_ ids: [UUID]) {
        let wanted = Set(ids)
        dormant.removeAll { wanted.contains($0.id) }
        refresh()
    }

    // MARK: - Bookmark library

    /// Saving again in the same profile and project preserves any edits to the original.
    @discardableResult
    func saveBookmark(url: URL, title: String, profileID: UUID, projectPath: String?,
                      folder: String? = nil, tags: [String] = []) -> PCodeBrowserLibraryBookmark? {
        if let global, global.settings.profile(id: profileID) == nil { return nil }
        guard let bookmark = PCodeBrowserLibraryBookmark(
            id: UUID(), url: url.absoluteString, title: title, profileID: profileID,
            projectPath: projectPath, folder: folder, tags: tags).sanitized else { return nil }
        if let existing = libraryBookmarks.first(where: {
            $0.profileID == profileID && $0.projectPath == projectPath && $0.url == bookmark.url
        }) { return existing }
        updateState { $0.libraryBookmarks.append(bookmark) }
        return bookmark
    }

    func updateBookmarks(_ ids: Set<UUID>, change: (inout PCodeBrowserLibraryBookmark) -> Void) {
        updateState { state in
            for index in state.libraryBookmarks.indices where ids.contains(state.libraryBookmarks[index].id) {
                var bookmark = state.libraryBookmarks[index]
                change(&bookmark)
                if let global, global.settings.profile(id: bookmark.profileID) == nil { continue }
                if let edited = bookmark.sanitized { state.libraryBookmarks[index] = edited }
            }
        }
    }

    func removeBookmarks(_ ids: Set<UUID>) {
        updateState { $0.libraryBookmarks.removeAll { ids.contains($0.id) } }
    }

    // MARK: - Imported bookmarks

    struct ImportSummary: Equatable {
        var pinned = 0
        var favorites = 0
        var duplicates = 0
        /// The space the pinned tabs went to, which is now active.
        var spaceName: String?
    }

    /// Files another browser's bookmarks as closed pinned tabs in a space named
    /// "Imported from `sourceName`" (made if missing, then made active), each keeping its
    /// source folder path as its folder; Arc's favourites join the favourites grid. URLs
    /// already pinned in any space or saved as favourites are skipped.
    @discardableResult
    func importBookmarks(_ imported: PCodeBrowserBookmarkImport, sourceName: String, profileID: UUID) -> ImportSummary {
        if refreshPending { refresh() }
        let pinnedKeys = Set(entries.filter(\.pinned).compactMap { Self.safeURL($0.url) } + dormant.map(\.url))
        let fresh = PCodeBrowserBookmarkDedupe.newItems(
            imported, existingPinned: pinnedKeys, existingFavorites: Set(allFavorites.map(\.url)))
        var summary = ImportSummary(pinned: fresh.bookmarks.count, favorites: fresh.favorites.count,
                                    duplicates: fresh.duplicates)
        if !fresh.favorites.isEmpty {
            updateState { state in
                for mark in fresh.favorites {
                    state.favorites.append(PCodeBrowserFavorite(
                        url: mark.url, profileID: profileID,
                        customTitle: PCodeBrowserArchivedTab.sanitizedTitle(mark.title)))
                }
            }
        }
        guard !fresh.bookmarks.isEmpty else {
            refresh()
            return summary
        }
        let name = "Imported from \(sourceName)"
        let space: PCodeSpace
        if let existing = state.spaces.first(where: { $0.name == name }) {
            space = existing
            selectSpace(existing.id)
        } else {
            space = addSpace(name: name, icon: "square.and.arrow.down")
        }
        summary.spaceName = space.name
        // The sidebar lists pins newest-opened first: the source's first bookmark goes on top.
        var added: [PCodeBrowserDormantTab] = []
        for mark in fresh.bookmarks.reversed() {
            opened += 1
            added.append(PCodeBrowserDormantTab(
                id: UUID(), url: mark.url, profileID: profileID, spaceID: space.id,
                customTitle: PCodeBrowserArchivedTab.sanitizedTitle(mark.title), pageTitle: nil,
                folder: Self.folderName(mark.folderName), order: opened))
        }
        dormant = added.reversed() + dormant
        refresh()
        return summary
    }

    // MARK: - Favourites

    /// Favourites keep the tab's scrubbed address and profile; the tab joins the active
    /// space's grid.
    @discardableResult
    func addFavorite(from id: UUID, in space: UUID? = nil) -> PCodeBrowserFavorite? {
        if refreshPending { refresh() }
        guard let entry = entries.first(where: { $0.id == id }), entry.favoriteID == nil,
              let url = Self.safeURL(entry.url) else { return nil }
        let favorite = PCodeBrowserFavorite(url: url, profileID: entry.tab.historyProfileID,
                                            customTitle: entry.customTitle, spaceID: space ?? activeSpaceID)
        metadata[id]?.favoriteID = favorite.id
        metadata[id]?.pinned = false
        updateState { $0.favorites.append(favorite) }
        refresh()
        return favorite
    }

    @discardableResult
    func addFavorite(url: URL, profileID: UUID, in space: UUID? = nil) -> PCodeBrowserFavorite? {
        guard let key = Self.safeURL(url.absoluteString) else { return nil }
        let favorite = PCodeBrowserFavorite(url: key, profileID: profileID, spaceID: space ?? activeSpaceID)
        updateState { $0.favorites.append(favorite) }
        return favorite
    }

    /// The one space that shows this tab, or `nil` when every space does (session tabs,
    /// shared favourites). A favourite's tab follows its favourite, not the space it opened in.
    func owningSpace(of entry: PCodeBrowserEntry) -> UUID? {
        guard entry.sessionID == nil else { return nil }
        if let id = entry.favoriteID { return state.favorites.first { $0.id == id }?.spaceID }
        return entry.spaceID
    }

    /// Shared, every space shows it; unshared, it belongs to the active space.
    func setFavoriteShared(_ id: UUID, _ shared: Bool, in spaceID: UUID? = nil) {
        let space = spaceID ?? activeSpaceID
        if !shared, let entry = tab(for: id), let origin = self.spaceID(for: entry.store), origin != space {
            guard transfer(entry.id, from: entry.store, to: globalStore(for: space)) else { return }
            refresh()
        }
        updateState { state in
            guard let index = state.favorites.firstIndex(where: { $0.id == id }) else { return }
            state.favorites[index].spaceID = shared ? nil : space
        }
    }

    /// A standalone page drops back into its host's list, even for a shared favourite.
    func removeFavorite(_ id: UUID) {
        if refreshPending { refresh() }
        for key in metadata.keys where metadata[key]?.favoriteID == id {
            metadata[key]?.favoriteID = nil
            if injected != nil { metadata[key]?.spaceID = activeSpaceID }
        }
        updateState { $0.favorites.removeAll { $0.id == id } }
        refresh()
    }

    func renameFavorite(_ id: UUID, to title: String?) {
        let name = Self.folderName(title)
        updateState { state in
            guard let index = state.favorites.firstIndex(where: { $0.id == id }) else { return }
            state.favorites[index].customTitle = name
        }
    }

    /// The favourite's open tab, if it has one.
    func tab(for favorite: UUID) -> PCodeBrowserEntry? {
        if refreshPending { refresh() }
        return entries.first { $0.favoriteID == favorite }
    }

    /// The favourite's open tab, else a new one at its saved address in its profile.
    /// With `newTab: true`, always opens a fresh copy in the favourite's profile.
    @discardableResult
    func open(favorite id: UUID, newTab: Bool = false, in space: UUID? = nil) -> PCodeBrowserEntry? {
        if !newTab, let entry = tab(for: id) {
            prepareContentBlockerIfEnabled(for: entry.store)
            return entry
        }
        guard let global, let favorite = state.favorites.first(where: { $0.id == id }),
              global.settings.profile(id: favorite.profileID) != nil else { return nil }
        // The Library can open a scoped favourite from a different window.
        // Only an explicit copy or shared favourite belongs in the caller's Space.
        let target = (newTab ? nil : favorite.spaceID) ?? space ?? activeSpaceID
        prepareContentBlockerIfEnabled(for: global)
        let tab = globalStore(for: target).newTab(url: URL(string: favorite.url), profileID: favorite.profileID)
        tab.currentURLString = favorite.url
        clock += 1
        opened += 1
        metadata[tab.id] = Metadata(recency: clock, order: opened, spaceID: target,
                                    customTitle: newTab ? nil : favorite.customTitle,
                                    favoriteID: newTab ? nil : id, lastActive: now(),
                                    lastURL: favorite.url, profileID: favorite.profileID)
        refresh()
        return entries.first { $0.id == tab.id }
    }

    /// Send the favourite's tab back to its saved address.
    func resetFavorite(_ id: UUID) {
        guard let favorite = state.favorites.first(where: { $0.id == id }), let url = URL(string: favorite.url),
              let entry = tab(for: id) else { return }
        entry.tab.open(url)
    }

    // MARK: - Links dropped on the sidebar

    /// A link dragged from a page opens as a background tab in the active space, filed in `folder`.
    @discardableResult
    func openLink(_ url: URL, folder: String? = nil, pinned: Bool = false, in space: UUID? = nil) -> PCodeBrowserTab? {
        guard global != nil, PCodeBrowserLinkTarget.isWebLink(url) else { return nil }
        if refreshPending { refresh() }
        let target = space ?? activeSpaceID
        let destination = globalStore(for: target)
        prepareContentBlockerIfEnabled(for: destination)
        let tab = destination.newTab(url: url, profileID: profileID(in: target) ?? destination.activeTab.historyProfileID,
                                activate: false)
        tab.currentURLString = url.absoluteString
        clock += 1
        opened += 1
        metadata[tab.id] = Metadata(pinned: pinned, recency: -clock,
                                    folder: Self.folderName(folder), order: opened, spaceID: target,
                                    lastActive: now(), lastURL: Self.safeURL(url.absoluteString),
                                    profileID: tab.historyProfileID)
        refresh()
        return tab
    }

    /// Opens an external web link (e.g. from `pcode open-url` or a terminal CLI outside a
    /// live session pane) in `global` using `profileID`, switching to and filing the tab
    /// in the matching space for `profileID`.
    @discardableResult
    func openExternalLink(_ url: URL, profileID: UUID, in space: UUID? = nil) -> PCodeBrowserTab? {
        guard global != nil, PCodeBrowserLinkTarget.isWebLink(url) else { return nil }
        if refreshPending { refresh() }
        let targetSpace = space ?? matchingSpaceID(forProfileID: profileID) ?? activeSpaceID
        if space == nil { selectSpace(targetSpace) }
        prepareContentBlockerIfEnabled(for: globalStore(for: targetSpace))
        let tab = globalStore(for: targetSpace).newTab(profileID: profileID, activate: true)
        tab.open(url)
        clock += 1
        opened += 1
        metadata[tab.id] = Metadata(pinned: false, recency: clock,
                                    folder: nil, order: opened, spaceID: targetSpace,
                                    lastActive: now(), lastURL: Self.safeURL(url.absoluteString),
                                    profileID: tab.historyProfileID)
        refresh()
        return tab
    }

    // MARK: - Archive

    /// Whether auto-archive may close this tab. Never a pinned or favourite tab, one a
    /// session owns, one an agent is driving or holds, one waiting on the user, or the
    /// tab on screen.
    func canAutoArchive(_ entry: PCodeBrowserEntry) -> Bool {
        guard !entry.pinned, entry.favoriteID == nil, entry.sessionID == nil, isGlobal(entry.store)
        else { return false }
        let tab = entry.tab
        return entry.store.activeTabID != entry.id && !isGlobalTabDisplayed(entry.id, global: entry.store)
            && !tab.isPausedOrWaiting && tab.handoff == nil
            && entry.store.canTransferTab(entry.id) && Self.safeURL(entry.url) != nil
    }

    /// Closes tabs into the Archive. Returns how many were archived.
    @discardableResult
    func archive(_ ids: [UUID]) -> Int {
        if refreshPending { refresh() }
        let wanted = Set(ids)
        let time = now()
        var archived: [PCodeBrowserArchivedTab] = []
        for entry in entries where wanted.contains(entry.id) && entry.sessionID == nil {
            guard let url = Self.safeURL(entry.url), entry.store.canTransferTab(entry.id) else { continue }
            archived.append(PCodeBrowserArchivedTab(
                url: url, profileID: entry.tab.historyProfileID, spaceID: entry.spaceID,
                customTitle: entry.customTitle,
                pageTitle: PCodeBrowserArchivedTab.sanitizedTitle(entry.tab.pageTitle),
                folder: entry.folder, archivedAt: time))
            // Not reopened as a closed pin or ⇧⌘T entry: archiving is a deliberate close.
            metadata[entry.id]?.pinned = false
            archivingTabIDs.insert(entry.id)
            entry.store.closeTab(entry.id)
        }
        guard !archived.isEmpty else { return 0 }
        updateState { $0.archive.insert(contentsOf: archived, at: 0) }
        refresh()
        return archived.count
    }

    /// Archives tabs untouched for longer than Settings › Browser allows.
    @discardableResult
    func archiveInactiveTabs() -> Int {
        guard let global, let interval = global.settings.settings.autoArchive.interval else { return 0 }
        if refreshPending { refresh() }
        let cutoff = now().addingTimeInterval(-interval)
        let stale = entries.filter { entry in
            (metadata[entry.id]?.lastActive ?? .distantFuture) < cutoff && canAutoArchive(entry)
        }
        return archive(stale.map(\.id))
    }

    /// Reopens an archived tab in its space and folder, and drops it from the Archive.
    @discardableResult
    func restoreArchived(_ id: UUID, activate: Bool = true) -> PCodeBrowserTab? {
        guard let global, let item = state.archive.first(where: { $0.id == id }),
              global.settings.profile(id: item.profileID) != nil else { return nil }
        if refreshPending { refresh() }
        prepareContentBlockerIfEnabled(for: global)
        let tab = globalStore(for: item.spaceID ?? activeSpaceID).newTab(url: URL(string: item.url), profileID: item.profileID, activate: activate)
        tab.currentURLString = item.url
        clock += 1
        opened += 1
        let spaceIDs = Set(state.spaces.map(\.id))
        metadata[tab.id] = Metadata(
            recency: clock, folder: item.folder, order: opened,
            spaceID: item.spaceID.flatMap { spaceIDs.contains($0) ? $0 : nil } ?? activeSpaceID,
            customTitle: item.customTitle, lastActive: now(), lastURL: item.url, profileID: item.profileID)
        updateState { $0.archive.removeAll { $0.id == id } }
        refresh()
        return tab
    }

    func removeArchived(_ ids: [UUID]) {
        let wanted = Set(ids)
        updateState { $0.archive.removeAll { wanted.contains($0.id) } }
    }

    // MARK: - Unload

    /// Whether `entry` is the active tab of a store that is currently showing it.
    private func isShownAsActiveTab(_ entry: PCodeBrowserEntry) -> Bool {
        if isGlobal(entry.store) {
            return isGlobalTabDisplayed(entry.id, global: entry.store)
        }
        return entry.store.activeTabID == entry.id
    }


    /// Whether the user can unload this tab from its menu: it's live, off screen and idle
    /// (`PCodeBrowserTab.canUnload`), and its store isn't showing it.
    func canUnload(_ entry: PCodeBrowserEntry) -> Bool {
        !isShownAsActiveTab(entry) && entry.store.canTransferTab(entry.id) && entry.tab.canUnload
    }

    /// Whether idle or memory-pressure unloading may touch this tab. Also never a tab a
    /// session owns: its agent may be partway through a page it can't get back.
    func canAutoUnload(_ entry: PCodeBrowserEntry) -> Bool {
        entry.sessionID == nil && canUnload(entry)
    }

    /// Frees the pages of `ids` that can be unloaded. Returns how many unloaded.
    @discardableResult
    func unload(_ ids: [UUID]) -> Int {
        if refreshPending { refresh() }
        let wanted = Set(ids)
        return entries.filter { wanted.contains($0.id) && canUnload($0) && $0.tab.unload() }.count
    }

    /// Unloads tabs untouched for longer than Settings › Browser allows (`idleFor` overrides it,
    /// for memory pressure). Returns how many unloaded.
    @discardableResult
    func unloadInactiveTabs(idleFor override: TimeInterval? = nil) -> Int {
        guard let global, let setting = global.settings.settings.autoUnload.interval else { return 0 }
        if refreshPending { refresh() }
        let cutoff = now().addingTimeInterval(-(override ?? setting))
        let stale = entries.filter { entry in
            (metadata[entry.id]?.lastActive ?? .distantFuture) <= cutoff && canAutoUnload(entry)
        }
        return stale.filter { $0.tab.unload() }.count
    }

    /// Under memory pressure, background tabs idle for a few minutes (any idle tab when critical)
    /// unload; the macOS signal fires once per level change, so this doesn't thrash.
    func handleMemoryPressure(critical: Bool) {
        unloadInactiveTabs(idleFor: critical ? 0 : Self.memoryPressureIdle)
    }

    static let memoryPressureIdle: TimeInterval = 5 * 60
    private var memoryPressureSource: DispatchSourceMemoryPressure?

    private func watchMemoryPressure() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self, weak source] in
            guard let event = source?.data else { return }
            MainActor.assumeIsolated { self?.handleMemoryPressure(critical: event.contains(.critical)) }
        }
        source.activate()
        memoryPressureSource = source
    }

    /// Test seam: pretend a tab was last used at `date`.
    func setLastActive(_ id: UUID, _ date: Date) {
        if refreshPending { refresh() }
        metadata[id]?.lastActive = date
    }
}

extension PCodeBrowserDormantTab {
    func with(order: Int? = nil, spaceID: UUID? = nil, customTitle: String?? = nil) -> PCodeBrowserDormantTab {
        PCodeBrowserDormantTab(
            id: id, url: url, profileID: profileID, spaceID: spaceID ?? self.spaceID,
            customTitle: customTitle ?? self.customTitle, pageTitle: pageTitle, folder: folder,
            order: order ?? self.order)
    }
}
