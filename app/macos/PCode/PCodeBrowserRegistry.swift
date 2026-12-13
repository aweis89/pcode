import Combine
import Foundation

struct PCodeBrowserEntry: Identifiable {
    let id: UUID
    let tab: PCodeBrowserTab
    let store: PCodeInspectorBrowserStore
    let title: String
    let url: String
    let profileName: String
    let projectPath: String?
    let sessionID: UUID?
    let sessionName: String?
    let pinned: Bool
    /// A user-made folder in the Tabs view. Unlike projects, folders never pick a profile.
    var folder: String? = nil
    /// Stable opening order for the Tabs view; recency only orders `entries`.
    var order = 0

    @MainActor var canAutomaticallySelect: Bool {
        store.activeTabID == id || store.canAutomaticallySwitchTabs
    }

    func matches(_ query: String) -> Bool {
        let fields = [title, url, profileName, projectPath ?? "", sessionName ?? "", folder ?? ""]
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { term in
            fields.contains { $0.localizedCaseInsensitiveContains(String(term)) }
        }
    }
}

/// A tab's store determines who can drive it, not which project it belongs to.
/// Only live object references link tabs to sessions; those links never reach disk.
@MainActor
final class PCodeBrowserRegistry: ObservableObject {
    @Published private(set) var entries: [PCodeBrowserEntry] = []

    private struct Metadata {
        var projectPath: String?
        var pinned = false
        var recency: Int
        var folder: String?
        var order: Int
    }

    /// `folder` and `order` are optional so older tab files still load.
    private struct SavedTab: Codable, Equatable {
        let profileID: UUID
        let url: String?
        let projectPath: String?
        let pinned: Bool
        var folder: String? = nil
        var order: Int? = nil
    }

    private nonisolated static var defaultFile: URL? {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return nil }
        return PCodeBrowserHistory.defaultDirectory.deletingLastPathComponent()
            .appendingPathComponent("browser-tabs.json")
    }

    private let file: URL?
    private var restored = false
    private var global: PCodeInspectorBrowserStore?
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
    /// Before a navigator has drawn, pinned tabs then the Tabs view's opening order.
    var sidebarRows: [UUID] {
        get {
            let live = Set(entries.map(\.id))
            let drawn = drawnSidebarRows.filter(live.contains)
            if !drawn.isEmpty { return drawn }
            return entries.sorted { ($0.pinned ? 1 : 0, $0.order) > ($1.pinned ? 1 : 0, $1.order) }.map(\.id)
        }
        set { drawnSidebarRows = newValue }
    }
    private var drawnSidebarRows: [UUID] = []

    func popClosedTab() -> PCodeBrowserClosedTab? {
        closedTabs.popLast()
    }

    init(file: URL? = PCodeBrowserRegistry.defaultFile) {
        self.file = file
    }

    private var draining: [PCodeInspectorBrowserStore] = []
    private(set) var started = false

    func start(workspace: PCodeWorkspace) {
        guard !started else { return }
        started = true
        sync(workspace: workspace)
        restore()
    }

    func sync(workspace: PCodeWorkspace) {
        guard started else { return }
        sync(global: workspace.globalBrowserStore, sessions: workspace.panes.map { pane in
            (pane.id, { [weak workspace, weak pane] in
                guard let workspace, let pane else { return "" }
                return workspace.displayTitle(for: pane)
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
        self.global = global
        // An agent action may still hold the tab lock after the pane disappears.
        // Keep those pages indexed without a connection until the transfer completes.
        for old in self.sessions where !sessions.contains(where: { $0.store === old.store }) {
            if old.store.tabs.contains(where: \.agentActionLockHeld) { draining.append(old.store) }
        }
        self.sessions = sessions
        subscriptions.removeAll()
        for store in [global] + sessions.map(\.store) {
            store.openedChildTab.sink { [weak self] pair in
                guard let self, let opener = self.metadata[pair.opener] else { return }
                self.assign(pair.child, projectPath: opener.projectPath)
                self.move(pair.child, toFolder: opener.folder)
            }.store(in: &subscriptions)
            store.$tabs.dropFirst().sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &subscriptions)
            store.$activeTabID.dropFirst().sink { [weak self] id in
                self?.markRecent(id)
                self?.scheduleRefresh()
            }.store(in: &subscriptions)
        }
        global.settings.$settings.dropFirst().sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &subscriptions)
        refresh()
    }

    /// Selection and moves can arrive in the same run loop as a project switch.
    func mostRecentTab(in projectPath: String) -> PCodeBrowserEntry? {
        if refreshPending { refresh() }
        return entries.first { $0.projectPath == projectPath }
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

    func assign(_ id: UUID, projectPath: String?) {
        assign([id], projectPath: projectPath)
    }

    func assign(_ ids: [UUID], projectPath: String?) {
        if refreshPending { refresh() }
        for id in ids { metadata[id]?.projectPath = projectPath }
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
    func reorder(_ ids: [UUID], before target: UUID?) {
        if refreshPending { refresh() }
        var seen = Set<UUID>()
        let moving = ids.filter { $0 != target && metadata[$0] != nil && seen.insert($0).inserted }
        guard !moving.isEmpty else { return }
        var ordered = metadata.filter { !seen.contains($0.key) }
            .sorted { $0.value.order > $1.value.order }.map(\.key)
        let index = target.flatMap { ordered.firstIndex(of: $0) } ?? ordered.count
        ordered.insert(contentsOf: moving, at: index)
        // The Tabs view sorts by descending order, so the top row gets the highest number.
        for (position, id) in ordered.enumerated() { metadata[id]?.order = ordered.count - position }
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

    static func siteFolder(_ url: String) -> String? {
        guard var host = URL(string: url)?.host?.lowercased(), !host.isEmpty else { return nil }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host
    }

    /// Folders exist only while they hold tabs, so renaming moves every member.
    func renameFolder(_ old: String, to new: String?) {
        if refreshPending { refresh() }
        let name = Self.folderName(new)
        for id in metadata.keys where metadata[id]?.folder == old { metadata[id]?.folder = name }
        refresh()
    }

    private static func folderName(_ name: String?) -> String? {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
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

    private func refresh() {
        guard let global else { return }
        refreshPending = false
        var live = Set<UUID>()
        var result: [PCodeBrowserEntry] = []
        func collect(_ store: PCodeInspectorBrowserStore, sessionID: UUID?, sessionName: String?) {
            for tab in store.tabs where !tab.isClosed && live.insert(tab.id).inserted {
                if tabSubscriptions[tab.id] == nil {
                    tabSubscriptions[tab.id] = tab.objectWillChange.sink { [weak self] in self?.scheduleRefresh() }
                }
                guard !tab.isPlaceholder else { continue }
                if metadata[tab.id] == nil {
                    clock += 1
                    let rank = store.activeTabID == tab.id ? clock : -clock
                    opened += 1
                    metadata[tab.id] = Metadata(projectPath: store.projectPath, recency: rank, order: opened)
                }
                if let rank = activations[tab.id] {
                    metadata[tab.id]?.recency = rank
                }
                guard let info = metadata[tab.id] else { continue }
                result.append(PCodeBrowserEntry(
                    id: tab.id, tab: tab, store: store, title: tab.displayTitle, url: tab.currentURLString,
                    profileName: store.profile(for: tab).name, projectPath: info.projectPath,
                    sessionID: sessionID, sessionName: sessionName, pinned: info.pinned,
                    folder: info.folder, order: info.order))
            }
        }
        collect(global, sessionID: nil, sessionName: nil)
        for session in sessions { collect(session.store, sessionID: session.id, sessionName: session.name()) }
        draining.removeAll { !$0.tabs.contains(where: \.agentActionLockHeld) }
        for store in draining { collect(store, sessionID: nil, sessionName: nil) }
        activations.removeAll()
        // Only a closed tab can come back with ⇧⌘T; one moving between stores stays live, and
        // tabs torn down with a closed session's store weren't closed by the user.
        let tracked = [global] + sessions.map(\.store)
        for entry in entries where !live.contains(entry.id) && entry.tab.isClosed
            && tracked.contains(where: { $0 === entry.store }) {
            guard let closed = PCodeBrowserClosedTab(entry: entry, profileID: entry.tab.historyProfileID) else { continue }
            closedTabs.append(closed)
            if closedTabs.count > PCodeBrowserClosedTab.limit { closedTabs.removeFirst() }
        }
        tabSubscriptions = tabSubscriptions.filter { live.contains($0.key) }
        metadata = metadata.filter { live.contains($0.key) }
        result.sort { (metadata[$0.id]?.recency ?? 0) > (metadata[$1.id]?.recency ?? 0) }
        // Tab publishers also fire for console output and other unrelated state.
        if !entries.elementsEqual(result, by: { old, new in
            old.tab === new.tab && old.store === new.store && old.title == new.title && old.url == new.url
                && old.profileName == new.profileName && old.projectPath == new.projectPath
                && old.sessionID == new.sessionID && old.sessionName == new.sessionName && old.pinned == new.pinned
                && old.folder == new.folder && old.order == new.order
        }) {
            entries = result
        }
        guard file != nil else { return }
        let saved = result.map {
            SavedTab(profileID: $0.tab.historyProfileID, url: Self.safeURL($0.url),
                     projectPath: $0.projectPath, pinned: $0.pinned, folder: $0.folder, order: $0.order)
        }
        guard saved != snapshot else { return }
        snapshot = saved
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.save() }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    /// Never persist the editable address field or page title: either can contain
    /// secrets even after the navigation URL itself has been scrubbed.
    private static func safeURL(_ string: String) -> String? {
        guard let url = URL(string: string), let host = url.host, !host.isEmpty else { return nil }
        return PCodeBrowserHistory.key(for: url)
    }

    func restore() {
        guard !restored, let global, let file else { return }
        restored = true
        guard let data = try? Data(contentsOf: file),
              let saved = try? JSONDecoder().decode([SavedTab].self, from: data) else { return }
        let placeholder = global.isPristineBlank && global.activeTab.isPlaceholder ? global.activeTab : nil
        // The file lists tabs by recency; `order` restores the Tabs view's opening order.
        // Files from before `order` existed fall back to oldest-used first.
        var restoredOrder = [Int: Int]()
        for index in saved.indices.sorted(by: { saved[$0].order ?? -$0 < saved[$1].order ?? -$1 }) {
            opened += 1
            restoredOrder[index] = opened
        }
        for (index, record) in saved.enumerated().reversed() where global.settings.profile(id: record.profileID) != nil {
            let tab = global.newTab(profileID: record.profileID)
            clock += 1
            metadata[tab.id] = Metadata(projectPath: record.projectPath, pinned: record.pinned, recency: clock,
                                        folder: Self.folderName(record.folder), order: restoredOrder[index] ?? 0)
            if let string = record.url.flatMap(Self.safeURL), let url = URL(string: string) {
                tab.currentURLString = string
                tab.open(url)
            }
        }
        if let placeholder, global.tabs.count > 1 { global.closeTab(placeholder.id) }
        refresh()
    }

    /// Stop observing before stores replace their live pages with teardown blanks.
    func stop() {
        flush()
        subscriptions.removeAll()
        tabSubscriptions.removeAll()
        refreshPending = false
        global = nil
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
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
        } catch {
            NSLog("Could not save browser tabs: %@", error.localizedDescription)
        }
    }
}
